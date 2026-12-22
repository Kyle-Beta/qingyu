import AppKit
import Combine
import Darwin
import ImageIO
import UniformTypeIdentifiers

enum ClipKind: Hashable, Codable {
  case text, link, image, files
}

// A pasteboard item belongs to a single transaction. Keep just the supported
// representations, never an NSPasteboardItem or its data provider.
enum ClipPayload: Equatable, Codable {
  case text(String, url: String?, formats: [String: Data])
  case files([URL])
  case image(Data, type: String)
}

enum ClipSuggestion: Equatable {
  case web(URL), color(Int, Int, Int), json, code
  var title: String {
    switch self {
    case .web: return "打开网页"
    case .color: return "复制 RGB"
    case .json: return "复制格式化 JSON"
    case .code: return "复制 Markdown 代码块"
    }
  }
  var category: String {
    switch self {
    case .web: return "网址"
    case .color: return "颜色"
    case .json: return "JSON"
    case .code: return "代码"
    }
  }
  static func classify(_ raw: String) -> Self? {
    guard raw.utf8.count <= 65_536 else { return nil }
    let text = raw.trimmingCharacters(in:.whitespacesAndNewlines)
    if text.hasPrefix("#"), [4,7].contains(text.count) {
      let hex = String(text.dropFirst())
      let full = hex.count == 3 ? hex.map { "\($0)\($0)" }.joined() : hex
      if full.allSatisfy({ $0.isHexDigit }), let n = Int(full,radix:16) {
        return .color(n >> 16, (n >> 8) & 255, n & 255)
      }
    }
    if text.utf8.count < 8192, !text.contains(where: { $0.isWhitespace }),
       let url = URL(string:text,encodingInvalidCharacters:false),
       ["http","https"].contains(url.scheme?.lowercased() ?? ""),
       url.host?.isEmpty == false, url.user == nil, url.password == nil { return .web(url) }
    if text.hasPrefix("{") || text.hasPrefix("["),
      (try? JSONSerialization.jsonObject(with:Data(text.utf8))) != nil { return .json }
    if text.range(of: #"(?m)^\s*(?:func |def |class |function |import |#include |(?:const|let|var) [\w$]+\s*[:=]|public (?:class|static)|select .+ [fF][rR][oO][mM] )"#,options:[.regularExpression,.caseInsensitive]) != nil
      || text.hasPrefix("#!/") { return .code }
    return nil
  }
  func output(_ original: String) -> String? {
    switch self {
    case .web: return nil
    case let .color(r,g,b): return "rgb(\(r), \(g), \(b))"
    case .json:
      guard let object = try? JSONSerialization.jsonObject(with:Data(original.utf8)),
        let data = try? JSONSerialization.data(withJSONObject:object,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]) else { return nil }
      return String(decoding:data,as:UTF8.self)
    case .code:
      let fence = String(repeating:"\u{60}",count:max(3,(original.split(whereSeparator:{ $0 != "\u{60}" }).map(\.count).max() ?? 0)+1))
      return fence+"\n"+original+"\n"+fence
    }
  }
}

struct ClipItem: Identifiable {
  fileprivate(set) var id = UUID()
  let kind: ClipKind
  fileprivate(set) var title: String
  fileprivate(set) var detail: String
  let searchable: String
  // A repeat copy reuses the card ID but may come from a different app.
  // Pinning and thumbnail updates preserve this revision.
  fileprivate(set) var searchRevision = UUID()
  fileprivate(set) var date = Date()
  // Reusing a card changes its position, never its copy time or expiry.
  fileprivate(set) var recency: UInt64 = 0
  fileprivate(set) var pinned = false
  fileprivate(set) var thumbnail: NSImage?
  fileprivate var thumbnailIsFullSize = false
  fileprivate(set) var isImagePreview = false
  fileprivate(set) var isPreviewPending = false
  var canPreview: Bool { isImagePreview || kind == .text || kind == .link }
  var hasImageCard: Bool { isImagePreview || isPreviewPending || kind == .image }
  fileprivate var previewFile: URL?
  fileprivate(set) var sourceIcon: NSImage? = nil
  fileprivate(set) var sourceName: String?
  fileprivate(set) var sourceBundleID: String?
  let payload: ClipPayload
  let byteCount: Int
  var suggestion: ClipSuggestion? = nil

