import AppKit

// Search only live app data. Keep OCR results tied to the lifetime of the source image.
@MainActor final class UnifiedSearch {
  typealias Reader = @Sendable (CGImage, CaptureRedactions) throws -> [CaptureLine]

  final class Recognition {
    let id = UUID().uuidString
    let text: String
    let redactions: CaptureRedactions
    init(_ text: String, redactions: CaptureRedactions) {
      self.text = text
      self.redactions = redactions
    }
  }
  private let texts = NSMapTable<NSImage, Recognition>(
    keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
  private var recognitionGeneration = 0

  func releaseRecognitions() -> Int {
    recognitionGeneration &+= 1
    let count = texts.count
    texts.removeAllObjects()
    return count
  }
  private struct ClipRow: Sendable {
    let id: String
    let title, body, source: String
    let url: String?
  }
  private static nonisolated func excerpt(_ body: String, _ term: String) -> String? {
    let start: String.Index
    if term.isEmpty {
      start = body.startIndex
    } else {
      guard let range = body.localizedStandardRange(of: term) else { return nil }
      start =
        body.index(range.lowerBound, offsetBy: -12, limitedBy: body.startIndex) ?? body.startIndex
    }
    return (start == body.startIndex ? "" : "…")
      + body[start...].prefix(88).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
  }
  private func cachedRecognition(_ image: NSImage) -> Recognition? {
    guard let cached = texts.object(forKey: image) else { return nil }
    guard cached.redactions === CaptureRedactions.of(image) else {
      texts.removeObject(forKey: image)
      return nil
    }
    return cached
  }

  func recognize(
    _ image: NSImage,
    timeout: DispatchTimeInterval? = nil,
    using read: Reader? = nil
  ) async -> Recognition? {
    guard !Task.isCancelled else { return nil }
    if let cached = cachedRecognition(image) { return cached }
    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let generation = recognitionGeneration
    let redactions = CaptureRedactions.of(image)
    // Only explicit image searches get here. Allow the first Vision segment to
    // finish compiling the model without extending the queue or later strips.
    let outcome = try? await CaptureVision.run(
      priority: .utility, timeout: timeout ?? CaptureVision.idleLimit,
      firstLimit: timeout == nil ? CaptureVision.firstSegmentLimit : nil
    ) { request, begin in
      let lines = try read?(cg, redactions)
        ?? CaptureLine.read(cg, excluding: redactions, request: request, beginSegment: begin)
      return lines.map(\.text).joined(separator: "\n")
    }
    guard !Task.isCancelled, recognitionGeneration == generation,
      CaptureRedactions.of(image) === redactions else { return nil }
    if let cached = cachedRecognition(image) { return cached }
    // An empty successful read is cacheable. A failed tile must be retried
    // on the next search, without caching partial or unmasked text.
    guard let value = outcome else { return nil }
    let result = Recognition(value, redactions: redactions)
    texts.setObject(result, forKey: image)
    return result
  }

  func find(
    _ term: String, scope: SearchScope, desktop: Desktop, using read: Reader? = nil,
    emit: ([PaletteItem]) -> Void
  ) async {
    let model = desktop.model
    func includes(_ s: SearchScope) -> Bool { scope == .all || scope == s }
    let limit = scope == .all ? 12 : 100
    var rows = [PaletteItem]()
    if includes(.files) {
      let groups =
        [(model.groupName, model.entries)]
        + model.parked.keys.sorted().map { ($0, model.parked[$0]!.entries) }
      outer: for (group, entries) in groups {
        for entry in entries {
          let name = entry.url.lastPathComponent
          if term.isEmpty || name.localizedStandardContains(term)
            || group.localizedStandardContains(term)
          {
            let folder = entry.url.deletingLastPathComponent().path
            rows.append(.init(.local(.files, entry.searchRevision.uuidString), name, "tray.full",
                              location: (group, folder)))
            if rows.count >= limit { break outer }
          }
        }
      }
    }
    if includes(.clips) {
      let history = desktop.clips.state.history
      history.expire(after: model.clipLifetime)
      let input = history.items.map { item in
        let url: String?
        if case .text(_, let address, _) = item.payload { url = address } else { url = nil }
        // A repeat copy may reuse the card ID with a different source or
        // rich payload. Only the copy that actually matched may be used.
        return ClipRow(
          id: item.searchRevision.uuidString, title: item.title, body: item.searchable,
          source: item.sourceName ?? "", url: url)
      }
      let job = Task.detached(priority: .userInitiated) {
        var matches = [PaletteItem]()
        for row in input {
          if Task.isCancelled || matches.count >= limit { break }
          let hit = Self.excerpt(row.body, term)
          guard
            hit != nil || row.source.localizedStandardContains(term)
              || row.title.localizedStandardContains(term)
          else { continue }
          // A link can also match a different plain-text title. Show the same
          // URL that Command-Return and the AI actions will receive.
          let title: String
          if term.isEmpty { title = row.title }
          else if let url = row.url { title = Self.excerpt(url, term) ?? row.title }
          else { title = hit ?? row.title }
          matches.append(.init(.local(.clips, row.id), title, "doc.on.clipboard", row.source))
        }
        return matches
      }
      let matches = await withTaskCancellationHandler(
        operation: { await job.value }, onCancel: { job.cancel() })
      guard !Task.isCancelled else { return }
      rows += matches
    }
    guard !Task.isCancelled else { return }
    let capture = model.capture
    if includes(.captures), let hit = Self.excerpt(capture.text, term), !hit.isEmpty {
      rows.append(.init(.local(.captures, capture.textID.uuidString), hit, "text.viewfinder"))
    }
    let pins = capture.pictures.windows.reversed()
    if includes(.pins) {
      for pin in pins {
        let name = pin.searchName.isEmpty ? "贴图 · " + pin.searchGroup : pin.searchName
        if term.isEmpty || name.localizedStandardContains(term)
          || pin.searchGroup.localizedStandardContains(term)
        {
          rows.append(.init(.local(.pins, pin.searchID.uuidString), name, "pin", pin.searchGroup))
        }
      }
    }
    // Every batch contains prior hits. A slow read can outlive a clipboard
    // entry, a pin, or the masks on which an earlier OCR result depended.
    var pinResults = [String: String]()
    func publish(added: Bool) {
      guard !Task.isCancelled else { return }
      let before = rows.count
      if includes(.clips), !rows.isEmpty {
        let history = desktop.clips.state.history
        history.expire(after: model.clipLifetime)
        let live = Set(history.items.map(\.searchRevision))
        rows.removeAll { row in
          if case .local(.clips, let id) = row.route {
            guard let revision = UUID(uuidString: id) else { return true }
            return !live.contains(revision)
          }
          return false
        }
      }
      if includes(.captures) {
        let current = capture.textID.uuidString
        let live = Set(capture.recentImages.compactMap { cachedRecognition($0)?.id })
        rows.removeAll { row in
          if case .local(.captures, let id) = row.route { return id != current && !live.contains(id) }
          return false
        }
      }
      if includes(.pins), !rows.isEmpty {
        let live = Dictionary(uniqueKeysWithValues: capture.pictures.windows.map { ($0.searchID.uuidString, $0) })
        rows.removeAll { row in
          guard case .local(.pins, let id) = row.route else { return false }
          guard let pin = live[id] else { return true }
          guard let result = pinResults[id] else { return false }
          guard let image = pin.displayedImage else { return true }
          return cachedRecognition(image)?.id != result
        }
      }
      if added || before != rows.count { emit(rows) }
    }
    publish(added: true)
    // The last await may have failed or returned no matches. In that case
    // there is no new hit to trigger publication of any removals.
    defer { publish(added: false) }
    // A general query can reuse existing, still-valid text. Only a dedicated
    // image search should submit previously unseen pixels to Vision.
    func recognition(_ image: NSImage) async -> Recognition? {
      if scope == .all { return cachedRecognition(image) }
      return await recognize(image, using: read)
    }
    var seen = Set([capture.text])
    if includes(.captures) {
      for image in capture.recentImages {
        guard !Task.isCancelled else { return }
        guard let result = await recognition(image), seen.insert(result.text).inserted,
          let hit = Self.excerpt(result.text, term), !hit.isEmpty
        else { continue }
        rows.append(.init(.local(.captures, result.id), hit, "text.viewfinder"))
        publish(added: true)
      }
    }
    if includes(.pins), !term.isEmpty {
      for pin in pins {
        guard !Task.isCancelled else { return }
        let route = CommandRoute.local(.pins, pin.searchID.uuidString)
        guard capture.pictures.windows.contains(where: { $0 === pin }),
          !rows.contains(where: { $0.route == route }), let image = pin.displayedImage else {
          continue
        }
        guard let result = await recognition(image), let hit = Self.excerpt(result.text, term),
          pin.displayedImage === image
        else { continue }
        pinResults[pin.searchID.uuidString] = result.id
        rows.append(.init(route, hit, "pin", pin.searchGroup))
        publish(added: true)
      }
    }
  }
  func execute(
    _ scope: SearchScope, key: String, in palette: CommandPalette, process: Bool, ai: String? = nil
  ) {
    let desktop = palette.desktop
    let model = desktop.model
    let history = desktop.clips.state.history
    let capture = model.capture
    switch scope {
    case .clips:
      history.expire(after: model.clipLifetime)
      if let revision = UUID(uuidString: key),
        let card = history.items.first(where: { $0.searchRevision == revision })
      {
        let input = CommandInput(card)
        if let ai {
          guard let text = input.text else {
            palette.feedback = "请先选择纯文字"
            return
          }
          palette.feedback = palette.startAI(text, task: ai, from: .local(scope, key)) ?? ""
        } else if process {
          palette.process(input, from: .local(scope, key))
        } else {
          palette.copyHistoryItem(card)
        }
        return
      }
    case .files:
      let groups =
        [(model.groupName, model.entries)] + model.parked.map { ($0.key, $0.value.entries) }
      for (group, entries) in groups {
        guard let file = entries.first(where: { $0.searchRevision.uuidString == key }) else { continue }
        if process {
          palette.process(.files([file.url], origin: .shelf([file])), from: .local(scope, key))
          return
        }
        guard model.canSwitchGroup else {
          palette.feedback = "请先结束岛内的当前操作"
          return
        }
        palette.close()
        model.switchGroup(group)
        desktop.show()
        model.closePreview()
        model.showingLive = false
        model.editing = false
        model.fileSearch = nil
        model.hoveredID = nil
        model.selectFile(file.id)
        return
      }
    case .captures:
      let value = key == capture.textID.uuidString
        ? capture.text
        : capture.recentImages.compactMap { cachedRecognition($0) }.first { $0.id == key }?.text
      guard let value, !value.isEmpty else {
        palette.captureResultChanged()
        return
      }
      if let ai {
        palette.feedback = palette.startAI(value, task: ai, from: .local(scope, key)) ?? ""
      } else if process {
        palette.process(.text(value), from: .local(scope, key))
      } else {
        let copied = CaptureOCRView.copyTransient(value, to: desktop.clips.state.history.board)
        palette.feedback = copied ? "已复制" : "复制失败"
      }
      return
    case .pins:
      if let pin = capture.pictures.windows.first(where: { $0.searchID.uuidString == key }) {
        if process, let image = pin.displayedImage, let data = image.tiffRepresentation {
          palette.process(.image(data, .tiff, masks: .of(image)), from: .local(scope, key))
        } else {
          palette.close()
          capture.pictures.reveal(pin)
        }
        return
      }
    default: break
    }
    palette.feedback = "内容已移除，请重新搜索"
  }
}
