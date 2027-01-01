import AppKit
import ImageIO

@main @MainActor
struct ClipTests {
  private final class LazyImage: NSObject, NSPasteboardItemDataProvider {
    let png: Data
    let addedType: NSPasteboard.PasteboardType?
    init(_ png: Data, adding type: NSPasteboard.PasteboardType?) { self.png = png; addedType = type }
    func pasteboard(_ board: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
      let count = board?.changeCount
      if let addedType {
        precondition(board?.setString("file:///tmp/protected.png", forType: addedType) == true)
      }
      precondition(board?.changeCount == count)
      precondition(item.setData(png, forType: type))
    }
  }

  private final class LazyFile: NSObject, NSPasteboardItemDataProvider {
    let file: URL
    let replacement: URL?
    private(set) var requests = 0
    init(_ file: URL, replacingFirstWith replacement: URL?) {
      self.file = file
      self.replacement = replacement
    }
    func pasteboard(_ board: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
      requests += 1
      if let replacement {
        precondition(board?.setString(replacement.absoluteString, forType: .fileURL) == true)
      }
      precondition(item.setString(file.absoluteString, forType: type))
    }
  }

  @MainActor private final class InterruptingProvider: NSObject, NSPasteboardItemDataProvider {
    let supply: @MainActor (NSPasteboard.PasteboardType) -> String
    private(set) var requests = 0
    init(_ supply: @escaping @MainActor (NSPasteboard.PasteboardType) -> String) {
      self.supply = supply
    }
    private func answer(_ type: NSPasteboard.PasteboardType) -> String {
      requests += 1
      return supply(type)
    }
    nonisolated func pasteboard(_ board: NSPasteboard?, item: NSPasteboardItem,
                                provideDataForType type: NSPasteboard.PasteboardType) {
      let value = MainActor.assumeIsolated { answer(type) }
      precondition(item.setString(value, forType: type))
    }
    // addTypes(_:owner:) uses the original pasteboard owner callback.
    @objc func pasteboard(_ board: NSPasteboard, provideDataForType type: NSPasteboard.PasteboardType) {
      precondition(board.setString(answer(type), forType: type))
    }
  }