  @MainActor
  func enlargedImage() async -> NSImage? {
    guard !Task.isCancelled else { return nil }
    // A small image is already decoded at its full resolution. Reopening the
    // file here can show a different image if the original was replaced.
    if thumbnailIsFullSize, let thumbnail { return thumbnail }
    // The first file in a mixed selection may be a document. Keep the same
    // image as the card even if other files have changed since copying.
    let source = previewFile.map { ClipPayload.files([$0]) } ?? payload
    guard let result = await ClipImages.shared.load(source, maxPixel: 1_600), !Task.isCancelled
    else { return nil }
    return NSImage(cgImage: result.image, size: .zero)
  }

  fileprivate func matches(_ other: Self) -> Bool {
    if case .text(let a, let url, _) = payload,
      case .text(let b, let otherURL, _) = other.payload
    {
      return a.utf8.elementsEqual(b.utf8) && (url ?? a) == (otherURL ?? b)
    }
    return byteCount == other.byteCount && payload == other.payload
  }

  // Resolve IDs from the current history snapshot without silently dropping
  // expired items or changing the user's selection order.
  static func ordered(_ ids: [UUID], in items: [Self]) -> [Self]? {
    guard let first = ids.first else { return nil }
    if ids.count == 1 {
      return items.first { $0.id == first }.map { [$0] }
    }
    let indices = Dictionary(uniqueKeysWithValues: items.indices.map { (items[$0].id, $0) })
    var selection: [Self] = []
    selection.reserveCapacity(ids.count)
    for id in ids {
      guard let index = indices[id] else { return nil }
      selection.append(items[index])
    }
    return selection
  }
}

