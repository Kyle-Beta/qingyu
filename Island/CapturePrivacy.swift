import AppKit

// Only the geometry of marks that can obscure text travels with a crop. Coordinates
// match Vision's normalized bottom-left boxes, even after moving/scaling a replay.
final class CaptureRedactions: Sendable {
  // Each path is an immutable copy owned here, never the mutable AppKit mark.
  private struct Mask: @unchecked Sendable {
    let path: CGPath
    let bounds: CGRect
  }
  private let masks: [Mask]
  static let empty = CaptureRedactions(paths: [], in: unit)
  static let excludeAll = CaptureRedactions(paths: [CGPath(rect: unit, transform: nil)], in: unit)

  convenience init(paths: [CGPath], in frame: CGRect, inheriting previous: CaptureRedactions? = nil) {
    let transform = CGAffineTransform(scaleX: 1 / frame.width, y: 1 / frame.height)
      .translatedBy(x: -frame.minX, y: -frame.minY)
    self.init(paths: paths, transform: transform, inheriting: previous)
  }

  private init(paths: [CGPath], transform: CGAffineTransform, inheriting previous: CaptureRedactions?) {
    var result = previous?.masks ?? []
    var matrix = transform
    for path in paths {
      let normalized = path.copy(using: &matrix) ?? CGPath(rect: Self.unit, transform: nil)
      result.append(Mask(path: normalized, bounds: normalized.boundingBox))
    }
    masks = result
  }

  func overlaps(_ box: CGRect) -> Bool {
    var outline: CGPath?
    for mask in masks where mask.bounds.intersects(box) {
      let rect = outline ?? CGPath(rect: box, transform: nil)
      if mask.path.intersects(rect) { return true }
      outline = rect
    }
    return false
  }

