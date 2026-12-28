import AppKit

// Opening a search result is not a new import. Retain the selected row or
// copy until the command runs, even if its URL or visible row ID is reused.
extension CommandInput.FileOrigin {
  @MainActor func isCurrent(_ urls: [URL], in desktop: Desktop) -> Bool {
    switch self {
    case .selection: return true
    case .shelf(let entries):
      let model = desktop.model
      let rows = model.entries + model.parked.values.flatMap(\.entries)
      let live = Set(rows.map(ObjectIdentifier.init))
      return entries.count == urls.count && zip(entries, urls).allSatisfy {
        $0.url == $1 && live.contains(ObjectIdentifier($0))
      }
    case .history(let revision, _, _, let unavailable):
      let history = desktop.clips.state.history
      history.expire(after: desktop.model.clipLifetime)
      return !unavailable && history.items.contains { item in
        guard item.searchRevision == revision, !item.filePreviewUnavailable,
          case .files(let current) = item.payload else { return false }
        return current == urls
      }
    }
  }

  // Do not replace a binding obtained by another preview while we waited.
  @MainActor func bind(_ checked: [URL: CommandImageSource.Identity]) -> Bool {
    guard case .shelf(let entries) = self, !checked.isEmpty else { return true }
    let matches = entries.compactMap { entry in
      checked[entry.url.standardizedFileURL].map { (entry, $0) }
    }
    guard matches.allSatisfy({ $0.imageSource == nil || $0.imageSource == $1.source }) else { return false }
    for (entry, identity) in matches { entry.imageSource = identity.source }
    return true
  }

  @MainActor func conflicts(with model: Model, checked: [URL: CommandImageSource.Identity],
                            collecting: Bool) -> Bool {
    guard !model.entries.isEmpty else { return false }
    // Two groups can hold different generations of the same image. Looking
    // up a parked row must never replace the current group's binding.
    if case .shelf(let entries) = self {
      let requested = Set(entries.map { $0.url.standardizedFileURL })
      let originals = Set(entries.map(ObjectIdentifier.init))
      return model.entries.contains { row in
        let key = row.url.standardizedFileURL
        guard requested.contains(key), !originals.contains(ObjectIdentifier(row)) else { return false }
        // Collection can deduplicate the same verified image. Processing
        // must keep even identical rows in separate groups.
        return !collecting || checked[key]?.matches(row) != true
      }
    }
    return CommandImageSource.conflicts(with: model, checked: checked)
  }
}

// Retain only revisions and file metadata while validating a paste or a
// transfer to the shelf. Resolve the current cards again before committing.
@MainActor
struct ClipImageTransfer {
  private let positions: [ClipPosition]
  let pendingWrite: ClipHistory.PendingWrite
  let images: [CommandImageSource]

  init?(_ items: [ClipItem], model: Model, history: ClipHistory) {
    guard !items.isEmpty else { return nil }
    pendingWrite = history.pendingWrite()
    positions = items.map(ClipPosition.init)
    var sources: [CommandImageSource] = []
    var kinds = [String: Kind]()
    for item in items {
      guard case .files(let urls) = item.payload else { continue }
      guard !item.filePreviewUnavailable, case .files(_, let origin) = CommandInput(item) else { return nil }
      // Include image types that cannot produce a strip thumbnail. Resolve
      // each extension once, even for a large selection from Finder.
      let imageURLs = urls.filter { url in
        guard !url.hasDirectoryPath else { return false }
        let ext = url.pathExtension.lowercased()
        if let kind = kinds[ext] { return kind == .image }
        let kind = Kind.of(url, isDirectory: false)
        kinds[ext] = kind
        return kind == .image
      }
      guard !imageURLs.isEmpty else { continue }
      sources += CommandImageSource.images(imageURLs, origin: origin, scratch: model.scratch)
    }
    images = sources
  }

  func currentItems(in history: ClipHistory, lifetime: Int) -> [ClipItem]? {
    history.expire(after: lifetime)
    guard !Task.isCancelled, history.board.changeCount == pendingWrite.changeCount,
      let items = ClipItem.ordered(positions.map(\.id), in: history.items),
      zip(items, positions).allSatisfy({ $0.searchRevision == $1.revision && !$0.filePreviewUnavailable })
    else { return nil }
    return items
  }

  func conflicts(with model: Model, checked: [URL: CommandImageSource.Identity]) -> Bool {
    CommandImageSource.conflicts(with: model, checked: checked)
  }
}

extension CommandImageSource {
  @MainActor static func conflicts(with model: Model, checked: [URL: Identity]) -> Bool {
    !checked.isEmpty && model.entries.contains {
      guard let identity = checked[$0.url.standardizedFileURL] else { return false }
      return !identity.matches($0)
    }
  }
}

// Only metadata crosses the worker boundary. Match both the thumbnail's
// source and the open file holding the OCR exclusion boxes.
struct CommandImageSource: Sendable {
  // A row that has not received a thumbnail yet still has an import inode
  // and timestamp. Verify both before allowing a duplicate collection.
  struct Identity: Sendable {
    let source: CaptureRedactions.OCRSource.Identity
    let file: ClipImages.FileSource

    @MainActor func matches(_ entry: Entry) -> Bool {
      if let original = entry.imageSource { return original == source }
      let seconds = Int(entry.imageReceivedAt / 1_000_000_000)
      let nanos = Int(entry.imageReceivedAt % 1_000_000_000)
      let changed = file.changed
      return entry.kind == .image && file.url == entry.url && entry.receivedInode == file.inode &&
        (changed.tv_sec < seconds || (changed.tv_sec == seconds && changed.tv_nsec <= nanos))
    }
  }