// Decode one preview at a time on a background executor, sharing no full-size
// image cache between the strip and the on-demand preview window.
private actor ClipImages {
  static let shared = ClipImages()
  private static let extensions: Set<String> = [
    "png", "apng", "jpg", "jpeg", "jpe", "heic", "heif", "webp", "tif", "tiff", "gif",
    "bmp", "avif", "jp2", "jxl", "dng", "ico",
  ]

  struct Preview {
    let image: CGImage
    let dimensions: String
    let format: String
    let isFullSize: Bool
    var file: URL?
  }

  nonisolated static func candidate(_ url: URL) -> Bool {
    url.isFileURL && !url.hasDirectoryPath
      && ["", "localhost"].contains(url.host?.lowercased() ?? "")
      && extensions.contains(url.pathExtension.lowercased())
  }

  func load(_ payload: ClipPayload, maxPixel: Int) async -> Preview? {
    guard !Task.isCancelled else { return nil }
    switch payload {
    case .image(let bytes, _):
      return autoreleasepool { render(bytes, maxPixel: maxPixel) }
    case .files(let files):
      var candidates = Array(files.lazy.filter(Self.candidate).prefix(16))
      // An advertised file URL may precede a writable file's first complete bytes.
      // Sleep outside the file scope so other cards can decode in the meantime.
      for delay in [0, 80, 180, 360, 700] {
        guard !candidates.isEmpty, !Task.isCancelled else { return nil }
        if delay > 0 {
          do { try await Task.sleep(for: .milliseconds(delay)) } catch { return nil }
        }
        guard let excluded = Self.remoteMounts() else { continue }
        var waiting: [URL] = []
        for url in candidates {
          guard !Task.isCancelled else { return nil }
          // Drain temporary file buffers and ImageIO objects before the next
          // candidate, including when a large selection has invalid images.
          let preview: Preview? = autoreleasepool {
            switch Self.localData(url, excluding: excluded) {
            case .skip: break
            case .waiting: waiting.append(url)
            case .bytes(let data):
              if var result = render(data, maxPixel: maxPixel) {
                result.file = url
                return result
              }
              if !Task.isCancelled && (data.count < 512
                || CGImageSourceCreateWithData(data as CFData, nil)
                  .map({ CGImageSourceGetStatus($0) == .statusIncomplete }) == true)
              {
                waiting.append(url)
              }
            }
            return nil
          }
          if let preview { return preview }
        }
        candidates = waiting
      }
      return nil
    case .text: return nil
    }
  }

  private func render(_ bytes: Data, maxPixel: Int) -> Preview? {
    let metadata = [kCGImageSourceShouldCache: false] as CFDictionary
    guard !Task.isCancelled, let source = CGImageSourceCreateWithData(bytes as CFData, metadata),
      let type = CGImageSourceGetType(source) as String?, let uti = UTType(type),
      uti.conforms(to: .image), let ext = uti.preferredFilenameExtension,
      Self.extensions.contains(ext.lowercased()),
      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, metadata) as? [CFString: Any],
      let w = props[kCGImagePropertyPixelWidth] as? Int,
      let h = props[kCGImagePropertyPixelHeight] as? Int,
      w > 0, h > 0, w <= 100_000_000 / h, !Task.isCancelled
    else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixel,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
      !Task.isCancelled
    else { return nil }
    let rotated = (props[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
    return Preview(
      image: image, dimensions: rotated ? "\(h) × \(w)" : "\(w) × \(h)",
      format: ext == "jpg" ? "JPEG" : ext.uppercased(),
      isFullSize: image.width == (rotated ? h : w) && image.height == (rotated ? w : h))
  }

  // Consult the cached mount table before doing any I/O on a copied path.
  private static func remoteMounts() -> [String]? {
    var mounts: UnsafeMutablePointer<statfs>?
    let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
    guard count > 0, let mounts else { return nil }
    defer { free(mounts) }
    return UnsafeBufferPointer(start: mounts, count: Int(count)).compactMap { volume in
      guard volume.f_flags & UInt32(MNT_LOCAL | MNT_AUTOMOUNTED) != UInt32(MNT_LOCAL)
      else { return nil }
      return withUnsafeBytes(of: volume.f_mntonname) {
        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self).lowercased() + "/"
      }
    }
  }

  private enum FileRead {
    case bytes(Data)
    case waiting, skip
    static func failure(_ code: Int32) -> Self {
      switch code {
      case ENOENT, EINTR, EBUSY, EAGAIN, EACCES, EPERM, ESTALE: return .waiting
      default: return .skip
      }
    }
  }

  private static func localData(_ url: URL, excluding mounts: [String]) -> FileRead {
    var path = url.path
    if path.hasPrefix("/tmp/") || path.hasPrefix("/var/") { path = "/private" + path }
    guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("//"),
      !path.contains("/../"), !path.contains("/./"),
      !mounts.contains(where: path.lowercased().hasPrefix)
    else { return .skip }
    // Keep the no-download policy thread-local and synchronous. No suspension
    // may occur until the previous value has been restored.
    let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
    let old = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
    guard old >= 0,
      setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
    else { return .skip }
    defer { _ = setiopolicy_np(policy, IOPOL_SCOPE_THREAD, old) }
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    var metadata = stat()
    guard fstatat(AT_FDCWD, path, &metadata, AT_SYMLINK_NOFOLLOW_ANY) == 0
    else { return .failure(errno) }
    guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_flags & UInt32(SF_DATALESS) == 0,
      metadata.st_size <= 64 * 1_048_576, !Task.isCancelled
    else { return .skip }
    guard metadata.st_size > 0 else { return .waiting }
    let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
    guard fd >= 0 else { return .failure(errno) }
    defer { close(fd) }
    var volume = statfs()
    var opened = stat()
    guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
      fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
      opened.st_flags & UInt32(SF_DATALESS) == 0, !Task.isCancelled
    else { return .skip }
    guard metadata.st_dev == opened.st_dev, metadata.st_ino == opened.st_ino,
      metadata.st_size == opened.st_size
    else { return .waiting }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    guard let bytes = try? file.read(upToCount: Int(opened.st_size)),
      bytes.count == opened.st_size, fstat(fd, &opened) == 0,
      metadata.st_size == opened.st_size,
      metadata.st_mtimespec.tv_sec == opened.st_mtimespec.tv_sec,
      metadata.st_mtimespec.tv_nsec == opened.st_mtimespec.tv_nsec
    else { return .waiting }
    return .bytes(bytes)
  }
}