  // Avoid retaining images or the original desktop, and never reuse a mask by filename.
  @MainActor private static let byImage = NSMapTable<NSImage, CaptureRedactions>(
    keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
  @MainActor static func of(_ image: NSImage?) -> CaptureRedactions {
    guard let image else { return .empty }
    return byImage.object(forKey: image) ?? .empty
  }
  @MainActor func attach(to image: NSImage, transform: CGAffineTransform = .identity) {
    guard !masks.isEmpty else { return }
    let result = transform.isIdentity ? self :
      CaptureRedactions(paths: masks.map(\.path), transform: transform, inheriting: nil)
    Self.byImage.setObject(result, forKey: image)
  }

  // Only app-owned shelf images need to survive renaming, undo and recovery.
  // Persist conservative boxes, never recognized text, raw strokes or source pixels.
  private static let attribute = "local.kyle.DropIsland.ocrExclusions.v1"
  static let pasteboardType = NSPasteboard.PasteboardType(attribute)
  private static let maxBytes = 16 * 1024
  private static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
  var isEmpty: Bool { masks.isEmpty }

  var savedBoxes: [CGRect] {
    let boxes = masks.map { $0.bounds.intersection(Self.unit) }.filter { !$0.isEmpty }
    return boxes.count > 128 ? [boxes.reduce(CGRect.null) { $0.union($1) }] : boxes
  }
  static func restore(_ boxes: [CGRect]) throws -> CaptureRedactions {
    guard (1...128).contains(boxes.count), boxes.allSatisfy({ !$0.isEmpty && unit.contains($0) })
    else { throw CocoaError(.fileReadCorruptFile) }
    return CaptureRedactions(paths: boxes.map { CGPath(rect: $0, transform: nil) }, in: unit)
  }

  // Keep exclusions on the same item as the pixels. History would otherwise
  // replay just the raster, losing the information needed to filter OCR.
  @MainActor func write(to item: NSPasteboardItem) -> Bool {
    let boxes = savedBoxes
    guard !boxes.isEmpty else { return true }
    guard let data = try? PropertyListEncoder().encode(boxes), data.count <= Self.maxBytes
    else { return false }
    return item.setData(data, forType: Self.pasteboardType)
      && item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
  }

  @MainActor static func read(from item: NSPasteboardItem) -> CaptureRedactions {
    guard let data = item.data(forType: pasteboardType), let masks = try? decode(data)
    else { return .excludeAll }
    return masks
  }

  private static func decode(_ data: Data) throws -> CaptureRedactions {
    guard data.count <= maxBytes,
      let boxes = try? PropertyListDecoder().decode([CGRect].self, from: data)
    else { throw CocoaError(.fileReadCorruptFile) }
    return try restore(boxes)
  }

  func store(on file: URL) throws {
    let boxes = savedBoxes
    guard !boxes.isEmpty else { return }
    let bytes = try PropertyListEncoder().encode(boxes)
    let written = bytes.withUnsafeBytes {
      setxattr(file.path, Self.attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
    }
    guard written == 0 else { throw CocoaError(.fileWriteUnknown) }
  }

  // A queued read must never combine masks from one file with pixels from
  // another. Stream from the same open file without copying the encoded image.
  struct OCRSource: Sendable {
    private let file: FileHandle
    private let url: URL
    let info: stat
    private let managed: Bool

    // Across retries a rename or restoring an exclusion can legitimately
    // change ctime. Bind the original file, content version and mask geometry
    // instead. Within each individual read masks() still checks ctime strictly.
    struct Identity: Equatable, Sendable {
      fileprivate let device: dev_t
      fileprivate let inode: ino_t
      fileprivate let created, createdNanos: Int
      fileprivate let modified, modifiedNanos: Int
      fileprivate let size: off_t
      let managed: Bool
      fileprivate let exclusions: [CGRect]
    }

    struct Changed: Error {}

    private func identity(for masks: CaptureRedactions) -> Identity {
      Identity(device: info.st_dev, inode: info.st_ino,
               created: info.st_birthtimespec.tv_sec, createdNanos: info.st_birthtimespec.tv_nsec,
               modified: info.st_mtimespec.tv_sec, modifiedNanos: info.st_mtimespec.tv_nsec,
               size: info.st_size, managed: managed, exclusions: masks.savedBoxes)
    }

    func identity() throws -> Identity { identity(for: try masks()) }

    func masks(matching expected: Identity?) throws -> CaptureRedactions {
      let current = try masks()
      if let expected, identity(for: current) != expected { throw Changed() }
      return current
    }

    // The first open runs off the main actor. Don't silently adopt a file
    // replaced or re-marked after the original request but before that open.
    func validateReceived(at nanoseconds: UInt64, inode: UInt64?) throws {
      let seconds = Int(nanoseconds / 1_000_000_000)
      let nanos = Int(nanoseconds % 1_000_000_000)
      func newer(_ time: timespec) -> Bool {
        time.tv_sec > seconds || (time.tv_sec == seconds && time.tv_nsec > nanos)
      }
      var original = stat()
      guard let inode, !newer(info.st_ctimespec), lstat(url.path, &original) == 0,
        original.st_ino == inode, !newer(original.st_ctimespec) else { throw Changed() }
      if original.st_mode & S_IFMT == S_IFREG {
        guard original.st_dev == info.st_dev, original.st_ino == info.st_ino else { throw Changed() }
        return
      }
      guard !managed, original.st_mode & S_IFMT == S_IFLNK else { throw Changed() }
      // For an existing external link the received inode identifies the link,
      // not its target. The link anchors its own ancestors (such as /tmp).
      // Check each target branch up to that shared path. A recent change to
      // any component is ambiguous, even if sibling writes also changed mtime.
      var paths = [url.path]
      var seen = Set<String>()
      var anchor = (url.path as NSString).deletingLastPathComponent
      while !anchor.isEmpty, anchor != "/", seen.insert(anchor).inserted {
        anchor = (anchor as NSString).deletingLastPathComponent
      }
      var links = 0
      while let path = paths.popLast() {
        guard path != "/", !path.isEmpty, seen.insert(path).inserted else { continue }
        let parent = (path as NSString).deletingLastPathComponent
        paths.append(parent)
        var item = stat()
        guard lstat(path, &item) == 0, !newer(item.st_ctimespec) else { throw Changed() }
        if item.st_mode & S_IFMT == S_IFLNK {
          links += 1
          guard links <= MAXSYMLINKS,
            let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path)
          else { throw Changed() }
          paths.append(target.hasPrefix("/") ? target : parent + "/" + target)
        }
      }
    }

    init(_ url: URL, managed: Bool, localPaste: Bool = false) throws {
      // External links point at user-selected files. Read the target's own
      // exclusions even when it was moved out of the private shelf directory.
      self.managed = managed
      let links = localPaste ? O_NOFOLLOW_ANY : (managed ? O_NOFOLLOW : 0)
      let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | links)
      guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
      file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      var initial = stat()
      guard fstat(fd, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG, initial.st_size > 0
      else { throw CocoaError(.fileReadUnknown) }
      if localPaste {
        var volume = statfs()
        guard initial.st_flags & UInt32(SF_DATALESS) == 0, fstatfs(fd, &volume) == 0,
          volume.f_flags & UInt32(MNT_LOCAL | MNT_AUTOMOUNTED) == UInt32(MNT_LOCAL) else { throw Changed() }
      }
      self.url = url
      info = initial
    }

    // Preserve AppKit's orientation and animation handling without reopening
    // a path that could temporarily point elsewhere during decoding.
    @MainActor func displayImage() -> NSImage? {
      withExtendedLifetime(file) {
        let reference = URL(fileURLWithPath: "/dev/fd/\(file.fileDescriptor)")
        guard let image = NSImage(contentsOf: reference), image.isValid else { return nil }
        return image
      }
    }

    func masks() throws -> CaptureRedactions {
      var bytes = [UInt8](repeating: 0, count: maxBytes)
      let count = fgetxattr(file.fileDescriptor, attribute, &bytes, bytes.count, 0, 0)
      let masks = try decodeAttribute(bytes, count: count)
      var current = stat()
      guard fstatat(AT_FDCWD, url.path, &current, managed ? AT_SYMLINK_NOFOLLOW : 0) == 0,
        current.st_dev == info.st_dev,
        current.st_ino == info.st_ino, current.st_size == info.st_size,
        current.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
        current.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec
      else { throw CocoaError(.fileReadUnknown) }
      return masks
    }

    func source() throws -> CGImageSource {
      var callbacks = CGDataProviderDirectCallbacks(
        version: 0, getBytePointer: nil, releaseBytePointer: nil,
        getBytesAtPosition: { context, buffer, offset, count in
          let handle = Unmanaged<FileHandle>.fromOpaque(context!).takeUnretainedValue()
          return max(0, pread(handle.fileDescriptor, buffer, count, offset))
        },
        releaseInfo: { context in Unmanaged<FileHandle>.fromOpaque(context!).release() })
      let context = Unmanaged.passRetained(file)
      guard let provider = CGDataProvider(directInfo: context.toOpaque(), size: info.st_size,
                                          callbacks: &callbacks) else {
        context.release()
        throw CocoaError(.fileReadUnknown)
      }
      guard let source = CGImageSourceCreateWithDataProvider(provider, nil)
      else { throw CocoaError(.fileReadCorruptFile) }
      return source
    }
  }

  // Stored rectangles describe upright images. A pin can still display a
  // rotated or ambiguous image, but must not expose text in the wrong frame.
  func forDisplay(_ source: CGImageSource?) -> CaptureRedactions {
    guard !isEmpty else { return self }
    guard let source, CGImageSourceGetCount(source) == 1,
      let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      (info[kCGImagePropertyOrientation] ?? 1) as? Int == 1
    else { return .excludeAll }
    return self
  }

  static func load(from file: URL) throws -> CaptureRedactions {
    var bytes = [UInt8](repeating: 0, count: maxBytes)
    let count = getxattr(file.path, attribute, &bytes, bytes.count, 0, XATTR_NOFOLLOW)
    return try decodeAttribute(bytes, count: count)
  }

  private static func decodeAttribute(_ bytes: [UInt8], count: Int) throws -> CaptureRedactions {
    if count < 0 && errno == ENOATTR { return .empty }
    // Once an exclusion attribute exists, malformed data must fail closed.
    guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
    return try decode(Data(bytes.prefix(count)))
  }
}

// Keep the selected raster, its exclusion rectangles and any local file
// reference tied to the same item across paste, commands and pins.
@MainActor struct ImagePasteSnapshot {
  struct Marked {
    let data: Data
    let type: NSPasteboard.PasteboardType
    let masks: CaptureRedactions
  }