  private static func checkInterruptedReads(on board: NSPasteboard) async throws {
    let copies: [(String, [NSPasteboard.PasteboardType])] = [
      ("test.owner", [.init("org.nspasteboard.source"), .string]),
      ("https://example.invalid/", [.URL, .string]),
      ("Synthetic", [.string, .rtf, .html]),
      (String(repeating: "Synthetic ", count: 18_000), [.string]),
      ("", [.fileURL]),
    ]
    for shared in [false, true] {
      for ignore in [true, false] {
        for (value, types) in copies {
          let history = ClipHistory(board: board, shared: shared)
          let provider = InterruptingProvider { [weak history] _ in
            if ignore { history?.ignoreCurrent() } else { history?.cancelPendingRead() }
            return value
          }
          let item = NSPasteboardItem()
          precondition(item.setDataProvider(provider, forTypes: types))
          board.clearContents()
          precondition(board.writeObjects([item]) && provider.requests == 0)
          let generation = board.changeCount
          history.poll()
          let deadline = ContinuousClock.now + .seconds(3)
          while provider.requests == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
          }
          // The first requested representation cancelled the transaction.
          // Even other formats declared on this same item must stay unread.
          precondition(provider.requests == 1 && !history.isScreening && history.pendingChange == nil)
          if value.isEmpty {
            // An empty URL would normally schedule a retry after 60 ms.
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            precondition(board.setString(file.absoluteString, forType: .fileURL))
            try await Task.sleep(for: .milliseconds(150))
          }
          history.poll()
          precondition(board.changeCount == generation && history.items.isEmpty && !history.pendingWrite().isObserved)
          board.clearContents()
          precondition(board.setString("Next", forType: .string))
          history.poll()
          while history.pendingChange != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
          }
          precondition(history.items.map(\.title) == ["Next"])
        }
      }
    }
    print("PASS · cancelling inside a lazy provider prevents recording, screening and retries for that owner only")
  }

  private static func checkInterruptedWrites(on board: NSPasteboard) {
    let values: [NSPasteboard.PasteboardType: String] = [
      .URL: "https://example.invalid/", .string: "Synthetic",
      .html: "<p>Synthetic</p>", .rtf: "{\\rtf1\\ansi Synthetic}",
      .fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).absoluteString,
    ]
    let rich: [NSPasteboard.PasteboardType] = [.URL, .string, .html, .rtf]
    for ignore in [true, false] {
      for promised in [rich, Array(rich.dropFirst()), Array(rich.dropFirst(2)), [.fileURL]] {
        let history = ClipHistory(board: board)
        let provider = InterruptingProvider { [weak history] type in
          if ignore { history?.ignoreCurrent() } else { history?.cancelPendingRead() }
          return values[type]!
        }
        board.clearContents()
        for type in promised == [.fileURL] ? promised : rich {
          precondition(board.setString(values[type]!, forType: type))
        }
        history.poll()
        let pending = history.pendingWrite()
        precondition(pending.isObserved && history.canReplaceObservedCopy(pending))
        // Promise exactly the same bytes and types under the existing owner.
        // Only the cancellation in the first callback should prevent a write.
        board.addTypes(promised, owner: provider)
        precondition(history.write(history.items, pending: pending) == .changed)
        precondition(provider.requests == 1 && board.changeCount == pending.changeCount)
        if ignore {
          let fresh = history.pendingWrite()
          precondition(!fresh.isObserved && history.canReplaceObservedCopy(fresh) && provider.requests == 1)
        }
      }
    }
    print("PASS · cancelling a write check stops at the first promised URL, text, rich format or file batch")
  }

  private static func checkFileCopies(on board: NSPasteboard, in scratch: URL) async throws {
    let first = scratch.appendingPathComponent("笔记 %00 #.txt")
    let second = scratch.appendingPathComponent("e\u{301} %2F.txt")
    let other = scratch.appendingPathComponent("另一份.txt")
    let contents = [Data("first".utf8), Data("second".utf8)]
    try contents[0].write(to: first)
    try contents[1].write(to: second)
    for replacement: URL? in [nil, other] {
      let history = ClipHistory(board: board)
      let promised = NSPasteboardItem()
      let provider = LazyFile(second, replacingFirstWith: replacement)
      precondition(promised.setDataProvider(provider, forTypes: [.fileURL]))
      precondition(promised.setString("https://example.invalid/", forType: .URL))
      board.clearContents()
      precondition(board.writeObjects([first as NSURL, promised]))
      let generation = board.changeCount
      withExtendedLifetime(provider) { history.poll() }
      precondition(board.changeCount == generation)
      if let replacement {
        precondition(board.string(forType: .fileURL) == replacement.absoluteString && history.items.isEmpty)
      } else {
        let item = history.items[0]
        guard case .files(let files) = item.payload else { preconditionFailure() }
        let bytes = try files.map { try Data(contentsOf: $0) }
        precondition(files == [first, second] && bytes == contents)
        precondition(ClipRecord(item).screened(at: ClipPosition(item))?.1.payload == item.payload)
      }
    }

    // A publisher can provide the file type before it has a URL. Keep the
    // transaction pending instead of recording an empty or partial file card.
    let delayed = ClipHistory(board: board)
    let generation = board.clearContents()
    precondition(board.setString("", forType: .fileURL))
    delayed.poll()
    precondition(delayed.items.isEmpty)
    precondition(board.setString(second.absoluteString, forType: .fileURL))
    for _ in 0..<200 where delayed.items.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    precondition(board.changeCount == generation && delayed.items.first?.payload == .files([second]))

    let blocked = ClipHistory(board: board)
    let base = other.absoluteString
    precondition(PasteboardFiles.localURL("file:///") != nil && PasteboardFiles.localURL("file:///a") != nil)
    // Check controls before Foundation can encode them as filename bytes.
    for control in ["\0", "\t", "\n", "\u{1f}", "\u{7f}"] {
      precondition(PasteboardFiles.localURL(base + control) == nil)
    }
    for (raw, escaped) in [("\t", "%09"), ("\u{7f}", "%7F")] {
      board.clearContents()
      precondition(board.setString(base + raw, forType: .fileURL))
      blocked.poll()
      precondition(blocked.items.isEmpty)
      precondition(PasteboardFiles.localURL(base + escaped)?.lastPathComponent == other.lastPathComponent + raw)
    }
    for sequence in ["%00", "%2F", "%2f"] {
      precondition(PasteboardFiles.localURL(base + sequence) == nil)
      let literal = base + "%25" + sequence.dropFirst()
      precondition(PasteboardFiles.localURL(literal)?.lastPathComponent == other.lastPathComponent + sequence)
    }
    let sensitive = scratch.appendingPathComponent("sk-" + String(repeating: "X", count: 24))
    for raw in ["https://example.invalid/", "file:relative.txt", base + "?query", base + "#fragment",
                base + "%00.txt", base + "%2Fname", base + "%2fname", sensitive.absoluteString] {
      let invalid = NSPasteboardItem()
      precondition(invalid.setString(raw, forType: .fileURL))
      precondition(invalid.setString("Title", forType: .string))
      board.clearContents()
      precondition(board.writeObjects([other as NSURL, invalid]))
      blocked.poll()
      precondition(blocked.items.isEmpty)
      let legacy = ClipItem(kind: .files, title: "Old", detail: "", searchable: "",
        payload: .files([other, URL(string: raw)!]), byteCount: base.utf8.count + raw.utf8.count)
      precondition(ClipRecord(legacy).screened(at: ClipPosition(legacy)) == nil)
    }
    // A Finder reference can contain just a file ID on the pasteboard.
    // Screen the resolved filename without discarding a valid reference.
    try contents[0].write(to: sensitive)
    for file in [first, sensitive] {
      guard let reference = (file as NSURL).fileReferenceURL() as NSURL? else { preconditionFailure() }
      let history = ClipHistory(board: board)
      board.clearContents()
      precondition(board.writeObjects([reference]))
      history.poll()
      if file == sensitive {
        precondition(history.items.isEmpty)
      } else {
        guard case .files(let files) = history.items.first?.payload else { preconditionFailure() }
        let bytes = try files.map { try Data(contentsOf: $0) }
        precondition(bytes == [contents[0]] && files.first?.lastPathComponent == first.lastPathComponent)
      }
    }
    print("PASS · native and promised files preserve bytes and order, late URLs retry, changed or invalid batches stay private")
  }

  private static func checkFreshPreviews(on board: NSPasteboard, in scratch: URL, png: Data, jpeg: Data) async throws {
    let fm = FileManager.default
    func copy(_ files: [URL]) -> ClipHistory {
      let history = ClipHistory(board: board)
      board.clearContents()
      precondition(board.writeObjects(files as [NSURL]))
      history.poll()
      precondition(history.items.first?.isPreviewPending == true)
      return history
    }
    func check(_ history: ClipHistory, showing file: URL?, line: UInt = #line) async throws {
      for _ in 0..<300 where history.items.first?.isPreviewPending == true {
        try await Task.sleep(for: .milliseconds(10))
      }
      guard let card = history.items.first, !card.isPreviewPending else {
        preconditionFailure("Initial image decode did not settle", line: line)
      }
      precondition(card.previewFile?.url == file && card.isImagePreview == (file != nil), line: line)
    }

    // poll enqueues the decode on the main actor. Change the file before
    // yielding so the very first read would otherwise see only the new bytes.
    let image = scratch.appendingPathComponent("first-read.png")
    for options: Data.WritingOptions in [[], .atomic] {
      try png.write(to: image)
      let history = copy([image])
      try png.write(to: image, options: options)
      try await check(history, showing: nil)
    }
    let old = scratch.appendingPathComponent("old", isDirectory: true)
    let incoming = scratch.appendingPathComponent("incoming", isDirectory: true)
    for folder in [old, incoming] {
      try fm.createDirectory(at: folder, withIntermediateDirectories: false)
      try png.write(to: folder.appendingPathComponent("same.png"))
    }
    let same = old.appendingPathComponent("same.png")
    let moved = copy([same])
    try fm.moveItem(at: old, to: scratch.appendingPathComponent("prior"))
    try fm.moveItem(at: incoming, to: old)
    try Data().write(to: old.appendingPathComponent("sibling"))
    try await check(moved, showing: nil)
    try await check(copy([same]), showing: same)
    print("PASS · initial previews reject in-place edits, file and directory replacements until a new copy")

    // A late writer may complete an observed empty or partial file. A
    // previously existing file moved to a missing path is not a new file.
    let partial = scratch.appendingPathComponent("partial.png")
    let partialJPEG = scratch.appendingPathComponent("partial.jpg")
    let empty = scratch.appendingPathComponent("empty-replaced.png")
    let replaced = scratch.appendingPathComponent("partial-replaced.png")
    let absent = scratch.appendingPathComponent("missing.png")
    let existing = scratch.appendingPathComponent("already-existed.png")
    try png.write(to: existing)
    for file in [partial, replaced] { try png.prefix(png.count / 2).write(to: file) }
    try jpeg.dropLast(2).write(to: partialJPEG)
    try Data().write(to: empty)
    let growing = copy([partial])
    let growingJPEG = copy([partialJPEG])
    let stale = [copy([empty]), copy([replaced]), copy([absent])]
    try await Task.sleep(for: .milliseconds(150))
    precondition(growing.items.first?.isPreviewPending == true && growingJPEG.items.first?.isPreviewPending == true)
    let trailer = Data(repeating: 0, count: 4096)
    try (png + trailer).write(to: partial)
    try (jpeg + trailer).write(to: partialJPEG)
    for file in [empty, replaced] { try png.write(to: file, options: .atomic) }
    try fm.moveItem(at: existing, to: absent)
    try await check(growing, showing: partial)
    try await check(growingJPEG, showing: partialJPEG)
    for history in stale { try await check(history, showing: nil) }
    precondition(growing.releaseThumbnails() == 1)
    growing.rebuildThumbnail(growing.items[0].id)
    try await check(growing, showing: partial)
    print("PASS · delayed image completion requires the original file and a bound thumbnail can rebuild")

    for scenario in ["new", "new-owner", "moved", "removed"] {
      let folder = scratch.appendingPathComponent(scenario, isDirectory: true)
      try fm.createDirectory(at: folder, withIntermediateDirectories: false)
      let late = folder.appendingPathComponent("expected.png")
      if scenario == "removed" { try png.write(to: late) }
      let pending = copy([late])
      if scenario == "removed" { try fm.removeItem(at: late) }
      try await Task.sleep(for: .milliseconds(150))
      if scenario == "moved" {
        try fm.moveItem(at: folder, to: scratch.appendingPathComponent("moved-old"))
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
      }
      if scenario == "new-owner" { board.clearContents() }
      try png.write(to: late, options: .atomic)
      try await check(pending, showing: scenario == "new" ? late : nil)
    }
    print("PASS · delayed creation requires an absent path, the original parent and a current copy")

    let bad = try (1...16).map { i in
      let file = scratch.appendingPathComponent("invalid-\(i).png")
      try Data(repeating: 0, count: 1024).write(to: file)
      return file
    }
    try await check(copy(Array(bad.prefix(15)) + [image]), showing: image)
    try await check(copy(bad + [image]), showing: nil)
    print("PASS · fresh copies still try up to sixteen image candidates")
  }

  private static func checkSourceIcons() {
    let icons = ClipSourceIcons()
    let context = CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let original = NSImage(cgImage: context.makeImage()!, size: NSSize(width: 512, height: 512))
    let id = "test.clip.source"
    weak var released: NSImage?
    autoreleasepool {
      let first = icons.icon(for: id) { original }!
      released = first
      precondition(first !== original && first.size == NSSize(width: 64, height: 64))
      var rect = CGRect(x: 0, y: 0, width: 128, height: 128)
      let bitmap = first.cgImage(forProposedRect: &rect, context: nil, hints: nil)
      precondition(bitmap?.width == 128 && bitmap?.height == 128)
      for _ in 0..<100 {
        precondition(icons.icon(for: id) { preconditionFailure("Reloaded a live icon") } === first)
      }
      precondition(icons.restoredIcon(for: id) === first)
      let other = icons.icon(for: "test.other") { original }!
      precondition(other !== first)
      for unknown: String? in [nil, ""] {
        let a = icons.icon(for: unknown) { original }!
        let b = icons.icon(for: unknown) { original }!
        precondition(a !== b)
      }
      precondition(icons.restoredIcon(for: "/tmp/not-an-app") == nil)
    }
    precondition(released == nil)
    precondition(icons.icon(for: id) { nil } == nil)
    precondition(icons.icon(for: id) { original } != nil)
    print("PASS · live and restored source icons share bounded pixels only while in use")
  }

  static func main() async throws {
    checkSourceIcons()
    // Match the old raw-byte behavior, including canonical equivalents, NUL,
    // UTF-16 bridged strings, differing URLs and rich text representations.
    let fixtures = ["", "a", "a\0b", "ab", "café", "cafe\u{301}", "中文🚀", "中文😃",
                    String(repeating: "prefix-中文", count: 2000),
                    String(repeating: "prefix-中文", count: 2000) + "x"]
    for a in fixtures {
      for b in fixtures {
        precondition(ClipItem.sameUTF8(a, b) == a.utf8.elementsEqual(b.utf8))
        let bridged = NSString(string: b) as String
        precondition(ClipItem.sameUTF8(a, bridged) == a.utf8.elementsEqual(bridged.utf8))
      }
    }
    // Check the entire split point, including a changed byte outside the
    // fast rejection suffix. Equal ends must never make two copies equal.
    for count in [255, 256, 257, 4096, 131_072] {
      let bytes = [UInt8](repeating: 97, count: count)
      let a = String(decoding: bytes, as: UTF8.self)
      let identical = String(decoding: bytes, as: UTF8.self)
      precondition(ClipItem.sameUTF8(a, identical))
      for position in [0, count / 2, count - 65, count - 64, count - 1] {
        var modified = bytes
        modified[position] = 0
        let b = String(decoding: modified, as: UTF8.self)
        precondition(!ClipItem.sameUTF8(a, b) && !ClipItem.sameUTF8(b, a))
      }
    }
    func comparisonItem(_ text: String, _ url: String? = nil, _ formats: [String: Data] = [:]) -> ClipItem {
      ClipItem(kind: url == nil ? .text : .link, title: text, detail: "", searchable: text,
               payload: .text(text, url: url, formats: formats), byteCount: text.utf8.count + (url?.utf8.count ?? 0))
    }
    precondition(comparisonItem("café").matches(comparisonItem("café", nil, ["public.rtf": Data([1])])))
    precondition(!comparisonItem("café").matches(comparisonItem("cafe\u{301}")))
    precondition(comparisonItem("https://a.example").matches(comparisonItem("https://a.example", "https://a.example")))
    precondition(!comparisonItem("same", "https://a.example").matches(comparisonItem("same", "https://b.example")))
    let longText = String(repeating: "文", count: 1_000)
    let commonURL = "https://example.org/" + String(repeating: "x", count: 500)
    precondition(!comparisonItem(longText, commonURL + "a").matches(comparisonItem(longText, commonURL + "b")))
    precondition(!comparisonItem("a" + longText, commonURL).matches(comparisonItem("b" + longText, commonURL)))
    print("PASS · fast exact UTF-8 comparison preserves rich-copy deduplication and raw URL identity")
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let staging = NSPasteboard.withUniqueName()
    defer { staging.releaseGlobally() }
    try await checkInterruptedReads(on: staging)
    checkInterruptedWrites(on: staging)
    do {
      let watcher = ClipHistory(board: staging)
      staging.clearContents()
      precondition(staging.setData(Data([0xef, 0xbb, 0xbf]) + Data("含字节顺序标记".utf8), forType: .string))
      watcher.poll()
      precondition(watcher.canReplaceObservedCopy(watcher.pendingWrite()))
      for mode in ["text", "representation", "concealed", "paused", "ignored", "excluded", "removed", "expired"] {
        staging.clearContents()
        precondition(staging.setString("原有内容 e\u{301}", forType: .string))
        watcher.poll()
        let receipt = watcher.pendingWrite()
        precondition(receipt.isObserved && watcher.canReplaceObservedCopy(receipt))
        switch mode {
        case "representation": precondition(staging.setString("html", forType: .html))
        case "concealed": precondition(staging.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")))
        default:
          if mode == "paused" { watcher.prepareForDisplay(recording: false, lifetime: 0) }
          if mode == "ignored" { watcher.ignoreCurrent() }
          if mode == "excluded" { watcher.excludedApps = ["example.private"] }
          if mode == "removed" { watcher.remove(watcher.items[0].id) }
          if mode == "expired" { watcher.expire(before: Date().addingTimeInterval(1)) }
          precondition(staging.setString("原有内容 é", forType: .string))
        }
        precondition(staging.changeCount == receipt.changeCount)
        precondition(!watcher.canReplaceObservedCopy(receipt))
        // Only a new explicit action can supersede a changed copy. After a
        // pause or removal, it must not request the old representation.
        let next = watcher.pendingWrite()
        precondition(next.isObserved == (mode == "concealed"))
        precondition(watcher.canReplaceObservedCopy(next) == (mode != "concealed"))
      }
      print("PASS · delayed copy checks only recorded bytes, blocks late privacy markers and allows explicit reselection")
    }
    for mode in ["capacity", "backup", "undo"] {
      let watcher = ClipHistory(board: staging)
      staging.clearContents()
      precondition(staging.setString("Pinned", forType: .string))
      watcher.poll()
      watcher.togglePin(watcher.items[0].id)
      let pinned = watcher.items[0]
      if mode != "capacity" { watcher.remove(pinned.id) }
      staging.clearContents()
      precondition(staging.setString("Current", forType: .string))
      watcher.poll()
      let pending = watcher.pendingWrite()
      precondition(pending.isObserved)
      watcher.capacity = 1
      if mode == "backup" { _ = watcher.restoreBackup([pinned], removed: [], lifetime: 0) }
      if mode == "undo" {
        let boundary = ClipHistory.BackupBoundary(watcher.items)
        _ = watcher.restore([(0, pinned)], lifetime: 0, backup: boundary)
      }
      precondition(watcher.items.map(\.id) == [pinned.id])
      precondition(!watcher.canReplaceObservedCopy(pending))
      let next = watcher.pendingWrite()
      precondition(!next.isObserved && watcher.canReplaceObservedCopy(next))
    }
    print("PASS · eviction during capacity changes, restoration or undo invalidates only an outstanding write")
    do {
      let watcher = ClipHistory(board: staging)
      watcher.excludedApps = ["test.excluded"]
      for source in ["test.password", "test.excluded", "test.allowed"] {
        let entries = ["test.first", source].map { identifier in
          let item = NSPasteboardItem()
          precondition(item.setString("Synthetic", forType: .string))
          precondition(item.setString(identifier, forType: .init("org.nspasteboard.source")))
          return item
        }
        staging.clearContents()
        precondition(staging.writeObjects(entries))
        watcher.poll()
        precondition(watcher.pendingWrite().isObserved == (source == "test.allowed"))
      }
      print("PASS · entries with identical types still check the source of every item")
    }
    do {
      let watcher = ClipHistory(board: staging)
      let promised = NSPasteboardItem()
      let provider = LazyFile(URL(filePath: "/tmp/synthetic.txt"), replacingFirstWith: nil)
      precondition(promised.setDataProvider(provider, forTypes: [.fileURL]))
      staging.clearContents()
      precondition(staging.writeObjects([promised]))
      let unknown = watcher.pendingWrite()
      precondition(!unknown.isObserved && watcher.canReplaceObservedCopy(unknown))
      watcher.prepareForDisplay(recording: false, lifetime: 0)
      let paused = watcher.pendingWrite()
      precondition(!paused.isObserved && watcher.canReplaceObservedCopy(paused))
      precondition(provider.requests == 0)

      staging.clearContents()
      precondition(staging.setString("Synthetic", forType: .string))
      watcher.poll()
      let receipt = watcher.pendingWrite()
      let cancelled = Task {
        try await receipt.waitForPropagation()
        return watcher.write(watcher.items, pending: receipt)
      }
      cancelled.cancel()
      do {
        _ = try await cancelled.value
        preconditionFailure("Cancelled confirmation reached the write")
      } catch is CancellationError {}
      precondition(staging.changeCount == receipt.changeCount)
      // A command can be suspended outside ClipHistory when the display
      // sleeps. Its old receipt must expire even if the owner never changed.
      watcher.cancelPendingRead()
      precondition(watcher.write(watcher.items, pending: receipt) == .changed)
      precondition(staging.changeCount == receipt.changeCount)
      let resumed = watcher.pendingWrite()
      precondition(resumed.isObserved && watcher.canReplaceObservedCopy(resumed))
      print("PASS · unobserved and paused writes skip promised data, cancellation prevents pending writes")
    }
    board.setString("before launch", forType: .string)
    let history = ClipHistory(board: board)
    let finderTypes = [NSPasteboard.PasteboardType("com.apple.finder.noderef")]
    let fileEntry = NSPasteboardItem()
    fileEntry.setString("file:///tmp/sample.png", forType: .fileURL)
    precondition(ClipHistory.sourceIdentifier(for: fileEntry, boardTypes: []) == nil)
    precondition(ClipHistory.sourceIdentifier(for: fileEntry, boardTypes: finderTypes) == "com.apple.finder")
    fileEntry.setString("example.other", forType: .init("org.nspasteboard.source"))
    precondition(ClipHistory.sourceIdentifier(for: fileEntry, boardTypes: finderTypes) == "example.other")
    let nameEntry = NSPasteboardItem()
    nameEntry.setString("sample.png", forType: .string)
    precondition(ClipHistory.sourceIdentifier(for: nameEntry, boardTypes: finderTypes) == nil)
    history.poll()
    precondition(history.items.isEmpty)
    func put(_ objects: [NSPasteboardWriting]) {
      board.clearContents()
      precondition(board.writeObjects(objects))
      history.poll()
    }
    func text(_ value: String) {
      put([value as NSString])
    }
    do {
      for text in ["2026-12-29", "1/2", "2+3*4"] {
        let info = ClipSuggestion.details(text, url: nil)
        precondition(info.kind == .text && info.title == text && info.suggestion == nil)
      }
      precondition(ClipSuggestion.classify("head\n\n\t let value = 7") == .code)
      precondition(ClipSuggestion.classify("head\r\n  SELECT a FROM b") == .code)
      precondition(ClipSuggestion.classify("head\nlet value\n= 7") == .code)
      // A quadratic scan of blank lines took several seconds at 4096 lines.
      // Use a generous bound so scheduler noise doesn't mask the regression.
      for count in [2048, 4096] {
        let sample = "head" + String(repeating: "\n", count: count) + "tail"
        let start = ProcessInfo.processInfo.systemUptime
        text(sample)
        precondition(history.items.first?.searchable == sample && history.items[0].suggestion == nil)
        let restored = ClipRecord(history.items[0]).item()
        precondition(restored.suggestion == nil && restored.searchable == sample)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        precondition(elapsed < 1.5, "Slow clipboard poll and restore for \(count) blank lines")
        print("PASS · clipboard poll and restore for \(count) line breaks in \(Int(elapsed * 1000)) ms")
      }
      history.clear()
    }
    history.excludedApps = ["example.private"]
    let secret = NSPasteboardItem()
    secret.setString("skip", forType: .string)
    secret.setString("Example.Private", forType: .init("org.nspasteboard.source"))
    put([secret])
    precondition(history.items.isEmpty)
    history.excludedApps = []
    text("keep")
    history.togglePin(history.items[0].id)
    text("expire")
    let copiedAt = history.items[1].date
    board.clearContents()
    precondition(board.setString("not recorded while paused", forType: .string))
    let pausedGeneration = board.changeCount
    history.prepareForDisplay(recording: false, lifetime: 0, now: .distantFuture)
    precondition(history.items.count == 2)
    history.prepareForDisplay(recording: false, lifetime: 600, now: copiedAt.addingTimeInterval(599))
    precondition(history.items.count == 2 && history.items[1].title == "expire")
    history.prepareForDisplay(recording: false, lifetime: 600, now: copiedAt.addingTimeInterval(600))
    precondition(history.items.count == 1 && history.items[0].pinned)
    precondition(board.changeCount == pausedGeneration)
    board.clearContents()
    precondition(board.setString("new copy", forType: .string))
    history.prepareForDisplay(recording: true, lifetime: 600)
    precondition(history.items.count == 2 && history.items[1].title == "new copy")
    history.clear()
    print("PASS · excluded source, expiration on display while paused, pinned and new copies")
    text("undo expiry")
    let expiredCard = history.items[0]
    history.remove(expiredCard.id)
    try await Task.sleep(for: .milliseconds(1050))
    precondition(history.restore([(0, expiredCard)], lifetime: 1).isEmpty)
    precondition(history.restore([(0, expiredCard)], lifetime: 1, inheritedPins: [expiredCard.id]).isEmpty)
    text("undo expiry")
    let replacement = history.items[0]
    precondition(history.restore([(0, expiredCard)], lifetime: 0).isEmpty)
    precondition(history.items.map(\.id) == [replacement.id])
    history.clear()
    print("PASS · undo rejects expired cards and preserves newer copies")
    do {
      history.capacity = 2
      defer { history.clear(); history.capacity = 50 }
      for pin in [true, false] {
        text("old")
        let old = history.items[0]
        history.clear()
        text("pending")
        let pending = history.items[0]
        history.remove(pending.id)
        text("new")
        _ = history.restoreBackup([old], removed: [pending], lifetime: 0)
        if pin { history.togglePin(old.id) } else { text("old") }
        let before = history.items.map(ClipPosition.init)
        let restored = history.restore([(0, pending)], lifetime: 0, inheritedPins: [pending.id],
                                       backup: .init([old]))
        precondition(restored.isEmpty && history.items.map(ClipPosition.init) == before)
        history.clear()
      }
      // Even if one old card could be evicted, a newer card must keep all
      // its bytes. Failed undo must leave both cards and their previews alone.
      text("older")
      let old = history.items[0]
      history.clear()
      text("newer")
      _ = history.restoreBackup([old], removed: [], lifetime: 0)
      let large = ClipItem(kind: .text, title: "large", detail: "", searchable: "large",
        payload: .text("large", url: nil, formats: [:]), byteCount: 96 * 1_048_576)
      let before = history.items.map(ClipPosition.init)
      precondition(history.restore([(0, large)], lifetime: 0, backup: .init([old])).isEmpty)
      precondition(history.items.map(ClipPosition.init) == before)
      print("PASS · startup undo never evicts a newer copy or pin, or partially evicts on failure")
    }
    do {
      let hidden = "sk-" + String(repeating: "A", count: 10)
      let suffix = String(repeating: "Z", count: 12)
      let html = NSPasteboard.PasteboardType.html.rawValue
      let rtf = NSPasteboard.PasteboardType.rtf.rawValue
      let encoded = #"<a href="https://example.invalid/?id=%7&Tab;3k-\#(suffix)&NewLine;\#(suffix)">OK</a>"#
      precondition(ClipPayload.containsAPIKey("OK", url: nil, formats: [html: Data(encoded.utf8)]))
      let bold = "{\\rtf1\\ansi " + hidden + "{\\b " + suffix + "}}"
      precondition(ClipPayload.containsAPIKey("OK", url: nil, formats: [rtf: Data(bold.utf8)]))
      let safe = "{\\rtf1\\ansi " + hidden + "\\par {\\b " + suffix + "}}"
      precondition(!ClipPayload.containsAPIKey("OK", url: nil, formats: [rtf: Data(safe.utf8)]))
      func check(_ format: String, _ raw: String, _ expected: Bool) {
        let detected = ClipPayload.containsAPIKey("OK", url: nil, formats: [format: Data(raw.utf8)])
        precondition(detected == expected)
      }
      for gap in ["\u{200b}", "\u{feff}", "\u{034f}", "\u{e0100}", String(repeating: "\u{200c}", count: 20_000)] {
        let split = "s\(gap)k\(gap)-\(suffix)\(gap)\(suffix)"
        precondition(ClipPayload.containsAPIKey("note\(gap)" + split, url: nil))
        precondition(ClipPayload.containsAPIKey("Preview", url: "https://example.invalid/" + split))
        precondition(!ClipPayload.containsAPIKey("ma" + split, url: nil))
        check(html, "<p>\(split)</p>", true)
        check(rtf, split, true)
      }
      check(html, "<b>s&#x200B;k-\(suffix)&#8203;\(suffix)</b>", true)
      check(html, "s&ZeroWidthSpace;k-\(suffix)\(suffix)", true)
      for name in ["lrm", "rlm", "NoBreak", "NegativeMediumSpace", "NegativeThickSpace",
                   "NegativeThinSpace", "NegativeVeryThinSpace", "af", "ApplyFunction", "it",
                   "InvisibleTimes", "ic", "InvisibleComma"] {
        check(html, "<a href='https://example.invalid/?id=\(hidden)&\(name);\(suffix)'>OK</a>", true)
      }
      check(html, "<p>s\0k-\(suffix)\0\(suffix)</p>", true)
      check(html, "s\0k-\(suffix)\0\(suffix)", true)
      for start in ["s\0k-", "%73k-", "&#115;k-"] {
        let mixed = "<p>".data(using: .utf16)! + Data("\(start)\(suffix)\0\(suffix) ".utf8)
          + "</p>".data(using: .utf16LittleEndian)!
        precondition(ClipPayload.containsAPIKey("OK", url: nil, formats: [html: mixed]))
      }
      check(html, "<p>\(hidden)&shy\(suffix)</p>", true)
      for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian] {
        func wide(_ markup: String, _ expected: Bool) {
          let found = ClipPayload.containsAPIKey("OK", url: nil, formats: [html: markup.data(using: encoding)!])
          precondition(found == expected)
        }
        for gap in ["中", "也", "汉", "文"] {
          wide("<p>\(hidden)\(gap)\(suffix)</p>", false)
          wide("<p>中文  \(hidden)\(gap)\(suffix)</p>\r\n", false)
          wide("<p>\(hidden)\(gap)\(suffix) \(hidden)\(suffix)</p>", true)
          wide("<p>\(hidden)\(gap)\(suffix) %73k-\(suffix)\(suffix)</p>", true)
        }
        for gap in ["\u{200b}", "\u{e0100}", "\u{feff}", "\0", "&zwj;"] {
          wide("<p>\(hidden)\(gap)\(suffix)</p>", true)
        }
        for (before, narrow, after) in [("s", "k-", ""), ("", "sk", "-"), ("sk", "-N", ""), ("sk-", "AN", "")] {
          let mixed = ("<p>" + before).data(using: encoding)! + Data(narrow.utf8)
            + (after + suffix + suffix + "</p>").data(using: encoding == .utf16 ? .utf16LittleEndian : encoding)!
          precondition(ClipPayload.containsAPIKey("OK", url: nil, formats: [html: mixed]))
        }
        // A valid-looking wrapper and a harmless visible separator must
        // never suppress a separate narrow or NUL-padded credential.
        for start in ["sk-", "s\0k-", "%73k-", "&#115;k-"] {
          var mixed = "<p>\(hidden)中\(suffix) ".data(using: encoding)!
          mixed.append(Data("\(start)\(suffix)\0\(suffix)".utf8))
          if !mixed.count.isMultiple(of: 2) { mixed.append(32) }
          mixed.append("</p>".data(using: encoding == .utf16 ? .utf16LittleEndian : encoding)!)
          precondition(ClipPayload.containsAPIKey("OK", url: nil, formats: [html: mixed]))
        }
      }
      precondition(ClipPayload.containsAPIKey("s\0k-\(suffix)\0\(suffix)", url: nil))
      for format in [html, rtf] {
        check(format, "x\0\(hidden)\(suffix)", true)
        check(format, "x\0%73k-\(suffix)\(suffix)", true)
      }
      // The first NUL ends a word. Subsequent NULs can split the
      // credential, even inside an escape, tag or Unicode representation.
      let snippets = ["x\0sk-", "x\0s\0k-", "x\0s\0k\0-\0", "x\0%7\03k-",
                      "x\0%7\0%33k-", "x\0%\0%37\0%33k-"]
      for prefix in snippets {
        let padded = prefix + suffix + "\0" + suffix
        precondition(ClipPayload.containsAPIKey(padded, url: nil))
        precondition(ClipPayload.containsAPIKey("OK", url: "https://example.invalid/" + padded))
        check(rtf, #"{\rtf1 \#(padded)}"#, true)
        check(html, "<p>\(padded)</p>", true)
      }
      for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
        func wide(_ body: String) -> Data { body.data(using: encoding)! }
        func risk(_ data: Data) -> Bool {
          ClipPayload.containsAPIKey("OK", url: nil, formats: [html: data])
        }
        for prefix in snippets + ["x\0s<b>k</b>-", "x\0&#115;k-", "x\0%7\0&#51;k-"] {
          let padded = prefix + suffix + "\0" + suffix
          precondition(risk(wide("<p>\(padded)</p>")))
          precondition(risk(wide("<p>") + Data(padded.utf8) + wide("</p>")))
        }
        for prefix in ["sk-", "%73k-", "%2573k-", "&#115;k-", "s<b></b>k-"] {
          let body = "x\0" + prefix.map { String($0) + "\0" }.joined() + suffix + suffix
          precondition(risk(wide("<p>") + Data(body.utf8) + wide("</p>")))
        }
        for count in [0, 1, 2, 3, 8, 12] {
          let body = "x\0s\0k\0-\0" + String(repeating: "A\0", count: count)
            + String(repeating: "B", count: 10) + "\0" + suffix
          precondition(risk(wide("<p>") + Data(body.utf8) + wide("</p>")))
        }
        let hiddenWide = wide("<p>\(hidden)\u{200b}\(suffix)</p>")
        let unpaired = Data(encoding == .utf16LittleEndian ? [0, 0xd8] : [0xd8, 0])
        for raw in [hiddenWide + Data([0]), Data([32]) + hiddenWide,
                    Data([32]) + hiddenWide + Data([0]), hiddenWide + unpaired, unpaired + hiddenWide] {
          precondition(risk(raw))
        }
        // Narrow fragments either side of a wide payload can make the
        // outer tags and byte count look aligned while the body isn't.
        for gap in ["\u{200b}", "\u{feff}", "\u{00ad}", "\u{e0100}"] {
          let body = wide(hidden + gap + suffix)
          let space = Data([32])
          precondition(risk(wide("<p>") + space + body + space + wide("</p>")))
        }
        // Neither UTF-16 padding nor a speculative one-byte shift may
        // turn an ordinary word/ideograph into an ASCII credential.
        let long = suffix + suffix
        for word in ["ma" + hidden + suffix, "sk-" + String(repeating: "A", count: 19) + "中" + suffix,
                     "mask-中" + long, "task-华" + long, "乳k-" + long] {
          precondition(!risk(wide("<p>\(word)</p>")))
        }
        // Only BE has a distinct raw prefix after the non-word byte 0x87.
        precondition(risk(wide("<p>文猀k-\(long)</p>")) == (encoding == .utf16BigEndian))
      }
      print("PASS · NUL boundaries, mixed encodings, odd byte counts and malformed UTF-16 runs")
      print("PASS · visible UTF-16 separators and mixed-width NUL, entity and percent credentials")
      check(rtf, #"{\rtf1 \#(hidden)\'e2\'80\'ad\#(suffix)}"#, true)
      for split in [#"\'ad"#, #"\u-9408?\u-8960?"#] {
        let raw = "{\\rtf1\\ansi \(hidden)\(split)\(suffix)}"
        let rendered = NSAttributedString(rtf: Data(raw.utf8), documentAttributes: nil)!.string
        precondition(ClipPayload.containsAPIKey(rendered, url: nil))
        check(rtf, raw, true)
      }
      // Visible emoji and unpaired controls must keep the two runs separate.
      for split in [#"\u-10179?\u-8704?"#, #"\u-9408?"#, #"\u-9408?x\u-8960?"#] {
        check(rtf, "{\\rtf1\\ansi \(hidden)\(split)\(suffix)}", false)
      }
      check(html, "s&#x4E2D;k-\(suffix)\(suffix)", false)
      check(rtf, #"{\rtf1 s\u8203?k-\#(suffix)\u-257?\#(suffix)}"#, true)
      precondition(ClipPayload.containsAPIKey("s%E2%80%8Bk-\(suffix)\(suffix)", url: nil))
      print("PASS · invisible characters inside credentials are screened without joining visible words")
      for inline in ["</span><span>", "<!-- comment -->", "<b></b>", "<i title='>'></i>"] {
        check(html, "<span>\(hidden)\(inline)\(suffix)</span>", true)
      }
      for omitted in ["<style>b { color: red }</style>", "<template>other content</template>",
                      "<script type='application/json'>{}</script>",
                      "<input hidden><span HIDDEN><span>not visible</span></span>"] {
        check(html, "<div>\(hidden)\(omitted)\(suffix)</div>", true)
      }
      // Locally rendered AppKit samples join the two fragments only when
      // display:none wins. Keep production screening independent of WebKit.
      func styled(_ css: String) -> String {
        "<div>\(hidden)<span style=\"\(css)\"> . </span>\(suffix)</div>"
      }
      for css in ["display:none", "color:red;display: none!important", "DISPLAY : NONE ! IMPORTANT;",
                  "display:/**/none", "display:none!important;display:inline",
                  "display:inline!important;display:none!important",
                  "display&#58;none", "display:n&#111;ne", "display&colon;none",
                  "display&colon;&sol;&ast;&ast;&sol;none",
                  "display:none;display:inline&#11;", #"display:none;display:i\6e&#11;line"#,
                  "display:none&#33;important;display:inline", #"display:\6e one"#,
                  #"display:n\one"#, #"d\69splay:none"#, "display:n&bsol;6f ne"] {
        check(html, styled(css), true)
      }
      for css in ["display:inline", "display:none;display:block", "display:inline!important;display:none",
                  "display:noneX", "--display:none", "content:';display:none;'", "/*;display:none;*/",
                  "display:none;display:inline&#9;", "display:none;display:inline&#12;",
                  "display:none&#59;display:inline", "display&colon;none&semi;display:inline",
                  "display&amp;#58;none", #"display:none;display:i\6eline"#] {
        check(html, styled(css), false)
      }
      check(html, "<span style='display:none'>\(hidden)<b>\(suffix)</b></span>", true)
      check(html, "<div>\(hidden)<b style=display:none><i> . </i></b>\(suffix)</div>", true)
      check(html, "\(hidden)<span style=display:none;display:inline\u{0b}> . </span>\(suffix)", true)
      for (before, after, expected) in [("color:orange", "display:none", true),
                                          ("display:none", "color:orange", false),
                                          ("display&#58;none", "display&#58;none", true)] {
        let sample = "<span style='\(before)'>other</span> \(hidden)<b style='\(after)'> . </b>\(suffix)"
        check(html, sample, expected)
      }
      // Inserting NUL anywhere in a later CSS declaration invalidates
      // that override. Preserve the original, hidden display rule.
      let display = "display:inline"
      func checkOverride(_ rule: String, hidden: Bool) {
        let body = "x\0s\0k-" + suffix + "<i style='display:none;" + rule + "'> . </i>" + suffix
        func checkStyle(_ data: Data) {
          precondition(ClipPayload.containsAPIKey("OK", url: nil, formats: [html: data]) == hidden)
        }
        checkStyle(Data(("<p>" + body + "</p>").utf8))
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
          func wide(_ text: String) -> Data { text.data(using: encoding)! }
          checkStyle(wide("<p>" + body + "</p>"))
          checkStyle(wide("<p>") + Data(body.utf8) + wide("</p>"))
        }
      }
      checkOverride(display, hidden: false)
      for index in Array(display.indices) + [display.endIndex] {
        var broken = display
        broken.insert("\0", at: index)
        checkOverride(broken, hidden: true)
      }
      print("PASS · inline display priority, visible overrides and hidden rich credentials")
      // Keep inspecting hidden fields, and do not drop prefixes split by formatting.
      check(html, "<div hidden>\(hidden)<b>\(suffix)</b></div>", true)
      check(html, "<b>s</b>k<i>-</i>\(suffix)\(suffix)", true)
      check(html, "<a href='https://example.invalid/?id=s\tk\n-\(suffix)\(suffix)'>OK</a>", true)
      check(rtf, "{\\rtf1\\ansi s{\\b k}-\(suffix)\(suffix)}", true)
      for separator in ["\n", "&Tab;", "<br>", "</p><p>", "</td><td>", "<details></details>"] {
        check(html, "<p>\(hidden)\(separator)\(suffix)</p>", false)
      }
      check(html, "<a title='\(hidden)&Tab;\(suffix)'>OK</a>", false)
      check(html, "<a HREF = 'https://example.invalid/?id=\(hidden)&Tab;\(suffix)'>OK</a>", true)
      for separator in [#"\~"#, #"\emspace "#, #"\enspace "#, #"\tab "#, #"\cell "#] {
        check(rtf, "{\\rtf1\\ansi \(hidden)\(separator){\\b \(suffix)}}", false)
      }
      // AppKit ignores the optional quarter-em space in ordinary RTF.
      // A key split by this control is contiguous when pasted as text.
      let quarter = "{\\rtf1\\ansi \(hidden)\\qmspace \(suffix)}"
      precondition(NSAttributedString(rtf: Data(quarter.utf8), documentAttributes: nil)?.string == hidden + suffix)
      check(rtf, quarter, true)
      for symbol in [#"\emdash "#, #"\endash "#, #"\bullet "#, #"\ldblquote "#, #"\rdblquote "#,
                     #"\lquote "#, #"\rquote "#, #"\page "#, #"\_"#] {
        let raw = "{\\rtf1\\ansi \(hidden)\(symbol)\(suffix)}"
        let rendered = NSAttributedString(rtf: Data(raw.utf8), documentAttributes: nil)?.string
        precondition(rendered?.count == hidden.count + 1 + suffix.count)
        check(rtf, raw, false)
      }
      print("PASS · non-rendered HTML content, fragmented prefixes and RTF symbol boundaries")
      for field in [#"{\*\comment two words}"#, #"{\*\unknown (placeholder)}"#,
                    #"{\*\unknown {\b nested} \u30?}"#] {
        let raw = "{\\rtf1\\ansi \(hidden)\(field)\(suffix)}"
        precondition(NSAttributedString(rtf: Data(raw.utf8), documentAttributes: nil)?.string == hidden + suffix)
        check(rtf, raw, true)
      }
      check(rtf, #"{\rtf1{\field{\*\fldinst HYPERLINK "https://example.invalid/?id=sk\'2dXXXXXXXXXXXXXXXXXXXX"}{\fldrslt OK}}}"#, true)
      for escaped in [#"\u90\'5a"#, #"\uc2\u90??"#, #"\'5a"#, #"\uc0\u90 "#] {
        check(rtf, "{\\rtf1\\ansi \(hidden){\\b\(escaped)\(suffix.dropFirst())}}", true)
      }
      check(rtf, #"{\rtf1\ansi {\uc2\u115??\u107??}\u45?XXXXXXXXXXXXXXXXXXXX}"#, true)
      print("PASS · inline HTML, URL attributes, RTF Unicode fallback counts and visible whitespace")
      print("PASS · HTML URL whitespace and RTF style splits are screened without joining paragraphs")
    }
    do {
      let start = "sk-" + String(repeating: "A", count: 10)
      let end = String(repeating: "Z", count: 22)
      func pasteWide(_ text: String, _ markup: String, _ encoding: String.Encoding,
                     extra: NSPasteboard.PasteboardType? = nil) {
        let item = NSPasteboardItem()
        precondition(item.setString(text, forType: .string))
        precondition(item.setData(markup.data(using: encoding)!, forType: .html))
        if let extra { precondition(item.setString("https://example.invalid", forType: extra)) }
        put([item])
      }
      func onlyPlain(_ text: String) {
        precondition(history.items.count == 1)
        let card = history.items[0]
        precondition(card.payload == .text(text, url: nil, formats: [:]))
        precondition(card.byteCount == text.utf8.count && history.stage(card, on: staging))
        precondition(staging.string(forType: .string) == text && staging.data(forType: .html) == nil)
        precondition(history.write(card) && board.string(forType: .string) == text)
        precondition(board.data(forType: .html) == nil)
        history.clear()
      }
      for encoding in [String.Encoding.utf16, .utf16BigEndian, .utf16LittleEndian] {
        for text in [start + "中华" + end, start + "中午" + end, start + "中中" + end,
                     start + "也也" + end, "sk-中" + end, "sk-A中" + end, start + "中" + end] {
          for tag in ["p", "span", "div"] {
            pasteWide(text, "<\(tag)>\(text)</\(tag)>", encoding)
            onlyPlain(text)
          }
        }
        for text in ["task-数据流-数据流-数据流", "task-中华" + end,
                     "task-" + String(repeating: "中华", count: 5),
                     "mask-" + String(repeating: "中A", count: 8)] {
          let markup = "<p>\(text)</p>"
          pasteWide(text, markup, encoding)
          onlyPlain(text)
          pasteWide("Preview", markup, encoding)
          precondition(history.items.isEmpty)
        }
        let text = start + "中华" + end
        let wrapped = "<p>\(text)</p>"
        for ending in ["", "\r", "\n", "\r\n"] {
          let paragraph = "中文说明：\(text)，请确认。"
          pasteWide(paragraph, "<p>\(paragraph)</p>" + ending, encoding)
          onlyPlain(paragraph)
        }
        // Previously accepted isolated ideographs must keep other safe formats
        // and never replay the ambiguous HTML itself.
        let single = "中文  " + start + "中" + end
        for paragraph in ["严格 " + single, "並 " + single, "50% 引用 " + single,
                          single + " mask-test", single + " %20 &amp;"] {
          pasteWide(paragraph, "<p>\(paragraph)</p>", encoding)
          onlyPlain(paragraph)
        }
        for encoded in ["%73k-", "%2573k-", "&#115;k-", "s&#8203;k-",
                        "s<b>&#107;</b>-", "s<b></b>%6B-", "s<b></b>k-"] {
          let paragraph = single + " A" + encoded + end
          pasteWide(paragraph, "<p>\(paragraph)</p>", encoding)
          precondition(history.items.isEmpty)
        }
        let rtf = Data(#"{\rtf1 safe}"#.utf8)
        let item = NSPasteboardItem()
        precondition(item.setString(single, forType: .string))
        precondition(item.setData("<p>\(single)</p>\r\n".data(using: encoding)!, forType: .html))
        precondition(item.setData(rtf, forType: .rtf))
        put([item])
        precondition(history.items.count == 1 && history.items[0].byteCount == single.utf8.count + rtf.count)
        precondition(history.stage(history.items[0], on: staging))
        precondition(staging.data(forType: .html) == nil && staging.data(forType: .rtf) == rtf)
        history.clear()
        let ordinary = "中文段落"
        let markup = "<p>\(ordinary)</p>"
        pasteWide(ordinary, markup, encoding)
        precondition(history.items.count == 1 && history.stage(history.items[0], on: staging))
        precondition(staging.data(forType: .html) == markup.data(using: encoding))
        history.clear()
        for other in [text + "!", "Preview"] {
          pasteWide(other, wrapped, encoding)
          precondition(history.items.isEmpty)
        }
        for markup in [wrapped + "<!--extra-->", wrapped + "<p>\(start)\(end)</p>",
                       "<p hidden>\(text)</p>", "<p>\(text)<a href='https://example.invalid'>x</a></p>"] {
          pasteWide(text, markup, encoding)
          precondition(history.items.isEmpty)
        }
        for type in [NSPasteboard.PasteboardType.URL, .rtf, .init("example.unchecked"),
                     .init("org.nspasteboard.TransientType")] {
          pasteWide(text, wrapped, encoding, extra: type)
          precondition(history.items.isEmpty)
        }
        for value in [text + " " + start + end, start + "\u{200b}" + end + "中华",
                      text + "\u{feff}", text + "&#115;", text + "%73k-" + end, text + "<b></b>"] {
          pasteWide(value, "<p>\(value)</p>", encoding)
          precondition(history.items.isEmpty)
        }
      }
      // A second prefix can fit into one ideograph, span its neighbours,
      // or be supplied by an escape. Check both the start and the interior
      // of the first candidate, including the legacy single-character case.
      for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
        func pair(_ ascii: String) -> String { String(data: Data(ascii.utf8), encoding: encoding)! }
        for middle in [pair("sk") + "-", pair("-s") + "k-", "s" + pair("k-"),
                       pair("Qs") + pair("k-"), pair("Q%") + "73k-", pair("Q%") + "2573k-"] {
          for pad in ["", "A", "AA", "-"] {
            let candidate = "sk-" + pad + middle + end
            for value in [candidate, start + "中华" + end + " " + candidate] {
              let markup = "<p>\(value)</p>"
              let bytes = markup.data(using: encoding)!
              let folded = bytes.filter { $0 != 0 }
              precondition(ClipPayload.containsAPIKey("Preview", url: nil,
                formats: [NSPasteboard.PasteboardType.html.rawValue: folded]))
              pasteWide(value, markup, encoding)
              precondition(history.items.isEmpty, "Mixed prefix survived a UTF-16 exception")
            }
          }
        }
      }
      // These narrow bytes all decode as CJK units in UTF-16LE. Even a
      // byte-identical plain string cannot justify a separate raw key.
      let narrow = Data(("sk-" + String(repeating: "Z", count: 21)).utf8)
      let mixed = start + "中华" + end + " " + String(data: narrow, encoding: .utf16LittleEndian)!
      pasteWide(mixed, "<p>\(mixed)</p>", .utf16LittleEndian)
      precondition(history.items.isEmpty)
      let large = String(repeating: "x ", count: 40_000) + start + "中华" + end
      pasteWide(large, "<p>\(large)</p>", .utf16)
      precondition(history.isScreening)
      for _ in 0..<1000 where history.isScreening { try await Task.sleep(for: .milliseconds(5)) }
      onlyPlain(large)
      print("PASS · only independent, byte-matching plain text survives ambiguous UTF-16 HTML")
    }
    do {
      let body = String(repeating: "x", count: 3 * 1_048_576)
      let html = Data(("<html>&amp;" + body + "</html>").utf8)
      let rtf = Data((#"{\rtf1\ansi "# + body + "}").utf8)
      func putRich(source: String? = nil) {
        let item = NSPasteboardItem()
        item.setString("Large", forType: .string)
        if let source { item.setString(source, forType: .init("org.nspasteboard.source")) }
        item.setData(html, forType: .html)
        item.setData(rtf, forType: .rtf)
        put([item])
      }
      func settled() async throws {
        for _ in 0..<500 where history.isScreening { try await Task.sleep(for: .milliseconds(10)) }
        precondition(!history.isScreening)
      }
      putRich()
      precondition(history.items.isEmpty && history.isScreening)
      try await settled()
      precondition(history.items.first?.byteCount == html.count + rtf.count + 5)
      let original = history.items[0]
      precondition(history.stage(original, on: staging))
      precondition(staging.data(forType: .html) == html && staging.data(forType: .rtf) == rtf)
      history.togglePin(original.id)
      putRich()
      try await settled()
      precondition(history.items.count == 1 && history.items[0].id == original.id && history.items[0].pinned)
      history.togglePin(original.id)
      let hidden = NSPasteboardItem()
      hidden.setString("Hidden", forType: .string)
      let tail = "&percnt;73k-" + String(repeating: "A", count: 22)
      hidden.setData(Data(("<p>" + body + " " + tail + "</p>").utf8), forType: .html)
      put([hidden])
      precondition(history.isScreening && history.items.count == 1)
      try await settled()
      precondition(history.items.map(\.title) == ["Large"])
      text("Next")
      precondition(history.items.map(\.title) == ["Next", "Large"])
      history.clear()
      print("PASS · large rich copies preserve both formats and reject an encoded key at the end")

      // A producer can replace data on a live pasteboard without changing
      // ownership. Even replacements of the same size must be screened.
      let longText = String(body.prefix(300_000))
      func pendingText() -> Int {
        let generation = board.clearContents()
        precondition(board.setString(longText, forType: .string))
        history.poll()
        precondition(history.isScreening)
        return generation
      }
      let changed = pendingText()
      precondition(board.setString("Current", forType: .string))
      precondition(board.changeCount == changed)
      try await settled()
      precondition(history.items.map(\.title) == ["Current"])
      history.clear()
      let secret = "sk-" + String(repeating: "X", count: 24)
      for type in [NSPasteboard.PasteboardType.html, .rtf, .URL, .string] {
        let generation = pendingText()
        let mutable = String(longText.dropLast(secret.utf8.count + 1)) + " " + secret
        precondition(board.setString(mutable, forType: type))
        precondition(board.changeCount == generation)
        try await settled()
        precondition(history.items.isEmpty)
      }
      for type in [NSPasteboard.PasteboardType.html, .rtf] {
        let generation = board.clearContents()
        precondition(board.setString("Preview", forType: .string))
        precondition(board.setData(Data(longText.utf8), forType: type))
        history.poll()
        precondition(history.isScreening)
        let mutable = String(longText.dropLast(secret.utf8.count + 1)) + " " + secret
        precondition(board.setData(Data(mutable.utf8), forType: type))
        precondition(board.changeCount == generation)
        try await settled()
        precondition(history.items.isEmpty)
      }
      print("PASS · same-generation text, URL and rich representations are rescreened before publication")

      // A producer can append a privacy marker in the same transaction.
      let markedGeneration = board.clearContents()
      precondition(board.setString(String(body.prefix(180_000)), forType: .string))
      history.poll()
      precondition(history.isScreening)
      precondition(board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")))
      precondition(board.changeCount == markedGeneration)
      try await settled()
      precondition(history.items.isEmpty)
      // The retry for an empty transaction must not lose the screening task.
      let lateGeneration = board.clearContents()
      history.poll()
      precondition(board.setString("late", forType: .string))
      precondition(board.setData(html, forType: .html))
      precondition(board.changeCount == lateGeneration)
      for _ in 0..<500 where history.items.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
      precondition(history.items.first?.byteCount == html.count + 4)
      history.clear()
      print("PASS · same-generation delayed rich copy and late privacy marker")

      // Do not rely on the next polling tick to suppress a superseded copy.
      putRich()
      board.clearContents()
      precondition(board.setString("unpolled", forType: .string))
      try await settled()
      precondition(history.items.isEmpty)
      putRich()
      history.clear()
      putRich()
      history.prepareForDisplay(recording: false, lifetime: 0)
      putRich()
      history.ignoreCurrent()
      putRich(source: "example.work")
      precondition(history.isScreening)
      history.excludedApps = ["example.work"]
      precondition(!history.isScreening)
      putRich(source: "example.work")
      precondition(!history.isScreening)
      history.excludedApps = []
      putRich()
      text("newer")
      precondition(!history.isScreening && history.items.map(\.title) == ["newer"])
      // Finish a later async copy as a barrier, then verify old work did not publish.
      text(String(repeating: "文", count: 70_000))
      precondition(history.isScreening)
      try await settled()
      precondition(history.items.count == 2 && history.items.last?.title == "newer")
      precondition(history.items[0].detail == "70000 个字符")
      history.clear()
      print("PASS · background screening discards superseded, cleared, paused and excluded copies")
    }
    let sample = "  你好\nnew line\t🙂  "
    let formatted = NSPasteboardItem()
    let html = Data("<b>hello</b>".utf8)
    let rtf = Data("{\\rtf1 hello}".utf8)
    formatted.setString(sample, forType: .string)
    formatted.setData(html, forType: .html)
    formatted.setData(rtf, forType: .rtf)
    put([formatted])
    let first = history.items[0]
    precondition(first.kind == .text && first.searchable == sample)
    text("https://example.org/notes?q=1")
    let second = history.items[0]
    precondition(second.kind == .link && second.detail == "example.org")
    precondition(history.write(first))
    precondition(board.string(forType: .string) == sample)
    precondition(board.data(forType: .html) == html && board.data(forType: .rtf) == rtf)
    history.poll()
    precondition(history.items.map(\.id) == [first.id, second.id])
    precondition(history.items[0].date == first.date)
    precondition(history.write(first, plain: true))
    precondition(board.string(forType: .string) == sample)
    precondition(board.data(forType: .html) == nil && board.data(forType: .rtf) == nil)
    text(sample)
    precondition(history.items.map(\.id) == [first.id, second.id])
    // Link and filesystem classification must agree with the suggestion and
    // backup reconstruction; never rewrite the copied bytes or launch a URL.
    do {
      let audit = NSPasteboard.withUniqueName()
      defer { audit.releaseGlobally() }
      let watcher = ClipHistory(board: audit)
      let path = "/Users/Example/Documents/报告 final.pdf"
      let uri = URL(fileURLWithPath: path).absoluteString
      let cases: [(String, NSPasteboard.PasteboardType, ClipKind, String?)] = [
        ("https://example.org/a?x=1#b", .string, .link, "网址"),
        ("https://example.org/中文\n", .string, .link, "网址"),
        ("www.example.org/a", .string, .link, "网址"),
        ("example.com", .string, .link, "网址"),
        ("http://localhost:8080/api", .string, .link, "网址"),
        ("ftp://example.org/a", .string, .link, "网址"),
        ("mailto:user@example.org", .string, .link, "邮箱"),
        ("https://", .string, .text, nil),
        ("https://example.org/a 这是说明", .string, .text, nil),
        ("https://example.org/a\nhttps://example.org/b", .string, .text, nil),
        ("https://example.org/%zz", .string, .text, nil),
        ("https://user:secret@example.org/", .string, .text, nil),
        ("https://example.org:65536", .string, .text, nil),
        ("https://example..org", .string, .text, nil),
        ("https://-example.org", .string, .text, nil),
        ("https://.", .string, .text, nil),
        ("http://999.999.999.999", .string, .text, nil),
        ("http://[::1]:8080/a", .string, .link, "网址"),
        ("https://例子.中国/路径", .string, .link, "网址"),
        ("report.pdf", .string, .text, nil),
        ("Islet.app", .string, .text, nil),
        ("/api/v1/users", .string, .text, nil),
        ("/abc/gi", .string, .text, nil),
        ("/usr/bin/grep foo", .string, .text, nil),
        ("/nonexistent/never/a.txt", .string, .text, nil),
        (path, .string, .text, "文件路径"),
        ("\"" + path + "\"", .string, .text, "文件路径"),
        ("~/Documents", .string, .text, "文件路径"),
        (uri, .string, .text, "文件路径"),
        (uri, .URL, .text, "文件路径"),
        ("file://remote.example.org/Users/a", .string, .text, nil),
        ("file:///tmp/bad%2Fpath", .string, .text, nil),
        ("\u{200B}https://example.org", .string, .link, nil),
        ("htt\tps://example.org", .string, .link, nil),
      ]
      for (value, type, kind, category) in cases {
        let item = NSPasteboardItem()
        precondition(item.setString(value, forType: type))
        audit.clearContents()
        precondition(audit.writeObjects([item]))
        watcher.poll()
        let card = watcher.items[0]
        precondition(card.kind == kind && card.suggestion?.category == category, "classification: \(value)")
        let restored = ClipRecord(card).item(at: ClipPosition(card))
        precondition(restored.kind == kind && restored.suggestion == card.suggestion && restored.payload == card.payload)
        guard case .text(let original, let explicit, _) = restored.payload else { preconditionFailure() }
        precondition((explicit ?? original).utf8.elementsEqual(value.utf8))
      }
      precondition(ClipSuggestion.classify("\"" + path + "\"") == .path(path))
      precondition(ClipSuggestion.classify(uri) == .path(path))
      // A prior release may have stored an invalid URL as a link, or bare
      // domains as text. Recompute the category without changing the payload.
      let legacy = ClipItem(kind: .link, title: "https://", detail: "链接", searchable: "https://",
        payload: .text("https://", url: nil, formats: [:]), byteCount: 8)
      precondition(ClipRecord(legacy).item().kind == .text)
      let domain = ClipItem(kind: .text, title: "example.com", detail: "", searchable: "example.com",
        payload: .text("example.com", url: nil, formats: [:]), byteCount: 11)
      precondition(ClipRecord(domain).item().kind == .link)
      print("PASS · 34 link/path cases, history reconstruction and exact original bytes")
    }
    let website = "https://example.org"
    text(website)
    let websiteID = history.items[0].id
    let link = NSPasteboardItem()
    link.setString(website, forType: .URL)
    put([link])
    let savedLink = history.items[0]
    precondition(savedLink.kind == .link && savedLink.title == website && savedLink.id == websiteID)
    precondition(history.write(savedLink))
    precondition(
      board.string(forType: .URL) == website && board.string(forType: .string) == website)
    let originalChange = board.changeCount
    precondition(history.stage(first, on: staging))
    precondition(staging.string(forType: .string) == sample && staging.data(forType: .rtf) == rtf)
    precondition(history.stage(savedLink, on: staging))
    precondition(staging.string(forType: .URL) == website)
    precondition(board.changeCount == originalChange)
    precondition(history.write([first]) && board.data(forType: .rtf) == rtf)
    precondition(history.write([first], plain: true) && board.data(forType: .rtf) == nil)
    precondition(ClipItem.canMerge([savedLink, first, second]))
    precondition(history.write([savedLink, first, second]))
    precondition(
      board.string(forType: .string) == [website, sample, second.title].joined(separator: "\n"))
    precondition(board.data(forType: .rtf) == nil)
    history.poll()
    precondition(history.items.map(\.id) == [savedLink.id, first.id, second.id])
    precondition(history.write([savedLink]))
    history.clear()
    precondition(board.string(forType: .URL) == website)
    history.poll()
    precondition(history.items.isEmpty)

    for marker in [
      "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
      "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword",
      "org.nspasteboard.source",
    ] {
      let privateEntry = NSPasteboardItem()
      privateEntry.setString("excluded", forType: .string)
      privateEntry.setString("com.bitwarden.desktop", forType: .init(marker))
      put([privateEntry])
      precondition(history.items.isEmpty)
    }
    let visible = NSPasteboardItem()
    visible.setString("first", forType: .string)
    let hidden = NSPasteboardItem()
    hidden.setString("second", forType: .string)
    hidden.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
    put([visible, hidden])
    precondition(history.items.isEmpty)
    text(String(repeating: "a", count: 2_097_153))
    precondition(history.items.isEmpty)
    board.clearContents()
    board.setString("paused", forType: .string)
    history.ignoreCurrent()
    history.poll()
    precondition(history.items.isEmpty)

    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: scratch) }
    try await checkFileCopies(on: staging, in: scratch)
    let urls = [
      scratch.appendingPathComponent("A.png"), scratch.appendingPathComponent("资料 待办.txt"),
    ]
    put(urls as [NSURL])
    let files = history.items[0]
    precondition(files.kind == .files && files.searchable.contains("资料 待办"))
    precondition(files.thumbnail != nil && history.write(files))
    let result =
      board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
      as? [URL]
    precondition(result == urls)
    put(urls as [NSURL])
    precondition(history.items.map(\.id) == [files.id])
    let extra = scratch.appendingPathComponent("B.pdf")
    put([urls[1], extra] as [NSURL])
    let moreFiles = history.items[0]
    precondition(moreFiles.canPreview && ClipItem.canMerge([moreFiles, files]))
    precondition(history.write([moreFiles, files]))
    precondition(
      board.readObjects(forClasses: [NSURL.self]) as? [URL] == [urls[1], extra, urls[0]])
    precondition(history.stage(files, on: staging))
    precondition(staging.readObjects(forClasses: [NSURL.self]) as? [URL] == urls)

    let context = CGContext(
      data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let bitmap = NSBitmapImageRep(cgImage: context.makeImage()!)
    // Some pasteboard bridges strip TransientType while preserving the OCR mask.
    let masked = NSPasteboardItem()
    masked.setData(bitmap.representation(using: .png, properties: [:])!, forType: .png)
    masked.setData(Data([1]), forType: .init("local.kyle.DropIsland.ocrExclusions.v1"))
    let beforeMasked = history.items.map(\.id)
    put([masked])
    precondition(history.items.map(\.id) == beforeMasked)
    let marker = NSPasteboard.PasteboardType("local.kyle.DropIsland.ocrExclusions.v1")
    let bytes = bitmap.representation(using: .png, properties: [:])!
    for change: NSPasteboard.PasteboardType? in [marker, .fileURL, .URL, nil] {
      let check = ClipHistory(board: staging)
      let late = NSPasteboardItem()
      precondition(late.setString("https://example.invalid/image", forType: .URL))
      let provider = LazyImage(bytes, adding: change)
      precondition(late.setDataProvider(provider, forTypes: [.png]))
      staging.clearContents()
      precondition(staging.writeObjects([late]))
      withExtendedLifetime(provider) { check.poll() }
      if let change {
        precondition(staging.types?.contains(change) == true && check.items.isEmpty)
      } else {
        precondition(check.items.first?.kind == .image)
      }
    }
    print("PASS · lazy PNG providers adding OCR masks or replacing file URLs cannot bypass screening")
    var images: [ClipItem] = []
    var pixels: [Data] = []
    for (format, type) in [
      (NSBitmapImageRep.FileType.png, NSPasteboard.PasteboardType.png), (.tiff, .tiff),
    ] {
      let data = bitmap.representation(using: format, properties: [:])!
      board.clearContents()
      board.setData(data, forType: type)
      history.poll()
      let image = history.items[0]
      precondition(image.kind == .image && image.detail.contains("80 × 40"))
      for _ in 0..<100 where history.items[0].thumbnail == nil {
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      precondition(
        history.items[0].isImagePreview && history.items[0].thumbnail != nil && history.write(image)
      )
      let larger = await image.enlargedImage()
      precondition(larger?.size.width == 80)
      precondition(board.data(forType: type) == data)
      images.append(image)
      pixels.append(data)
      precondition(history.stage(image, on: staging))
      precondition(staging.data(forType: type) == data)
    }
    // Long images keep a cheap card thumbnail but decode original pixels
    // only when the enlarged reader opens; the clipboard payload is unchanged.
    do {
      let c = CGContext(data: nil, width: 400, height: 4200, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      c.setFillColor(gray: 1, alpha: 1)
      c.fill(CGRect(x: 0, y: 0, width: 400, height: 4200))
      let original = NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
      board.clearContents()
      board.setData(original, forType: .png)
      history.poll()
      for _ in 0..<100 where history.items[0].thumbnail == nil {
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      let card = history.items[0]
      precondition(card.isLongImagePreview && card.thumbnail?.size.height == 512)
      let larger = await card.enlargedImage()
      precondition(larger?.size == CGSize(width: 400, height: 4200))
      precondition(history.write(card) && board.data(forType: .png) == original)
      print("PASS · long clipboard preview at original pixels, original PNG unchanged")
    }
    precondition(ClipItem.canMerge(images) && history.write(images))
    let written = board.pasteboardItems!
    precondition(written.count == 2 && written[0].data(forType: .png) == pixels[0])
    precondition(written[1].data(forType: .tiff) == pixels[1])
    let unchanged = board.changeCount
    let priorOrder = history.items.map(\.id)
    precondition(!ClipItem.canMerge([]) && !ClipItem.canMerge([first, files]))
    precondition(!ClipItem.canMerge([files, images[0]]) && !ClipItem.canMerge([images[0], first]))
    precondition(!history.write([]))
    precondition(!history.write([first, files]))
    precondition(!history.write([files, images[0]]))
    precondition(!history.write([images[0], first]))
    precondition(board.changeCount == unchanged && board.pasteboardItems?.count == 2)
    precondition(history.items.map(\.id) == priorOrder)
    precondition(history.items.allSatisfy { $0.sourceIcon == nil })
    print(
      "PASS · multi-selection order, file deduplication, multiple images, mixed rejection and isolated staging"
    )

    func awaitImage(_ source: ClipHistory = history, line: UInt = #line) async throws -> ClipItem {
      for _ in 0..<200 where source.items.first?.isImagePreview != true {
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      guard let image = source.items.first, image.isImagePreview else {
        fatalError("Missing thumbnail after a single clipboard copy", line: line)
      }
      return image
    }

    do {
      let mixed = ClipHistory(board: staging)
      let file = scratch.appendingPathComponent("mixed.png")
      try pixels[0].write(to: file)
      let item = NSPasteboardItem()
      precondition(item.setString(file.absoluteString, forType: .URL))
      precondition(item.setData(pixels[0], forType: .png))
      staging.clearContents()
      precondition(staging.writeObjects([item]))
      mixed.poll()
      precondition(mixed.items.first?.payload == .files([file]))
      precondition(mixed.write(mixed.items[0]))
      precondition(staging.types?.contains(.fileURL) == true && staging.data(forType: .png) == nil)
      for scheme in [" file:", "\u{200b}file:", "\u{feff}file:", "\tfile:", "fi\u{200c}le:", "fi\tle:"] {
        let padded = NSPasteboardItem()
        precondition(padded.setString(scheme + file.absoluteString.dropFirst(5), forType: .URL))
        precondition(padded.setData(pixels[0], forType: .png))
        staging.clearContents()
        precondition(staging.writeObjects([padded]))
        mixed.poll()
        precondition(mixed.items.count == 1 && mixed.items.first?.payload == .files([file]))
      }
      print("PASS · a generic file URL with PNG replays the file, preserving its OCR exclusions")
    }
    do {
      let repeated = ClipHistory(board: staging)
      func copyPNG() {
        staging.clearContents()
        precondition(staging.setData(pixels[0], forType: .png))
        repeated.poll()
      }
      copyPNG()
      let id = repeated.items[0].id
      for _ in 0..<20 { copyPNG() }
      let ready = try await awaitImage(repeated)
      precondition(repeated.items.count == 1 && ready.id == id)
      copyPNG()
      let same = repeated.items[0]
      let full = await same.enlargedImage()
      precondition(!same.isPreviewPending && full != nil && full === ready.thumbnail)
      print("PASS · repeated image copy keeps one card and reuses a full-resolution thumbnail")
    }

    // A writer may clear the board before publishing data under the same changeCount.
    // Only the first, empty read is polled explicitly. A retry must not undo a pause or clear.
    do {
      let waiting = ClipHistory(board: staging)
      let paused = ClipHistory(board: staging)
      let cleared = ClipHistory(board: staging)
      let generation = staging.clearContents()
      for observer in [waiting, paused, cleared] {
        observer.poll()
        precondition(observer.items.isEmpty)
      }
      paused.ignoreCurrent()
      cleared.clear()
      precondition(staging.setData(pixels[0], forType: .png))
      precondition(staging.changeCount == generation)
      let preview = try await awaitImage(waiting)
      precondition(waiting.items.count == 1 && preview.kind == .image)
      precondition(preview.thumbnail?.size == NSSize(width: 80, height: 40))
      precondition(paused.items.isEmpty && cleared.items.isEmpty)
      precondition(staging.changeCount == generation && staging.data(forType: .png) == pixels[0])
      print("PASS · empty first read, PNG in same pasteboard change, pause and clear cancel retries")
    }

    // Finder can publish a URL before the writer has finished the image.
    // Each fresh history observes the same single pasteboard change exactly once.
    let latePNG = scratch.appendingPathComponent("首次复制.png")
    try Data().write(to: latePNG)
    let pending = ClipHistory(board: staging)
    let removed = ClipHistory(board: staging)
    let cleared = ClipHistory(board: staging)
    staging.clearContents()
    precondition(staging.writeObjects([latePNG as NSURL]))
    let copyGeneration = staging.changeCount
    for observer in [pending, removed, cleared] {
      observer.poll()
      precondition(observer.items.count == 1 && observer.items[0].kind == .files)
    }
    let originalID = pending.items[0].id
    try await Task.sleep(for: .milliseconds(150))
    precondition(!pending.items[0].isImagePreview)
    removed.remove(removed.items[0].id)
    cleared.clear()
    try pixels[0].write(to: latePNG)
    let recovered = try await awaitImage(pending)
    precondition(pending.items.map(\.id) == [originalID])
    precondition(
      recovered.kind == .files && recovered.thumbnail?.size == NSSize(width: 80, height: 40))
    precondition(recovered.detail.contains("80 × 40"))
    precondition(removed.items.isEmpty && cleared.items.isEmpty)
    precondition(staging.changeCount == copyGeneration)
    precondition(staging.readObjects(forClasses: [NSURL.self]) as? [URL] == [latePNG])
    print("PASS · first Finder copy, delayed PNG, stable ID, unchanged pasteboard and cancellation")
    try await checkFreshPreviews(on: staging, in: scratch, png: pixels[0],
                                 jpeg: bitmap.representation(using: .jpeg, properties: [:])!)

    let canvas = CGContext(
      data: nil, width: 2000, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    canvas.setFillColor(red: 0.8, green: 0.2, blue: 0.4, alpha: 1)
    canvas.fill(CGRect(x: 0, y: 0, width: 2000, height: 1000))
    let large = NSBitmapImageRep(cgImage: canvas.makeImage()!)
    let jpeg = scratch.appendingPathComponent("preview.jpg")
    let jpgBytes = large.representation(using: .jpeg, properties: [:])!
    try jpgBytes.write(to: jpeg)
    let largePNG = large.representation(using: .png, properties: [:])!
    try largePNG.write(to: urls[0])
    // A new copy of an updated file must keep its ID but refresh the image.
    try largePNG.write(to: latePNG, options: .atomic)
    let savedSmall = await recovered.enlargedImage()
    precondition(savedSmall != nil && savedSmall === recovered.thumbnail)
    staging.clearContents()
    precondition(staging.writeObjects([latePNG as NSURL]))
    pending.poll()
    let replaced = try await awaitImage(pending)
    precondition(replaced.id == originalID && replaced.thumbnail?.size.width == 512)

    // Skip an oversized sparse file without reading its contents. Continue
    // through a malformed candidate to the first displayable image.
    let oversized = scratch.appendingPathComponent("oversized.png")
    let malformed = scratch.appendingPathComponent("malformed.png")
    try pixels[0].write(to: oversized)
    let file = try FileHandle(forWritingTo: oversized)
    try file.truncate(atOffset: 64 * 1_048_576 + 1)
    try file.close()
    try Data(repeating: 0, count: 8192).write(to: malformed)
    put([oversized, malformed, jpeg] as [NSURL])
    let valid = try await awaitImage()
    precondition(valid.title == jpeg.lastPathComponent && valid.detail.contains("2000 × 1000"))
    print("PASS · replaced file refresh and oversized/invalid candidates skipped")
    put([jpeg as NSURL])
    let savedJPEG = try await awaitImage()
    precondition(savedJPEG.kind == .files && savedJPEG.detail.contains("2000 × 1000"))
    precondition(savedJPEG.thumbnail?.size == NSSize(width: 512, height: 256))
    let big = await savedJPEG.enlargedImage()
    precondition(big?.size == NSSize(width: 1600, height: 800))
    precondition(history.write(savedJPEG))
    precondition(board.readObjects(forClasses: [NSURL.self]) as? [URL] == [jpeg])
    let group = [urls[1], urls[0], jpeg]
    put(group as [NSURL])
    let mixed = try await awaitImage()
    precondition(mixed.title == urls[0].lastPathComponent)
    precondition(mixed.kind == .files && mixed.detail == "3 个项目 · 2000 × 1000")
    precondition(ClipItem.canMerge([savedJPEG, mixed]) && !ClipItem.canMerge([savedJPEG, images[0]]))
    precondition(history.write([savedJPEG, mixed]))
    precondition(board.readObjects(forClasses: [NSURL.self]) as? [URL] == [jpeg, urls[1], urls[0]])
    put(urls as [NSURL])
    let refreshed = try await awaitImage()
    precondition(refreshed.id == files.id && refreshed.thumbnail?.size.width == 512)
    board.clearContents()
    board.setData(jpgBytes, forType: .init("public.jpeg"))
    history.poll()
    let copiedJPEG = try await awaitImage()
    precondition(copiedJPEG.kind == .image && copiedJPEG.thumbnail?.size.width == 512)
    let symlink = scratch.appendingPathComponent("skip.jpg")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: jpeg)
    put([symlink as NSURL])
    let skipped = await history.items[0].enlargedImage()
    precondition(!history.items[0].isImagePreview && skipped == nil)
    put([jpeg as NSURL])
    history.remove(savedJPEG.id)
    put([urls[0] as NSURL])
    history.clear()
    try await Task.sleep(nanoseconds: 50_000_000)
    precondition(history.items.isEmpty)
    print(
      "PASS · Finder URL previews, mixed file lists, 512/1600px rendering, symlink skip and cancellation"
    )

    history.clear()
    text("pinned")
    let pinned = history.items[0].id
    let initialRevision = history.items[0].searchRevision
    history.togglePin(pinned)
    precondition(history.items[0].searchRevision == initialRevision)
    for i in 0...55 { text("recent-\(i)") }
    precondition(history.items.count == 50)
    precondition(history.items[0].pinned && history.items[0].id == pinned)
    precondition(history.items[1].title == "recent-55")
    text("pinned")
    precondition(history.items.count == 50 && history.items[0].pinned)
    precondition(history.items[0].id == pinned && history.items[0].searchRevision != initialRevision)
    let older = history.items[2].id
    history.togglePin(older)
    precondition(history.items[0].id == older && history.items[1].id == pinned)
    history.togglePin(older)
    precondition(history.items[2].id == older && !history.items[2].pinned)
    let reverseIDs = history.items.reversed().map(\.id)
    let all = ClipItem.ordered(reverseIDs, in: history.items)!
    precondition(all.map(\.id) == reverseIDs && history.write(all))
    precondition(board.string(forType: .string) == all.map(\.title).joined(separator: "\n"))
    precondition(history.items.map(\.id) == [pinned] + reverseIDs.dropLast())
    history.togglePin(pinned)
    precondition(history.items.map(\.id) == reverseIDs)
    history.remove(pinned)
    precondition(history.items.count == 49)
    precondition(ClipItem.ordered(reverseIDs, in: history.items) == nil)
    print("PASS · 50 selections retain reverse order and a stale batch is rejected")
    history.clear()
    precondition(history.items.isEmpty)
    print(
      "PASS · private pasteboard text, rich and plain paste, links, files, image previews, filtering, pause, pin and limits"
    )
  }
}