@MainActor
final class ClipHistory: ObservableObject {
  @Published private(set) var items: [ClipItem] = []
  var capacity = 50 {
    didSet {
      let excess = items.count - capacity
      if excess > 0 { remove(Set(items.reversed().filter { !$0.pinned }.prefix(excess).map(\.id))) }
    }
  }
  func reorderPinned(_ source: UUID, before target: UUID) -> Bool {
    guard source != target, let from = items.firstIndex(where: { $0.id == source && $0.pinned }),
      let to = items.firstIndex(where: { $0.id == target && $0.pinned }) else { return false }
    var next = items
    let moved = next.remove(at: from)
    next.insert(moved, at: to)
    let ranks = next.prefix(while: \.pinned).map(\.recency).sorted(by: >)
    for i in ranks.indices { next[i].recency = ranks[i] }
    items = next
    return true
  }
  private let board: NSPasteboard
  private var generation: Int
  private var recency: UInt64 = 0
  private var pendingRead: Task<Void, Never>?
  private var previews: [UUID: Task<Void, Never>] = [:]
  private static let mib = 1_048_576
  private static let sourceType = NSPasteboard.PasteboardType("org.nspasteboard.source")

  init(board: NSPasteboard = .general) {
    self.board = board
    generation = board.changeCount
  }

  var excludedApps: Set<String> = [] {
    didSet { ignoreCurrent() }
  }

  // The cleanup timer may not have fired since the Mac woke up. Pausing
  // collection must not extend the lifetime of previous copies.
  func prepareForDisplay(recording: Bool, lifetime: Int, now: Date = Date()) {
    expire(after: lifetime, now: now)
    if recording { poll() }
  }

  func expire(after seconds: Int, now: Date = Date()) {
    guard seconds > 0 else { return }
    expire(before: now.addingTimeInterval(-Double(seconds)))
  }

  func expire(before cutoff: Date) {
    let expired = items.filter { !$0.pinned && $0.date <= cutoff }
    guard !expired.isEmpty else { return }
    for item in expired { previews.removeValue(forKey: item.id)?.cancel() }
    items.removeAll { !$0.pinned && $0.date <= cutoff }
  }

  private func excluded(_ identifier: String) -> Bool {
    Self.isSensitive(identifier) || excludedApps.contains(identifier.lowercased())
  }

  func ignoreCurrent() { begin(board.changeCount) }

  private func begin(_ current: Int) {
    pendingRead?.cancel()
    pendingRead = nil
    generation = current
  }

  func poll() {
    let current = board.changeCount
    guard generation != current else { return }
    begin(current)
    let frontmost = board.name == .general ? NSWorkspace.shared.frontmostApplication : nil
    if let app = frontmost?.bundleIdentifier, excluded(app) { return }
    guard !capture(current, source: frontmost) else { return }
    // clearContents can advance changeCount before writeObjects supplies data.
    // Retry only that transaction. A new copy, pause, clear or write cancels it.
    pendingRead = Task { [weak self] in
      let delays = [60, 140, 300, 550]
      for (index, delay) in delays.enumerated() {
        do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
        guard let self, !Task.isCancelled, self.generation == current,
          self.board.changeCount == current
        else { return }
        if self.capture(current, source: frontmost, lastAttempt: index == delays.count - 1) {
          break
        }
      }
      self?.pendingRead = nil
    }
  }