  let url: URL
  let managed: Bool
  enum Receipt: Sendable {
    case shelf(CaptureRedactions.OCRSource.Identity?, UInt64, UInt64?)
    case paste(Date, ClipImages.FileSource?)
  }
  let receipt: Receipt

  @MainActor static func images(_ urls: [URL], origin: CommandInput.FileOrigin,
                                kinds: [Kind]? = nil, scratch: URL) -> [Self] {
    let root = scratch.standardizedFileURL.path
    return urls.enumerated().compactMap { index, url in
      let receipt: Receipt
      switch origin {
      case .shelf(let entries):
        guard entries.indices.contains(index), entries[index].url == url else { return nil }
        let entry = entries[index]
        guard entry.kind == .image else { return nil }
        receipt = .shelf(entry.imageSource, entry.imageReceivedAt, entry.receivedInode)
      case .selection(let date):
        if let kinds, kinds[index] != .image { return nil }
        receipt = .paste(date, nil)
      case .history(_, let date, let preview, _):
        if let kinds, kinds[index] != .image { return nil }
        receipt = .paste(date, preview?.url == url ? preview : nil)
      }
      let managed = url.deletingLastPathComponent().standardizedFileURL.path == root
      return Self(url: url, managed: managed, receipt: receipt)
    }
  }

  // Never do filesystem work on the main actor or hop back to it per image.
  // An unbound paste needs its path checked before opening. A thumbnail we
  // already showed or a history preview supplies an exact file version.
  static func validate(_ images: [Self], rendered: ClipImages.FileSource?,
                       pendingWrite: ClipHistory.PendingWrite? = nil) async throws -> [URL: Identity] {
    var result = [URL: Identity]()
    let batch = ClipImages.LocalBatch()
    for image in images {
      try Task.checkCancellation()
      let verified = try autoreleasepool { try image.identity(rendered: rendered, batch: batch) }
      let key = image.url.standardizedFileURL
      if let previous = result[key], previous.source != verified.source { throw CaptureRedactions.OCRSource.Changed() }
      result[key] = verified
    }
    // Reuse the batch's final metadata pass after the propagation window.
    // Even a single image can be replaced while this task is suspended.
    if let pendingWrite, pendingWrite.isObserved {
      try await pendingWrite.waitForPropagation()
      try recheck(images, checked: result, batch: .init())
    } else if images.count > 1 {
      try recheck(images, checked: result, batch: batch)
    }
    return result
  }

  // Early files can change while the rest of a large batch is checked.
  // Revisit the oldest checks last, without decoding pixels or masks again.
  static func recheck(_ images: [Self], checked: [URL: Identity], batch: ClipImages.LocalBatch) throws {
    for image in images.reversed() {
      try Task.checkCancellation()
      guard let identity = checked[image.url.standardizedFileURL] else { throw CaptureRedactions.OCRSource.Changed() }
      let matches: Bool
      switch image.receipt {
      case .paste:
        matches = batch.localFile(image.url) { _, info in identity.file.matches(info) } == true
      case .shelf:
        var info = stat()
        let flags = identity.source.managed ? AT_SYMLINK_NOFOLLOW : 0
        matches = fstatat(AT_FDCWD, image.url.path, &info, flags) == 0 && identity.file.matches(info)
      }
      guard matches else { throw CaptureRedactions.OCRSource.Changed() }
    }
  }

  // Never decode a replacement before checking the shelf's original receipt.
  // The decoder checks the same file before reading and we recheck its masks
  // and identity after the asynchronous decode, before publishing any pixels.
  func preview() async -> (ClipImages.Preview, Identity)? {
    let original: ClipImages.FileSource?
    let copiedAt: Date?
    switch receipt {
    case .shelf:
      guard let checked = try? identity(rendered: nil, batch: .init(), previewing: true) else { return nil }
      original = checked.file
      copiedAt = nil
    case .paste(let date, let copy):
      original = copy
      copiedAt = copy == nil ? date : nil
    }
    guard let result = await ClipImages.shared.load(.files([url]), maxPixel: 96, original: original, copiedAt: copiedAt),
      let file = result.file, !Task.isCancelled,
      let checked = try? identity(rendered: file, batch: .init(), previewing: true) else { return nil }
    return (result, checked)
  }

  private func identity(rendered: ClipImages.FileSource?, batch: ClipImages.LocalBatch,
                        previewing: Bool = false) throws -> Identity {
    typealias Source = CaptureRedactions.OCRSource
    let original: Source.Identity?
    if case .shelf(let source, _, _) = receipt { original = source } else { original = nil }
    let managed = original?.managed ?? self.managed
    func verified(_ file: Source) throws -> Identity {
      if case .shelf(nil, let received, let inode) = receipt {
        try file.validateReceived(at: received, inode: inode)
      }
      guard rendered == nil || (rendered?.url == url && rendered?.matches(file.info) == true) else {
        throw Source.Changed()
      }
      let identity = try file.identity()
      guard original == nil || original == identity else { throw Source.Changed() }
      return Identity(source: identity, file: ClipImages.FileSource(url, file.info))
    }
    func local(_ path: String, _ expected: ClipImages.FileSource) -> Identity? {
      let local = URL(filePath: path, directoryHint: .notDirectory)
      guard let file = try? Source(local, managed: managed, localPaste: true),
        expected.matches(file.info) else { return nil }
      return try? verified(file)
    }
    let result: Identity?
    switch receipt {
    case .paste(let date, let copy):
      result = batch.check(url, since: date, matching: copy ?? rendered, local)
    case .shelf where previewing:
      result = batch.localFile(url) { path, info in local(path, ClipImages.FileSource(url, info)) }
    case .shelf:
      return try verified(Source(url, managed: managed))
    }
    guard let result else { throw Source.Changed() }
    return result
  }
}