  struct Entry {
    let item: NSPasteboardItem
    let marked: Marked?
    let file: URL?
  }

  let entries: [Entry]
  private let revision: Int

  // Only classify the scheme. Never remove characters from the actual path.
  private static func hintsFile(_ raw: String) -> Bool {
    var prefix = ""
    for scalar in raw.unicodeScalars {
      if scalar.properties.isDefaultIgnorableCodePoint || scalar == "\t" || scalar == "\r" || scalar == "\n" { continue }
      if prefix.isEmpty && (scalar.properties.isWhitespace || scalar.value <= 32) { continue }
      guard scalar.isASCII else { return false }
      prefix.unicodeScalars.append(scalar)
      if prefix.utf8.count == 5 { return prefix.lowercased() == "file:" }
    }
    return false
  }

  init?(_ board: NSPasteboard) {
    revision = board.changeCount
    guard let items = board.pasteboardItems, !items.isEmpty else { return nil }
    var result: [Entry] = []
    for item in items {
      let types = item.types
      if types.contains(CaptureRedactions.pasteboardType) {
        // Never downgrade a marked item to a bare URL, text or another image.
        let masks = CaptureRedactions.read(from: item)
        var marked: Marked?
        for type in [NSPasteboard.PasteboardType.png, .tiff] where types.contains(type) {
          guard let data = item.data(forType: type), !data.isEmpty,
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetCount(source) > 0, CGImageSourceGetStatus(source) == .statusComplete
          else { continue }
          marked = Marked(data: data, type: type, masks: masks)
          break
        }
        guard let marked else { return nil }
        result.append(Entry(item: item, marked: marked, file: nil))
      } else {
        let type: NSPasteboard.PasteboardType = types.contains(.fileURL) ? .fileURL : .URL
        var file: URL?
        if types.contains(type) {
          guard let raw = item.string(forType: type) else { return nil }
          if type == .fileURL || Self.hintsFile(raw) {
            guard let url = PasteboardFiles.localURL(raw) else { return nil }
            file = url
          }
        }
        result.append(Entry(item: item, marked: nil, file: file))
      }
    }
    if board.types?.contains(CaptureRedactions.pasteboardType) == true,
      result.allSatisfy({ $0.marked == nil }) { return nil }
    entries = result
  }