  /// False means the producer has not finished writing the current transaction.
  private func capture(
    _ current: Int, source frontmost: NSRunningApplication?,
    lastAttempt: Bool = false
  ) -> Bool {
    guard board.changeCount == current else { return true }
    if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny { return true }
    if board.name == .general, let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
      excluded(app)
    {
      return true
    }
    guard let entries = board.pasteboardItems, let first = entries.first else { return false }
    guard entries.count <= 1_024, !entries.contains(where: Self.isExcluded) else { return true }
    if !excludedApps.isEmpty {
      let types = board.types ?? []
      if entries.contains(where: { Self.sourceIdentifier(for: $0, boardTypes: types).map(excluded) == true }) {
        return true
      }
    }
    var waiting = first.types.isEmpty
    guard var next = read(first, count: entries.count, waiting: &waiting, lastAttempt: lastAttempt)
    else { return !waiting }
    guard board.changeCount == current else { return true }
    if board.name == .general {
      let types = next.kind == .files ? board.types ?? [] : []
      let identifier = Self.sourceIdentifier(for: first, boardTypes: types)
      guard board.changeCount == current else { return true }
      Self.attachSource(identifier, fallback: frontmost, to: &next)
    }
    var updated = items
    var keepPendingImage = false
    if let index = updated.firstIndex(where: { $0.matches(next) }) {
      let old = updated.remove(at: index)
      next.id = old.id
      next.pinned = old.pinned
      if case .image = next.payload {
        // Raw image bytes match exactly. File URLs can change on disk, so
        // those must always be decoded afresh on another copy.
        keepPendingImage = old.isPreviewPending && previews[old.id] != nil
        next.thumbnail = old.thumbnail
        next.thumbnailIsFullSize = old.thumbnailIsFullSize
        next.isImagePreview = old.isImagePreview
      }
    }
    switch next.payload {
    case .image: next.isPreviewPending = !next.isImagePreview
    case .files(let urls): next.isPreviewPending = urls.contains(where: ClipImages.candidate)
    case .text: break
    }
    recency += 1
    next.recency = recency
    updated.insert(next, at: next.pinned ? 0 : updated.prefix(while: \.pinned).count)
    var bytes = updated.reduce(0) { $0 + $1.byteCount }
    while updated.count > capacity || bytes > 96 * Self.mib {
      guard let index = updated.lastIndex(where: { !$0.pinned }),
        updated[index].id != next.id
      else { return true }
      bytes -= updated.remove(at: index).byteCount
    }
    for id in Array(previews.keys) where !updated.contains(where: { $0.id == id }) {
      previews.removeValue(forKey: id)?.cancel()
    }
    items = updated
    if keepPendingImage { return true }
    previews.removeValue(forKey: next.id)?.cancel()
    if next.isPreviewPending { loadThumbnail(next.payload, id: next.id) }
    return true
  }

  func remove(_ id: UUID) { remove([id]) }

  func remove(_ ids: Set<UUID>) {
    guard !ids.isEmpty else { return }
    for id in ids { previews.removeValue(forKey: id)?.cancel() }
    items.removeAll { ids.contains($0.id) }
  }

  // Never evict a newer copy or extend the original privacy deadline for undo.
  func restore(_ cards: [(Int, ClipItem)], lifetime: Int) -> Set<UUID> {
    let cutoff = lifetime > 0 ? Date().addingTimeInterval(-Double(lifetime)) : Date.distantPast
    var updated = items
    var bytes = items.reduce(0) { $0 + $1.byteCount }
    var restored = Set<UUID>()
    for (index, item) in cards {
      guard item.pinned || item.date > cutoff, updated.count < capacity,
        bytes + item.byteCount <= 96 * Self.mib,
        !updated.contains(where: { $0.id == item.id || $0.matches(item) }) else { continue }
      let position = item.pinned ? min(index, updated.prefix(while: \.pinned).count)
        : updated.firstIndex { !$0.pinned && $0.recency < item.recency } ?? updated.count
      updated.insert(item, at: position)
      bytes += item.byteCount
      restored.insert(item.id)
    }
    if !restored.isEmpty {
      items = updated
      for item in updated where restored.contains(item.id) && item.isPreviewPending {
        loadThumbnail(item.payload, id: item.id)
      }
    }
    return restored
  }

  func clear() {
    ignoreCurrent()
    previews.values.forEach { $0.cancel() }
    previews.removeAll()
    items.removeAll()
  }

  func togglePin(_ id: UUID) {
    guard let index = items.firstIndex(where: { $0.id == id }) else { return }
    var updated = items
    var entry = updated.remove(at: index)
    entry.pinned.toggle()
    if entry.pinned {
      updated.insert(entry, at: 0)
    } else {
      let insertion = updated.firstIndex { !$0.pinned && $0.recency < entry.recency }
      updated.insert(entry, at: insertion ?? updated.endIndex)
    }
    items = updated
  }

  @discardableResult
  func write(_ item: ClipItem, plain: Bool = false) -> Bool {
    write([item], plain: plain)
  }

  @discardableResult
  func write(_ items: [ClipItem], plain: Bool = false) -> Bool {
    guard let objects = Self.objects(for: items, plain: plain) else { return false }
    board.clearContents()
    defer { ignoreCurrent() }
    guard board.writeObjects(objects) else { return false }
    promote(items)
    return true
  }

  private func promote(_ selection: [ClipItem]) {
    // Resolve current cards so a delayed action cannot restore deleted data or stale thumbnails.
    var updated = items
    let indices = Dictionary(uniqueKeysWithValues: updated.indices.map { (updated[$0].id, $0) })
    for item in selection.reversed() {
      guard let index = indices[item.id] else { continue }
      recency += 1
      updated[index].recency = recency
    }
    updated.sort {
      if $0.pinned != $1.pinned { return $0.pinned }
      return $0.recency > $1.recency
    }
    items = updated
  }

  @discardableResult
  func stage(_ item: ClipItem, on privateBoard: NSPasteboard) -> Bool {
    guard privateBoard.name != .general, let objects = Self.objects(for: [item], plain: false)
    else { return false }
    privateBoard.clearContents()
    defer { if privateBoard === board { ignoreCurrent() } }
    return privateBoard.writeObjects(objects)
  }

  // Validate the entire selection before replacing any pasteboard contents.
  private static func objects(for items: [ClipItem], plain: Bool) -> [NSPasteboardWriting]? {
    guard let first = items.first else { return nil }
    switch first.payload {
    case .files(let urls):
      if items.count == 1 { return urls as [NSURL] }
      var seen: Set<URL> = []
      var merged: [NSURL] = []
      for item in items {
        guard case .files(let group) = item.payload else { return nil }
        for url in group where seen.insert(url.standardizedFileURL).inserted {
          merged.append(url as NSURL)
        }
      }
      return merged
    case .image:
      // Avoid constructing potentially large pasteboard items if another
      // selected card makes the operation unsupported.
      guard items.allSatisfy({ $0.kind == .image }) else { return nil }
      var images: [NSPasteboardItem] = []
      images.reserveCapacity(items.count)
      for item in items {
        let copy = NSPasteboardItem()
        guard case .image(let data, let type) = item.payload, copy.setData(data, forType: .init(type))
        else { return nil }
        images.append(copy)
      }
      return images
    case .text(let value, let url, let formats):
      if items.count > 1 {
        var lines = [String]()
        for item in items {
          guard case .text(let text, let address, _) = item.payload else { return nil }
          lines.append(address ?? text)
        }
        return [lines.joined(separator: "\n") as NSString]
      }
      let copy = NSPasteboardItem()
      guard copy.setString(value, forType: .string) else { return nil }
      if !plain {
        if let url { copy.setString(url, forType: .URL) }
        for (type, data) in formats { copy.setData(data, forType: .init(type)) }
      }
      return [copy]
    }
  }

  private static func isSensitive(_ identifier: String) -> Bool {
    let lower = identifier.lowercased()
    return [
      "concealed", "transient", "autogenerated", "auto-generated", "password", "agilebits",
      "bitwarden", "dashlane", "keepass", "strongbox", "lastpass", "protonpass", "proton.pass",
      "nordpass", "enpass", "keychainaccess",
    ].contains(where: lower.contains)
  }

  private static func isExcluded(_ entry: NSPasteboardItem) -> Bool {
    if entry.types.contains(where: { isSensitive($0.rawValue) }) { return true }
    return entry.types.contains(sourceType)
      && entry.string(forType: sourceType).map(isSensitive) == true
  }

  static func sourceIdentifier(
    for entry: NSPasteboardItem, boardTypes: [NSPasteboard.PasteboardType]
  ) -> String? {
    if entry.types.contains(sourceType), let identifier = entry.string(forType: sourceType),
      !identifier.isEmpty, identifier.utf8.count < 256
    {
      return identifier
    }
    // Finder advertises this on the whole pasteboard, not on the individual
    // file items. The frontmost app may already have changed by the next poll.
    if entry.types.contains(.fileURL), boardTypes.contains(.init("com.apple.finder.noderef")) {
      return "com.apple.finder"
    }
    return nil
  }

  private static func attachSource(
    _ identifier: String?, fallback: NSRunningApplication?,
    to item: inout ClipItem
  ) {
    var app = fallback
    if let identifier, identifier != fallback?.bundleIdentifier {
      app =
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first ?? fallback
    }
    item.sourceName = app?.localizedName
    item.sourceBundleID = app?.bundleIdentifier
    // Retain only a 64-point, 2x bitmap, independent of the application and its full icon.
    var frame = CGRect(x: 0, y: 0, width: 96, height: 96)
    guard let icon = app?.icon?.cgImage(forProposedRect: &frame, context: nil, hints: nil),
      let context = CGContext(
        data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue)
    else { return }
    context.interpolationQuality = .high
    context.draw(icon, in: CGRect(x: 0, y: 0, width: 128, height: 128))
    guard let bitmap = context.makeImage() else { return }
    item.sourceIcon = NSImage(cgImage: bitmap, size: NSSize(width: 64, height: 64))
  }