  var fileURLsOnly: Bool {
    entries.allSatisfy { $0.file != nil && $0.item.types.contains(.fileURL) }
  }

  func readFiles(_ board: NSPasteboard) -> [URL]? {
    guard revision == board.changeCount, fileURLsOnly else { return nil }
    return PasteboardFiles.read(board, matching: entries.compactMap(\.file))
  }

  // Replacing a raster or URL in place need not change pasteboard ownership.
  func unchanged(on board: NSPasteboard) -> Bool {
    guard revision == board.changeCount, let current = Self(board),
      current.entries.count == entries.count else { return false }
    return zip(entries, current.entries).allSatisfy {
      $0.file == $1.file && $0.marked?.type == $1.marked?.type
        && $0.marked?.masks.savedBoxes == $1.marked?.masks.savedBoxes
        && $0.marked?.data == $1.marked?.data
    } && revision == board.changeCount
  }
}

/// A display capture may show the window behind a non-shareable surface.
/// Remove those pixels before magnification, OCR, annotation or export.
enum CapturePrivacy {
  struct Unavailable: LocalizedError {
    var errorDescription: String? { "无法确认窗口的截取范围，请重新截图。" }
  }

  static func visibleWindows(_ list: CFArray? = CGWindowListCopyWindowInfo(
    [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
  )) throws -> [[String: Any]] {
    guard let windows = list as? [[String: Any]] else { throw Unavailable() }
    return windows
  }

  // Check both sides of each display read. A protected window can move or
  // appear while ScreenCaptureKit is waiting for its next frame.
  static func captureBlocks(before: [[String: Any]], after: [[String: Any]], display: CGRect) -> [CGRect] {
    let first = visibleBlocks(before, display: display)
    let last = visibleBlocks(after, display: display)
    return first == last ? first : first + last
  }

  static func visibleBlocks(_ list: [[String: Any]], display: CGRect) -> [CGRect] {
    var front: [CGRect] = []
    var blocks: [CGRect] = []
    for item in list {
      // Protected panels can float above normal windows. A shareable overlay
      // may be transparent even at alpha 1, so don't use it to erase a mask.
      let normal = item[kCGWindowLayer as String] as? Int == 0
      let protected = (item[kCGWindowSharingState as String] as? Int ?? 0) <= 0
      let alpha = item[kCGWindowAlpha as String] as? Double ?? 1
      guard normal || protected, alpha > 0,
        let dict = item[kCGWindowBounds as String] as? [String: Any],
        let frame = CGRect(dictionaryRepresentation: dict as CFDictionary)
      else { continue }
      let r = frame.intersection(display)
      guard !r.isEmpty else { continue }
      if protected {
        var pieces = [r]
        for cover in front {
          pieces = pieces.flatMap { rect -> [CGRect] in
            let cut = rect.intersection(cover)
            guard !cut.isEmpty else { return [rect] }
            return [
              CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cut.minY - rect.minY),
              CGRect(x: rect.minX, y: cut.maxY, width: rect.width, height: rect.maxY - cut.maxY),
              CGRect(x: rect.minX, y: cut.minY, width: cut.minX - rect.minX, height: cut.height),
              CGRect(x: cut.maxX, y: cut.minY, width: rect.maxX - cut.maxX, height: cut.height),
            ].filter { !$0.isEmpty }
          }
          if pieces.isEmpty { break }
        }
        blocks += pieces.map {
          CGRect(x: $0.minX - display.minX, y: display.maxY - $0.maxY,
                 width: $0.width, height: $0.height)
        }
      }
      if normal && alpha == 1 { front.append(r) }
    }
    return blocks
  }

  @MainActor static func masked(_ image: CGImage, size: CGSize, blocks: [CGRect]) throws -> CGImage {
    guard !blocks.isEmpty else { return image }
    guard let context = CGContext(data: nil, width: image.width, height: image.height,
      bitsPerComponent: 8, bytesPerRow: 0, space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw CocoaError(.fileReadUnknown) }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    context.scaleBy(x: CGFloat(image.width) / size.width, y: CGFloat(image.height) / size.height)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    for r in blocks {
      context.setFillColor(gray: 0.16, alpha: 1)
      context.fill(r.integral)
      let text = NSAttributedString(string: "此窗口不允许截取", attributes: [
        .font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: NSColor.white])
      let s = text.size()
      if r.width > s.width + 8 && r.height > s.height + 8 {
        text.draw(at: CGPoint(x: r.midX - s.width / 2, y: r.midY - s.height / 2))
      }
    }
    guard let result = context.makeImage() else { throw CocoaError(.fileReadUnknown) }
    return result
  }
}