  private func read(
    _ entry: NSPasteboardItem, count: Int, waiting: inout Bool,
    lastAttempt: Bool
  ) -> ClipItem? {
    if entry.types.contains(.fileURL) {
      guard
        let urls = board.readObjects(
          forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
        let first = urls.first, urls.count == count
      else {
        waiting = true
        return nil
      }
      let bytes = urls.reduce(0) { $0 + $1.absoluteString.utf8.count }
      guard bytes <= Self.mib else { return nil }
      // Display a type icon while local image previews are being decoded.
      let type = UTType(filenameExtension: first.pathExtension) ?? .item
      let icon = NSWorkspace.shared.icon(for: first.hasDirectoryPath ? .folder : type)
      let detail = count > 1 ? "\(count) 个项目" : first.deletingLastPathComponent().lastPathComponent
      return ClipItem(
        kind: .files, title: first.lastPathComponent, detail: detail,
        searchable: urls.map(\.lastPathComponent).joined(separator: "\n"), thumbnail: icon,
        payload: .files(urls), byteCount: bytes)
    }
    for (type, name) in [
      (NSPasteboard.PasteboardType.png, "PNG"), (.init("public.jpeg"), "JPEG"),
      (.init("public.heic"), "HEIC"), (.init("public.heif"), "HEIF"),
      (.init("org.webmproject.webp"), "WebP"), (.init("com.compuserve.gif"), "GIF"),
      (.init("public.avif"), "AVIF"), (.init("com.microsoft.bmp"), "BMP"),
      (.tiff, "TIFF"),
    ] where entry.types.contains(type) {
      guard let data = entry.data(forType: type), !data.isEmpty else {
        waiting = true
        continue
      }
      let metadata = [kCGImageSourceShouldCache: false] as CFDictionary
      guard data.count <= 64 * Self.mib,
        let source = CGImageSourceCreateWithData(data as CFData, metadata),
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, metadata) as? [CFString: Any],
        let w = props[kCGImagePropertyPixelWidth] as? Int,
        let h = props[kCGImagePropertyPixelHeight] as? Int,
        w > 0, h > 0, w <= 100_000_000 / h
      else { continue }
      let rotated = (props[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
      let detail = rotated ? "\(h) × \(w) · \(name)" : "\(w) × \(h) · \(name)"
      return ClipItem(
        kind: .image, title: "图片", detail: detail, searchable: "图片 截图 \(detail)",
        payload: .image(data, type: type.rawValue), byteCount: data.count)
    }
    // If both image and text are advertised, a title arriving first should not
    // permanently turn a picture into a text card.
    if waiting && !lastAttempt { return nil }
    let url = entry.types.contains(.URL) ? entry.string(forType: .URL) : nil
    guard let value = entry.string(forType: .string) ?? url, !value.isEmpty,
      value.utf8.count <= 2 * Self.mib, (url?.utf8.count ?? 0) <= Self.mib
    else { return nil }
    var bytes = value.utf8.count + (url?.utf8.count ?? 0)
    var formats: [String: Data] = [:]
    for type in [NSPasteboard.PasteboardType.rtf, .html] where entry.types.contains(type) {
      if let data = entry.data(forType: type), data.count <= 4 * Self.mib {
        formats[type.rawValue] = data
        bytes += data.count
      }
    }
    let address = url ?? value
    let link =
      address.utf8.count <= 8192 ? URL(string: address, encodingInvalidCharacters: false) : nil
    let isLink =
      url != nil || ["http", "https", "ftp", "mailto"].contains(link?.scheme?.lowercased() ?? "")
    return ClipItem(
      kind: isLink ? .link : .text, title: String((isLink ? address : value).prefix(200)),
      detail: isLink ? (link?.host ?? "链接") : "\(value.count) 个字符",
      searchable: value == address ? value : value + "\n" + address,
      payload: .text(value, url: url, formats: formats), byteCount: bytes,
      suggestion: ClipSuggestion.classify(isLink ? address : value))
  }

  // Rebuild transient UI state only after the full backup has been authenticated.
  func restoreBackup(_ records: [(ClipPosition, ClipRecord)]) {
    guard items.isEmpty else { return }
    var restored = [ClipItem]()
    for (position, record) in records {
      var item = record.item()
      item.id = position.id
      item.searchRevision = position.revision
      item.recency = position.recency
      item.pinned = position.pinned
      item.date = position.date
      item.sourceName = record.source
      item.sourceBundleID = record.bundleID
      if let id = record.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
        item.sourceIcon = NSWorkspace.shared.icon(forFile: url.path)
      }
      switch item.payload {
      case .image: item.isPreviewPending = true
      case .files(let urls):
        item.isPreviewPending = urls.contains(where: ClipImages.candidate)
        if let first = urls.first {
          item.thumbnail = NSWorkspace.shared.icon(for: first.hasDirectoryPath ? .folder :
            UTType(filenameExtension: first.pathExtension) ?? .item)
        }
      case .text: break
      }
      recency = max(recency, item.recency)
      restored.append(item)
    }
    items = restored
    for item in restored where item.isPreviewPending { loadThumbnail(item.payload, id: item.id) }
  }

  func releaseThumbnails() {
    var next = items
    for i in next.indices where next[i].isImagePreview {
      next[i].thumbnail = nil
      next[i].thumbnailIsFullSize = false
    }
    items = next
  }

  func rebuildThumbnails() {
    for item in items where item.isImagePreview && item.thumbnail == nil && previews[item.id] == nil {
      loadThumbnail(item.payload, id: item.id)
    }
  }

  private func loadThumbnail(_ payload: ClipPayload, id: UUID) {
    previews[id] = Task(priority: .utility) { [weak self] in
      let result = await ClipImages.shared.load(payload, maxPixel: 512)
      guard !Task.isCancelled, let self else { return }
      self.previews[id] = nil
      guard let index = self.items.firstIndex(where: { $0.id == id }) else { return }
      var item = self.items[index]
      item.isPreviewPending = false
      guard let result else {
        self.items[index] = item
        return
      }
      item.thumbnail = NSImage(cgImage: result.image, size: .zero)
      item.thumbnailIsFullSize = result.isFullSize
      item.isImagePreview = true
      if case .files(let urls) = payload {
        item.previewFile = result.file
        item.title = result.file?.lastPathComponent ?? item.title
        item.detail =
          urls.count > 1
          ? "\(urls.count) 个项目 · \(result.dimensions)"
          : "\(result.dimensions) · \(result.format)"
      }
      self.items[index] = item
    }
  }
}

// Separate ordering and expiry from immutable payloads. Thumbnail updates never
// require rewriting a full image or a large rich-text representation.
struct ClipPosition: Codable, Equatable {
  let id: UUID
  let revision: UUID
  let date: Date
  let recency: UInt64
  let pinned: Bool

  init(_ item: ClipItem) {
    id = item.id
    revision = item.searchRevision
    date = item.date
    recency = item.recency
    pinned = item.pinned
  }
}

struct ClipRecord: Codable {
  let kind: ClipKind
  let title: String
  let detail: String
  let source: String?
  let bundleID: String?
  let payload: ClipPayload
  let byteCount: Int

  init(_ item: ClipItem) {
    kind = item.kind
    title = item.title
    detail = item.detail
    source = item.sourceName
    bundleID = item.sourceBundleID
    payload = item.payload
    byteCount = item.byteCount
  }

  func item() -> ClipItem {
    let searchable: String
    var suggestion: ClipSuggestion?
    switch payload {
    case .text(let value, let url, _):
      let address = url ?? value
      searchable = value == address ? value : value + "\n" + address
      suggestion = ClipSuggestion.classify(kind == .link ? address : value)
    case .files(let urls): searchable = urls.map(\.lastPathComponent).joined(separator: "\n")
    case .image: searchable = "图片 截图 \(detail)"
    }
    return ClipItem(kind: kind, title: title, detail: detail, searchable: searchable,
                    payload: payload, byteCount: byteCount, suggestion: suggestion)
  }
}
