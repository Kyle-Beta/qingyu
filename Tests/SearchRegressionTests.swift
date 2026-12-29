import AppKit

@MainActor
func checkClipLinkAI(_ desktop: Desktop, board: NSPasteboard) {
  let state = desktop.clips.state
  let original = desktop.model.quickAI
  defer { desktop.model.quickAI = original }
  var sent = [String]()
  desktop.model.quickAI = { value, _ in sent.append(value); return nil }
  state.history.clear()
  let title = "Quarterly " + String(repeating: "report ", count: 50)
  func copyLink(_ url: String) -> ClipItem {
    let link = NSPasteboardItem()
    precondition(link.setString(title, forType: .string))
    precondition(link.setString(url, forType: .URL))
    board.clearContents()
    precondition(board.writeObjects([link]))
    state.history.poll()
    return state.history.items.first { CommandInput($0.payload).text == url }!
  }
  let url = "https://example.invalid/docs?access_code=synthetic"
  let card = copyLink(url)
  state.query = "Quarterly"
  precondition(state.filtered.first?.id == card.id)
  precondition(state.cardTitle(card) == url && state.matchedExcerpt(card).contains("Quarterly"))
  state.requestQuickAI(card, task: "翻译为中文")
  precondition(sent.isEmpty && state.pendingLinkItem?.id == card.id)
  state.pendingLinkPrompt = nil
  state.confirmLinkAI()
  precondition(sent.isEmpty)
  let longURL = url + String(repeating: "a", count: 300) + "&end=visible"
  let long = copyLink(longURL)
  state.requestQuickAI(long, task: "润色")
  precondition(sent.isEmpty && CommandInput(state.pendingLinkItem!.payload).text == longURL)
  state.confirmLinkAI()
  precondition(sent == [longURL] && state.pendingLinkPrompt == nil)
  state.requestQuickAI(card, task: "润色")
  state.history.remove(card.id)
  state.confirmLinkAI()
  state.requestQuickAI(card, task: "润色")
  precondition(state.pendingLinkPrompt == nil && sent == [longURL])
  let secret = copyLink("https://example.invalid/?db_pass%77ord=DEMO")
  state.requestQuickAI(secret, task: "润色")
  precondition(state.pendingLinkPrompt == nil && sent == [longURL] && state.feedback.contains("敏感"))
  state.query = ""
  for text in [
    url + String(repeating: "x", count: 8192), " \nHTTPS://example.invalid/docs\n",
    String(repeating: " ", count: 20_000) + "\u{3000}\u{feff}" + url,
  ] {
    board.clearContents()
    precondition(board.setString(text, forType: .string))
    state.history.poll()
    let plain = state.history.items.first { CommandInput($0.payload).text == text }!
    state.requestQuickAI(plain, task: "润色")
    precondition(state.pendingLinkItem?.id == plain.id && sent == [longURL])
    state.pendingLinkPrompt = nil
  }
  board.clearContents()
  precondition(board.setString(title, forType: .string))
  state.history.poll()
  let plain = state.history.items.first { CommandInput($0.payload).text == title }!
  state.requestQuickAI(plain, task: "润色")
  precondition(state.pendingLinkPrompt == nil && sent == [longURL, title])
  print("PASS · link cards keep the URL visible and only submit the reviewed link after confirmation")
}

@MainActor
func checkLinkExpiry(board: NSPasteboard) async throws {
  let address = "https://example.invalid/" + String(repeating: "x", count: 250) + "?id=private"
  let link = ClipItem(kind: .link, title: String(address.prefix(200)), detail: "example.invalid",
    searchable: address, payload: .text("Preview", url: address, formats: [:]), byteCount: address.utf8.count)
  var sent = 0
  func makeState() -> ClipState {
    let state = ClipState(ClipHistory(board: board))
    state.lifetime = { 1 }
    state.quickAI = { _, _ in sent += 1 }
    precondition(state.history.restore([(0, link)], lifetime: 0) == [link.id])
    return state
  }
  let reviewing = makeState(), stale = makeState(), pinned = makeState()
  reviewing.requestQuickAI(link, task: "润色")
  pinned.requestQuickAI(link, task: "翻译")
  pinned.pin(link)
  precondition(reviewing.pendingLinkItem?.id == link.id && pinned.pendingLinkItem?.pinned == true)
  for _ in 0..<150 where reviewing.pendingLinkPrompt != nil {
    try await Task.sleep(for: .milliseconds(20))
  }
  precondition(Date().timeIntervalSince(link.date) >= 1)
  precondition(reviewing.pendingLinkPrompt == nil && reviewing.history.items.isEmpty)
  reviewing.confirmLinkAI()
  // A delay between the privacy deadline and the regular cleanup must not
  // reveal the complete URL when a truncated card is subsequently clicked.
  precondition(stale.history.items.count == 1)
  stale.requestQuickAI(link, task: "润色")
  precondition(stale.pendingLinkPrompt == nil && stale.history.items.isEmpty)
  stale.confirmLinkAI()
  precondition(pinned.pendingLinkItem?.id == link.id)
  pinned.pin(link)
  precondition(pinned.pendingLinkPrompt == nil && pinned.history.items.isEmpty && sent == 0)
  print("PASS · expired link parameters stay hidden before and during confirmation, pins keep their lifetime")
}

@MainActor
private func checkVisionDeadlines() async throws {
  // Hold the slow notification until after the worker finishes both segments.
  // Even in this order, the final value must require local review.
  let waitForNotice = DispatchSemaphore(value: 0)
  let releaseNotice = DispatchSemaphore(value: 0)
  let reviewed = try await CaptureVision.runForPanel(
    timeout: .milliseconds(200), firstLimit: .seconds(4),
    onSlow: {
      waitForNotice.signal()
      precondition(releaseNotice.wait(timeout: .now() + 4) == .success)
    }
  ) { _, begin in
    try begin()
    precondition(waitForNotice.wait(timeout: .now() + 4) == .success)
    try begin()
    return "Complete"
  }
  releaseNotice.signal()
  precondition(reviewed.value == "Complete" && reviewed.slow)
  print("PASS · cold Vision continues the same request and marks the whole result local-only")

  // Cancellation while the model is still starting must release the caller.
  let (notices, announced) = AsyncStream<Void>.makeStream()
  let release = DispatchSemaphore(value: 0)
  let pending = Task {
    defer { announced.finish() }
    return try await CaptureVision.runForPanel(
      timeout: .milliseconds(200), firstLimit: .seconds(6),
      onSlow: { announced.yield() }
    ) { _, begin in
      try begin()
      precondition(release.wait(timeout: .now() + 4) == .success)
      return "Late"
    }
  }
  var iterator = notices.makeAsyncIterator()
  guard let _ = await iterator.next() else { preconditionFailure("Missing cold start event") }
  pending.cancel()
  do {
    _ = try await pending.value
    preconditionFailure("Cold request ignored cancellation")
  } catch is CancellationError {}
  release.signal()

  // No keepalive for subsequent strips, even after a quick first strip.
  let unblock = DispatchSemaphore(value: 0)
  do {
    _ = try await CaptureVision.runForPanel(
      timeout: .milliseconds(200), firstLimit: .seconds(6),
      onSlow: { preconditionFailure("Extended the wrong strip") }
    ) { _, begin in
      try begin()
      try begin()
      precondition(unblock.wait(timeout: .now() + 4) == .success)
      return "Partial"
    }
    preconditionFailure("Second segment exceeded its idle timeout")
  } catch is CaptureVision.Timeout {}
  unblock.signal()

  // Zero limits force expiry before work, before publication, and before
  // renewal. They must hold even when the timer queue has not yet run.
  for phase in ["queue", "publish", "renew"] {
    do {
      _ = try await CaptureVision.runForPanel(
        timeout: phase == "queue" ? .nanoseconds(0) : .seconds(1),
        firstLimit: phase == "queue" ? .seconds(4) : .nanoseconds(0),
        onSlow: { preconditionFailure("Expired work was extended") }
      ) { _, begin in
        precondition(phase != "queue", "Expired work started")
        try begin()
        if phase == "renew" {
          try begin()
          preconditionFailure("Expired segment was renewed")
        }
        return "Expired"
      }
      preconditionFailure("Expired work was accepted during \(phase)")
    } catch is CaptureVision.Timeout {}
  }
  print("PASS · Vision cancellation, queue, hard expiry and later strips stay bounded")
}

@MainActor
private func checkSearchNavigation() async throws {
  let desktop = Desktop(), board = NSPasteboard.withUniqueName()
  let model = desktop.model
  desktop.clips = ClipboardController(model: model, board: board)
  desktop.panel = IslandPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
  desktop.panel.model = model
  let commands = desktop.commands, history = desktop.clips.state.history
  defer { commands.close(); board.releaseGlobally() }
  func settled() async throws {
    for _ in 0..<250 where commands.searching { try await Task.sleep(for: .milliseconds(20)) }
    precondition(commands.window != nil && !commands.searching)
  }
  func key(_ code: UInt16, command: Bool = false) {
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: command ? .command : [],
      timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
      isARepeat: false, keyCode: code)!
    precondition(commands.handle(event))
  }
  func copy(_ text: String) {
    board.clearContents()
    precondition(board.setString(text, forType: .string))
    history.poll()
  }
  copy("截图 甲")
  copy("截图 乙")
  precondition(commands.preparePanel(nil) != nil)
  commands.query = "截图"
  commands.scope = .commands
  precondition(commands.rows.contains { $0.route == .capture })
  for scope: SearchScope in [.files, .pins, .captures] {
    commands.scope = scope
    try await settled()
    precondition(commands.rows.isEmpty)
  }
  commands.scope = .clips
  try await settled()
  precondition(commands.rows.count == 2 && commands.rows.allSatisfy {
    if case .local(.clips, _) = $0.route { return true }
    return false
  })
  key(125)
  let selected = commands.rows[1]
  key(36, command: true)
  precondition(commands.input?.text == "截图 甲")
  commands.query = "保存"
  key(53)
  precondition(commands.input != nil && commands.query.isEmpty)
  copy("截图 丙")
  key(53)
  try await settled()
  precondition(commands.scope == .clips && commands.query == "截图" && commands.index == 2)
  precondition(commands.rows[commands.index].id == selected.id)
  key(36, command: true)
  copy("截图 甲") // Same card ID, different copy revision.
  commands.load(nil) // The attachment's × button.
  try await settled()
  precondition(!commands.rows.isEmpty && commands.index == -1 && commands.feedback.contains("重新选择"))
  key(36)
  precondition(commands.window != nil && commands.input == nil)
  commands.scope = .all
  try await settled()
  precondition(commands.rows.contains { $0.route == .capture })
  commands.execute(commands.rows.first { $0.route == .useText }!)
  key(53)
  try await settled()
  precondition(commands.query == "截图" && commands.rows[commands.index].route == .useText)
  print("PASS · scoped search, Esc and attachment removal restore live revisions without retargeting Return")

  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let folders = ["A", "B"].map { root.appendingPathComponent($0, isDirectory: true) }
  for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
  let urls = folders.map { $0.appendingPathComponent("截图.txt") }
  for url in urls { try Data().write(to: url) }
  let group = model.groupName
  model.entries = [Entry(root.appendingPathComponent("other.txt")), Entry(urls[0])]
  model.parked = ["工作": ShelfGroup(entries: [Entry(urls[1])])]
  commands.scope = .files
  try await settled()
  precondition(commands.rows.map(\.title) == ["截图.txt", "截图.txt"])
  precondition(commands.rows.compactMap { $0.location?.group } == [group, "工作"])
  precondition(commands.rows.compactMap { $0.location?.folder } == folders.map(\.path))
  commands.query = ""
  try await settled()
  precondition(commands.rows.count == 3)
  commands.close()
  model.selectFile(model.entries[1].id)
  let zip = PaletteItem.catalog.first { $0.route == .process(.zip) }!
  for source: CommandInput? in [nil, .files(model.activeURLs, origin: .shelf(model.activeEntries))] {
    commands.load(source)
    precondition(!commands.rows.contains { $0.route == .process(.duplicates) })
    commands.execute(zip)
    precondition(model.archiveScreen == .zip && model.groupName == group && model.entries.count == 2)
    precondition(model.activeURLs == [urls[0]] && model.selectionIDs == [model.entries[1].id])
    model.resetArchive()
  }
  commands.load(.files([urls[0]]))
  commands.execute(zip)
  precondition(model.archiveScreen == .zip && model.groupName != group && model.shelfURLs == [urls[0]])
  precondition(model.parked[group]?.entries.count == 2)
  print("PASS · search disambiguates groups and folders, reuses active rows and isolates external inputs")
}

@MainActor
func checkSearchRegression(in screenshots: URL) async throws {
  try await checkSearchNavigation()
  let desktop = Desktop()
  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  desktop.clips = ClipboardController(model: desktop.model, board: board)
  let search = UnifiedSearch()
  do {
    for kind: Kind in [.image, .text, .archive, .movie, .pdf, .other] {
      let options = Action.options(for: [kind])
      precondition(!options.contains(.stats) && !options.contains(.duplicates))
      precondition(Action.options(for: [kind, kind]).contains(.duplicates))
    }
    let folder = Action.options(for: [.folder])
    precondition(folder.contains(.stats) && folder.contains(.duplicates))
    precondition(!Action.options(for: [.pdf]).contains(.pdf))
    for kinds: [Kind] in [[.image], [.image, .pdf], [.pdf, .pdf]] {
      precondition(Action.options(for: kinds).contains(.pdf))
    }
    for smart in [true, false] {
      let (_, items) = PaletteItem.context(.files([URL(fileURLWithPath: "/sample.pdf", isDirectory: false)]),
                                           smart: smart, ai: false)
      let routes = items.map(\.route)
      precondition(routes.contains(.process(.split)) && !routes.contains(.process(.pdf)))
      precondition(!routes.contains(.process(.stats)) && !routes.contains(.process(.duplicates)))
    }
    print("PASS · file actions respect single files, folders and mixed PDF inputs")
  }
  do {
    // Two blocked detector calls and two pending operations exhaust the bound.
    // A fifth attempt must fail without retaining any more private images.
    let blocked = DispatchSemaphore(value: 0)
    weak var pendingMasks: CaptureRedactions?
    for _ in 0..<4 {
      do {
        let masks = try CaptureRedactions.restore([CGRect(x: 0, y: 0, width: 1, height: 1)])
        pendingMasks = masks
        _ = try await CaptureVision.run(timeout: .milliseconds(60)) { _, _ in
          _ = blocked.wait(timeout: .now() + 4)
          return masks.isEmpty
        }
        preconditionFailure("Timeout must discard late results")
      } catch is CaptureVision.Timeout {}
    }
    precondition(pendingMasks == nil, "Queued timeout retained the captured input")
    do {
      _ = try await CaptureVision.run(timeout: .seconds(1)) { _, _ in "unexpected" }
      preconditionFailure("Detector backlog must be bounded")
    } catch is CaptureVision.Busy {}
    let host = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 520))
    func bitmap() -> CGImage {
      CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    }
    let generation = board.changeCount
    var preparations = 0
    weak var composed: CGImage?
    CaptureOCRView.present(in: host, selection: host.bounds, pixels: bitmap(),
                           excluding: .excludeAll, copyBoard: board, prepare: {
      preparations += 1
      let image = bitmap()
      composed = image
      return image
    })
    let dialog = CaptureOCRView.current(in: host)!
    for _ in 0..<200 where dialog.isReading { try await Task.sleep(for: .milliseconds(5)) }
    let retry = dialog.subviews.compactMap { $0 as? NSButton }.first { $0.title == "重新识别" }
    precondition(!dialog.isReading && dialog.recognizedText.isEmpty && retry?.isHidden == false)
    // A retry after a Vision failure must retain the composed pixels, not
    // re-render the canvas or fall back to its unmarked source.
    precondition(preparations == 1 && composed != nil)
    retry?.performClick(nil)
    for _ in 0..<200 where dialog.isReading { try await Task.sleep(for: .milliseconds(5)) }
    precondition(!dialog.isReading && !dialog.isTranslating && dialog.recognizedText.isEmpty)
    precondition(preparations == 1 && composed != nil && board.changeCount == generation)
    print("PASS · repeated busy OCR retries keep the marked frame without recomposing or copying")
    blocked.signal()
    blocked.signal()
    // Completion releases the slots asynchronously on the operation queue.
    var recovered = false
    for _ in 0..<100 {
      do { recovered = try await CaptureVision.run { _, _ in true }; break }
      catch is CaptureVision.Busy { try await Task.sleep(for: .milliseconds(5)) }
    }
    precondition(recovered)
    retry?.performClick(nil)
    precondition(dialog.isReading && !dialog.isTranslating)
    dialog.dismiss()
    precondition(!dialog.isReading && dialog.superview == nil)
    print("PASS · busy OCR exposes a local retry and returns to a cancellable reading state")
    print("PASS · bound Vision backlog when cancelled operations cannot finish")
  }
  do {
    let image = NSImage(size: NSSize(width: 24, height: 16), flipped: false) { rect in
      NSColor.white.setFill()
      rect.fill()
      return true
    }
    let failed = await search.recognize(image) { _, _ in throw CocoaError(.fileReadUnknown) }
    precondition(failed == nil)
    // Simulate Vision stuck in model compilation. Neither timeout nor cancellation
    // should have to wait for perform() to return, or cache its late result.
    let stalled = DispatchSemaphore(value: 0)
    let expired = await search.recognize(image, timeout: .milliseconds(100)) { _, _ in
      _ = stalled.wait(timeout: .now() + 4)
      return [CaptureLine(text: "Expired", box: .zero)]
    }
    stalled.signal()
    precondition(expired == nil)
    let (events, started) = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    let pending = Task {
      defer { started.finish() }
      return await search.recognize(image) { _, _ in
        started.yield()
        started.finish()
        precondition(release.wait(timeout: .now() + 4) == .success, "Cancellation blocked on Vision")
        return [CaptureLine(text: "Cancelled", box: .zero)]
      }
    }
    var iterator = events.makeAsyncIterator()
    guard let _ = await iterator.next() else { preconditionFailure() }
    pending.cancel()
    let cancelled = await pending.value
    release.signal()
    precondition(cancelled == nil)
    // A newly applied mask invalidates a result even when the original
    // operation completes normally and the image retains its identity.
    let changing = NSImage(size: image.size, flipped: false) { rect in
      NSColor.white.setFill()
      rect.fill()
      return true
    }
    let (reads, reading) = AsyncStream<Void>.makeStream()
    let resume = DispatchSemaphore(value: 0)
    let inFlight = Task {
      defer { reading.finish() }
      return await search.recognize(changing) { _, masks in
        precondition(masks.isEmpty)
        reading.yield()
        precondition(resume.wait(timeout: .now() + 4) == .success)
        return [CaptureLine(text: "Stale", box: .zero)]
      }
    }
    for await _ in reads {
      CaptureRedactions.excludeAll.attach(to: changing)
      resume.signal()
      break
    }
    let dropped = await inFlight.value
    precondition(dropped == nil)
    let protected = await search.recognize(changing) { _, masks in
      precondition(!masks.isEmpty)
      return []
    }
    precondition(protected?.text == "")
    print("PASS · masks changed during search prevent stale OCR publication and caching")
    let retried = await search.recognize(image) { _, exclusions in
      precondition(exclusions.isEmpty)
      return [CaptureLine(text: "Retry succeeded", box: .zero)]
    }
    precondition(retried?.text == "Retry succeeded")
    let reused = await search.recognize(image) { _, _ in fatalError("Expected cached OCR") }
    precondition(reused === retried)
    CaptureRedactions.excludeAll.attach(to: image)
    let masked = await search.recognize(image) { _, exclusions in
      precondition(!exclusions.isEmpty)
      return []
    }
    precondition(masked?.text == "" && masked !== retried)
    let empty = await search.recognize(image) { _, _ in fatalError("Empty OCR should be cached") }
    precondition(empty === masked)
    print("PASS · discard late and cancelled results, retry failed search OCR, cache empty successes and invalidate changed redactions")
  }
  try await checkVisionDeadlines()
  do {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("shelf.png")
    try FileManager.default.copyItem(at: screenshots.appendingPathComponent("welcome.png"), to: file)
    let opened = try CaptureRedactions.OCRSource(file, managed: true)
    let initial = try opened.masks()
    precondition(initial.isEmpty)
    try CaptureRedactions.excludeAll.store(on: file)
    precondition((try? opened.masks()) == nil)
    let marked = try CaptureRedactions.OCRSource(file, managed: true)
    let masks = try marked.masks()
    let source = try marked.source()
    let original = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
    let png = try IslandCapture.OCRImageInfo(properties: original, masked: true)
    precondition(png.orientation == .up)
    let pixels = CGImageSourceCreateImageAtIndex(source, 0, nil)!
    precondition(!masks.isEmpty && pixels.width > 0)
    let rotated = folder.appendingPathComponent("rotated.jpg")
    let output = CGImageDestinationCreateWithURL(rotated as CFURL, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(output, pixels, [kCGImagePropertyOrientation: 6] as CFDictionary)
    precondition(CGImageDestinationFinalize(output))
    let jpeg = try CaptureRedactions.OCRSource(rotated, managed: true).source()
    var properties = CGImageSourceCopyPropertiesAtIndex(jpeg, 0, nil) as! [CFString: Any]
    let rotatedInfo = try IslandCapture.OCRImageInfo(properties: properties, masked: false)
    precondition(rotatedInfo.orientation == .right && !rotatedInfo.tiled)
    precondition((try? IslandCapture.OCRImageInfo(properties: properties, masked: true)) == nil)
    properties[kCGImagePropertyPixelWidth] = 1000
    properties[kCGImagePropertyPixelHeight] = 50_000
    let sideways = try IslandCapture.OCRImageInfo(properties: properties, masked: false)
    precondition(!sideways.tiled)
    properties[kCGImagePropertyOrientation] = 1
    let upright = try IslandCapture.OCRImageInfo(properties: properties, masked: true)
    precondition(upright.tiled)
    properties[kCGImagePropertyPixelHeight] = 50_001
    do {
      _ = try IslandCapture.OCRImageInfo(properties: properties, masked: false)
      preconditionFailure("Oversized images must be refused before decoding")
    } catch CocoaError.fileReadTooLarge {}
    print("PASS · preserve EXIF orientation and bound OCR image size before decoding")
    try FileManager.default.removeItem(at: file)
    try FileManager.default.copyItem(at: screenshots.appendingPathComponent("rename.png"), to: file)
    precondition((try? marked.masks()) == nil)
    let link = folder.appendingPathComponent("alias.png")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    precondition((try? CaptureRedactions.OCRSource(link, managed: true)) == nil)
    try CaptureRedactions.excludeAll.store(on: file)
    let linked = try CaptureRedactions.OCRSource(link, managed: false).masks()
    precondition(!linked.isEmpty)
    print("PASS · OCR rejects replaced files and managed symlinks, honors external target masks")
  }
  do {
    let image = NSImage(contentsOf: screenshots.appendingPathComponent("welcome.png"))!
    let masks = try CaptureRedactions.restore([CGRect(x: 0.2, y: 0.3, width: 0.4, height: 0.1)])
    masks.attach(to: image)
    let pins = desktop.model.capture.pictures
    let palette = desktop.commands
    defer { pins.closeAll(); palette.close() }
    precondition(pins.pin(image))
    let pin = pins.windows[0]
    let cold = UnifiedSearch()
    let term = UUID().uuidString
    // Test scope selection separately from the system Vision model's cold start.
    // The shelf tests below also run the real detector on this screenshot.
    let unexpectedRead: UnifiedSearch.Reader = { _, _ in
      preconditionFailure("General searches should not start OCR")
    }
    var hits = [PaletteItem]()
    await cold.find(term, scope: .all, desktop: desktop, using: unexpectedRead) { hits = $0 }
    precondition(hits.isEmpty)
    await cold.find(term, scope: .pins, desktop: desktop, using: { _, exclusions in
      precondition(!exclusions.isEmpty)
      return [CaptureLine(text: term, box: .zero)]
    }) { hits = $0 }
    let route = CommandRoute.local(.pins, pin.searchID.uuidString)
    precondition(hits.map(\.route) == [route] && hits.first?.title == term)
    hits.removeAll()
    await cold.find(term, scope: .all, desktop: desktop, using: unexpectedRead) { hits = $0 }
    precondition(hits.map(\.route) == [route] && hits.first?.title == term)
    print("PASS · general search reuses OCR without starting a read, pin search recognizes new images")
    // A cold Vision model can take longer than the 12-second queue timeout.
    // One explicit request must finish without making the user repeat it.
    precondition(cold.releaseRecognitions() == 1)
    await cold.find(term, scope: .pins, desktop: desktop) { _ in }
    precondition(cold.releaseRecognitions() == 1, "Pin search failed to complete a real OCR request")
    print("PASS · pin search caches real Vision results on the first explicit request")
    search.execute(.pins, key: pin.searchID.uuidString, in: palette, process: true)
    precondition(palette.input?.stageImage(on: board) == true)
    precondition(board.types?.contains(.init("org.nspasteboard.TransientType")) == true)
    let restored = CaptureRedactions.read(from: board.pasteboardItems!.first!)
    precondition(restored.savedBoxes == masks.savedBoxes)
    print("PASS · search forwards pin exclusions to command OCR and keeps the image transient")
  }
  let commands = desktop.commands
  let capture = desktop.model.capture
  func read(_ name: String) async throws -> PaletteItem {
    capture.receive(screenshots.appendingPathComponent(name), model: desktop.model, systemFile: true)
    for _ in 0..<600 where capture.reading { try await Task.sleep(for: .milliseconds(50)) }
    precondition(!capture.reading && !capture.failed && !capture.text.isEmpty)
    var rows = [PaletteItem]()
    await search.find("", scope: .captures, desktop: desktop) { rows = $0 }
    precondition(rows.count == 1)
    return rows[0]
  }
  let old = try await read("welcome.png")
  commands.execute(old)
  let copied = board.string(forType: .string)
  precondition(copied == capture.text)
  desktop.clips.state.history.poll()
  precondition(board.types?.contains(.init("org.nspasteboard.TransientType")) == true)
  precondition(desktop.clips.state.history.items.isEmpty)
  print("PASS · direct OCR copies from the shelf and search stay out of clipboard history")
  let current = try await read("rename.png")
  precondition(old.id != current.id && copied != capture.text)
  for keep in [false, true] {
    commands.feedback = ""
    commands.execute(old, keep: keep)
    precondition(commands.feedback.contains("重新选择") && commands.input == nil)
    precondition(board.string(forType: .string) == copied)
  }
  commands.feedback = ""
  commands.processTextResult(old, task: "润色")
  precondition(commands.feedback.contains("重新选择") && !commands.sending && commands.aiTask == nil)
  commands.execute(current, keep: true)
  precondition(commands.input?.text == capture.text)
  print("PASS · stale screenshot rows cannot copy, load or send replacement OCR results")

  // Exercise the actual subscription, including the case where the previous
  // search had no screenshot matches and the selected item was row zero.
  desktop.panel = IslandPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
  desktop.panel.model = desktop.model
  let term = String(capture.text.split(separator: "\n").max { $0.count < $1.count }!)
  precondition(commands.preparePanel(nil) != nil)
  commands.query = term
  func settled() async throws {
    for _ in 0..<300 where commands.searching {
      try await Task.sleep(for: .milliseconds(25))
    }
    precondition(commands.window != nil && !commands.searching)
  }
  try await settled()
  precondition(commands.rows.contains { $0.id == current.id })
  commands.index = commands.rows.firstIndex { $0.route == .useText }!
  capture.resetOCR()
  try await settled()
  precondition(!commands.rows.contains { $0.id == current.id })
  precondition(commands.rows[commands.index].route == .useText && commands.feedback.isEmpty)
  let replacement = try await read("rename.png")
  try await settled()
  precondition(commands.rows[commands.index].route == .useText && commands.feedback.isEmpty)
  commands.index = commands.rows.firstIndex { $0.id == replacement.id }!
  capture.resetOCR()
  try await settled()
  precondition(commands.index == -1 && commands.feedback.contains("重新选择"))
  commands.close()
  print("PASS · incoming OCR refreshes all results without displacing unrelated selections")

  do {
    let history = desktop.clips.state.history
    let pins = capture.pictures
    defer { commands.close(); pins.closeAll(); history.clear() }
    board.clearContents()
    precondition(board.setString("needle42 clipboard", forType: .string))
    history.poll()
    precondition(history.items.count == 1)
    for number in 1...3 {
      let sample = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { rect in
        NSColor.white.setFill()
        rect.fill()
        return true
      }
      precondition(pins.pin(sample))
      let pin = pins.windows.last!
      pin.orderOut(nil)
      let result = await search.recognize(pin.displayedImage!) { _, _ in
        [CaptureLine(text: "needle42 image \(number)", box: .zero)]
      }
      precondition(result != nil)
    }
    var invalidated = false
    var last = [String]()
    await search.find("needle42", scope: .all, desktop: desktop) { rows in
      last = rows.map(\.title)
      if invalidated {
        precondition(last == ["needle42 image 1"])
      } else if last.contains("needle42 image 3") {
        precondition(last.contains("needle42 clipboard"))
        invalidated = true
        CaptureRedactions.excludeAll.attach(to: pins.windows[2].displayedImage!)
        pins.windows[1].close()
        history.clear()
      }
    }
    precondition(invalidated && last == ["needle42 image 1"])

    // Expiry after the final batch must not leave text in the open palette.
    board.clearContents()
    precondition(board.setString("needle42 expired", forType: .string))
    history.poll()
    precondition(commands.preparePanel(nil) != nil)
    commands.scope = .clips
    commands.query = "needle42"
    try await settled()
    precondition(commands.rows.count == 1)
    commands.index = 0
    let original = history.items[0]
    let stale = commands.rows[0]
    board.clearContents()
    precondition(board.setString("needle42 expired", forType: .string))
    history.poll()
    precondition(history.items.count == 1 && history.items[0].id == original.id)
    precondition(history.items[0].searchRevision != original.searchRevision)
    precondition(commands.rows.isEmpty && commands.index == -1)
    commands.execute(stale, keep: true)
    precondition(commands.input == nil && commands.feedback.contains("已移除"))
    commands.query = "expired"
    try await settled()
    precondition(commands.rows.count == 1 && commands.rows[0].id != stale.id)
    commands.index = 0
    history.clear()
    precondition(commands.rows.isEmpty && commands.index == -1)
    print("PASS · repeat copies invalidate search actions even when the clipboard card ID is reused")
    commands.query = ""
    commands.scope = .pins
    try await settled()
    let selection = CommandRoute.local(.pins, pins.windows.first!.searchID.uuidString)
    let closing = CommandRoute.local(.pins, pins.windows.last!.searchID.uuidString)
    precondition(commands.rows.contains { $0.route == closing })
    commands.index = commands.rows.firstIndex { $0.route == selection }!
    pins.windows.last!.close()
    precondition(!commands.rows.contains { $0.route == closing })
    precondition(commands.rows.indices.contains(commands.index) && commands.rows[commands.index].route == selection)
    print("PASS · search removes expired clipboard, closed pins and re-masked OCR hits across batches")

    let replacement = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tiff")
    defer { try? FileManager.default.removeItem(at: replacement) }
    try pins.windows.last!.displayedImage!.tiffRepresentation!.write(to: replacement)
    let oldPin = commands.rows[commands.index]
    precondition(pins.windows.first!.replaceImage(at: replacement))
    precondition(!commands.rows.contains { $0.route == selection } && commands.index == -1)
    commands.execute(oldPin, keep: true)
    precondition(commands.input == nil && commands.feedback.contains("已移除"))
    print("PASS · replacing a pin invalidates old actions without closing the window")
  }

  // Both representations are unsuitable for sending, for different reasons.
  // The AI action must screen the displayed URL rather than the hidden title.
  let link = NSPasteboardItem()
  let address = "https://example.invalid/page?password=DEMO"
  precondition(link.setString("Confidential" + String(repeating: "x", count: 100_000), forType: .string))
  precondition(link.setString(address, forType: .URL))
  board.clearContents()
  precondition(board.writeObjects([link]))
  desktop.clips.state.history.poll()
  var links = [PaletteItem]()
  await search.find("Confidential", scope: .clips, desktop: desktop) { links = $0 }
  precondition(links.count == 1 && links[0].title == address)
  commands.processTextResult(links[0], task: "润色")
  precondition(commands.feedback.contains("敏感") && !commands.sending)
  commands.execute(links[0], keep: true)
  precondition(commands.input?.text == address)
  print("PASS · clipboard links display, process and screen the same URL for AI")
  checkClipLinkAI(desktop, board: board)
  try await checkLinkExpiry(board: board)

  let api = try CommandAI(address: "https://example.invalid/v1", model: "test")
  let checked = try CommandAI.Input("public")
  let sample = "sk-" + String(repeating: "K", count: 24)
  for secret in [
    #"{"note":"密钥\uDB40\uDD00"# + sample + #""}"#,
    #"{"note":"密钥\uDB40\uDC7F"# + sample + #""}"#,
    #"{"note":"密钥\uDB40\uDC20"# + sample + #""}"#,
    "密钥\u{200b}" + sample, "x\u{200b}" + #"\u0073k-abcdefghijk"#,
    // One invisible separates prose from the credential, another splits
    // the prefix or value. Checking only the two unmodified forms loses it.
    "密钥\u{200b}s\u{200b}k-abcdefghijk",
    #"{"note":"密钥\uDB40\uDD00s\u200bk-synthetic0"}"#,
    "key\u{200b}Bear\u{200b}er synthetic0", "key\u{200b}e\u{200b}yJabc.synthetic0",
    "key\u{200b}ghp_ab\u{200c}cdefgh", "key\u{200b}github_pa\u{2060}t_abcdefgh",
    "key\u{200b}Be\u{200b}arer \u{200b} synthetic0",
    "key\u{200b}%7\u{200b}3k-synthetic0", "key\u{200b}\\u0\u{200b}073k-synthetic0",
    "key\u{200b}\\\u{e0100}u0\u{200b}073k-synthetic0", "key\u{200b}%2\u{200b}57\u{200b}3k-synthetic0",
    "API Key: sample", "Access Token：sample",
    "eyJabc.defghijk", "prefix-eyJabc.defghijk", "x\u{e0100}eyJabc.defghijk",
    "Authorization: Bearer secret_value", "-----BEGIN RSA PRIVATE KEY-----",
    "\u{feff}" + #"{"pa\u0073sword":"DEMO"}"#,
    "\u{feff} \n" + #"[{"child":{"Api\u005fKey":"DEMO"}}]"#,
    #"{"child":"\u0073k-abcdefghijk"}"#,
    "https://example.invalid/?id=%73k%2D" + String(repeating: "K", count: 28),
    "https://example.invalid/?id=%2573k%252D" + String(repeating: "K", count: 28),
    "password: DEMO", #"{"password":"DEMO"}"#, #"{"api_key":"DEMO"}"#,
    #"{"accounts":[{"AccESS_ToKeN":"DEMO"}]}"#, #"[{"nested":{"pa\u0073sword":"DEMO"}}]"#,
    #"{"items":[{"API-Key":"DEMO"}]}"#, #"{"验证码":"DEMO"}"#,
    #"{"db_password":"DEMO"}"#, #"{"smtpPassword":"DEMO"}"#,
    #"{"old_password":"DEMO"}"#, #"{"newPassword":"DEMO"}"#,
    #"{"client_api_key":"DEMO"}"#, #"{"service_access_token":"DEMO"}"#,
    #"{"数据库密码":"DEMO"}"#, #"{"短信验证码":1234}"#,
    #"{"child":[{"db\u005fpassword":"DEMO"}]}"#,
    #"{"key":"{\"smtp\\u0050assword\":\"DEMO\"}"}"#,
    #"{"password\u200b":"DEMO"}"#, #"{"api_key\u200b":"DEMO"}"#,
    #"{"api_key\uDB40\uDC7F":"DEMO"}"#, #"{"password\uDB40\uDD00":"DEMO"}"#,
    #"{"api_\uDB40\uDD00key":"DEMO"}"#,
    #"{"nested":"{\"client_api\\u200d_key\\u2060\":\"DEMO\"}"}"#,
    #"{"pa\u200bssword\ufeff":"DEMO"}"#, #"{"db_password\u202c":"DEMO"}"#,
    #"{"服务密\u200b码\u200e":"DEMO"}"#, "access\u{200c}_token\u{200b}=DEMO",
    "https://example.invalid/?db_password+=DEMO",
    "https://example.invalid/?pass%E2%80%8Bword%E2%80%8B=DEMO",
    #"{"child":"\uD83D\uDE00sk-abcdefghijk"}"#, #"{"child":"\fsk-abcdefghijk"}"#,
    "context:\n\u{feff}" + #"{"pa\u0073sword":"DEMO"}"# + "\nend",
    #"{"hasPassword":false,"db_password":"false"}"#,
    #"{"isApiKey":"true"}"#, #"{"db_password":0}"#,
    "https://example.invalid/?pass%77ord=DEMO",
    "https://example.invalid/?bad=%xx&client%255Fapi%255Fkey=DEMO",
    "https://example.invalid/?%E5%AF%86%E7%A0%81=DEMO",
  ] {
    precondition(PaletteItem.sensitive(secret))
    precondition((try? CommandAI.Input(secret, reusing: checked)) == nil)
    let (_, actions) = PaletteItem.context(.text(secret), smart: false, ai: true)
    precondition(!actions.contains { $0.route == .ai("总结") })
    precondition((try? api.request(text: secret, task: "总结", key: "test")) == nil)
  }
  // Run the same asynchronous preflight used by the screenshot provider.
  for rows in [
    ["验证码", "123456"], ["Verification code", "123456"], ["Password", "private demo"],
    ["短信验证\u{200b}码", "", "123456"], ["OTP", "123456"], ["API_KEY", "sample"],
    ["title", "密码", "sensitive"], ["Password: example"],
    ["key\u{200b}Be\u{200b}arer \u{200b} synthetic0"],
    ["key\u{200b}%7\u{200b}3k-synthetic0"], ["key\u{200b}\\u0\u{200b}073k-synthetic0"],
    ["验证码123456"], ["验证码１２３４５６"], ["Verification code 123456"], ["验 证 码：123456"],
    ["Verification", "Code", "123456"], ["API", "Key", "sample"],
    ["Password * : sample"], ["OTP Code (6 digits) 123456"],
    ["API Key", "123456"], ["API Ke", "123456"], ["Access token", "123456"], ["OTP Code", "123456"],
    ["Verification Code (OTP)", "123456"], ["验证码（6位）", "123456"],
    ["Password *", "123456"], ["API\u{00a0}Key＊", "sample"],
    ["验 证 码（6位）*", "", "123456"], ["Verifica\u{200b}tion Code (OTP)", "123456"],
    [#"{"note":"密钥\uDB40\uDD00"# + sample + #""}"#],
    [String(repeating: "a", count: 99_997)], [String(repeating: "\"", count: 50_000)],
  ] {
    let blocked = try? await CommandAI.captureInput(rows)
    precondition(blocked == nil)
  }
  let ordinary = [
    "Report", "123456", "地区", "1234", "task-assignment", "👩‍🔬",
    "task%7\u{200b}3k-synthetic0", "Price list 123456", "OTP report 123456", "task-synthetic0", "ta\u{200b}sk-short",
  ]
  let accepted = try await CommandAI.captureInput(ordinary)
  let decoded = try JSONDecoder().decode([String].self, from: Data(accepted.text.utf8))
  precondition(decoded == ordinary)
  let atLimit = try await CommandAI.captureInput([String(repeating: "a", count: 99_996)])
  precondition(atLimit.text.utf8.count == CommandAI.Input.byteLimit)
  // A dot with too little trailing data used to rescan this same header
  // thousands of times. A complete suffix must still trigger the detector.
  let manyPrefixes = String(repeating: "eyJ-\u{200b}", count: 10_000)
  precondition(!PaletteItem.sensitive(manyPrefixes + ".short"))
  precondition(PaletteItem.sensitive(manyPrefixes + ".abcdefgh"))
  precondition(!PaletteItem.sensitive(String(repeating: "a\u{200b}", count: 24_990)))
  print("PASS · split OCR labels, invisible credential boundaries, encoded size and dense input")

  let publicText = #"{"description":"password","items":[{"name":"API key","count":1}]}"#
  precondition(!PaletteItem.sensitive(publicText))
  precondition(!PaletteItem.sensitive("https://example.invalid/a%20normal%20link"))
  _ = try api.request(text: publicText, task: "总结", key: "test")
  let metadata = #"{"hasPassword":false,"requires_password":false,"isApiKey":false,"nested":[{"token":"none"}]}"#
  precondition(!PaletteItem.sensitive(metadata))
  _ = try api.request(text: metadata, task: "总结", key: "test")
  let flags = #"{"items":[{"has\u0050assword": true,"需要验证码": false,"isAccessToken":true}]}"#
  precondition(!PaletteItem.sensitive(flags))
  _ = try api.request(text: flags, task: "总结", key: "test")
  _ = try await CommandAI.captureInput([publicText, metadata, flags, "Order number (6 digits)", "123456"])
  let harmless = "{\"hasPassword\u{200b}\":false,\"note\":\"👩‍🔬\"}"
  let original = try CommandAI.Input(harmless)
  precondition(original.text.utf8.elementsEqual(harmless.utf8))
  let array = "[" + String(repeating: "1,", count: 49_998) + "1]"
  precondition(!PaletteItem.sensitive(array))
  precondition(PaletteItem.sensitive(" 123456 \n"))
  print("PASS · nested and escaped JSON credentials are blocked before AI request construction")

  let domain = "islet.test.ai." + UUID().uuidString
  let defaults = UserDefaults(suiteName: domain)!
  defer { defaults.removePersistentDomain(forName: domain) }
  let config = try JSONEncoder().encode(api)
  defaults.set(config, forKey: CommandAI.preference)
  for reason in ["stop", nil, "length", "content_filter", "tool_calls"] {
    var choice: [String: Any] = ["message": ["content": "answer"]]
    if let reason { choice["finish_reason"] = reason }
    let data = try JSONSerialization.data(withJSONObject: ["choices": [choice]])
    if reason == "stop" || reason == nil {
      precondition((try? api.answer(data, status: 200, defaults: defaults)) == "answer")
    } else {
      precondition((try? api.answer(data, status: 200, defaults: defaults)) == nil)
    }
    precondition(defaults.data(forKey: CommandAI.verifiedKey) == config)
  }
  precondition((try? api.answer(Data(), status: 401, defaults: defaults)) == nil)
  precondition(defaults.data(forKey: CommandAI.verifiedKey) == nil)
  let filtered = Data(#"{"choices":[{"finish_reason":"content_filter"}]}"#.utf8)
  precondition((try? api.answer(filtered, status: 200, defaults: defaults)) == nil)
  precondition(defaults.data(forKey: CommandAI.verifiedKey) == nil)
  print("PASS · filtered and incomplete replies preserve verification, invalid credentials clear it")
  print("PASS · complete and legacy replies accepted, truncated and filtered Chat replies rejected")

  for terminal in ["done", "failed", "resume"] {
    let live = IslandLive()
    func report(_ kind: String, session: String) {
      live.receive(Notification(name: IslandLive.event, object: "ai|claude|\(kind)|\(session)|0|"))
    }
    let first = "1234567890abcdef", second = "fedcba0987654321"
    report("approval", session: first)
    precondition(live.active && live.attention != nil)
    live.acceptEvent = { _ in false }
    report("input", session: second)
    report(terminal, session: second)
    precondition(live.rows.count == 1 && live.attention != nil)
    report(terminal, session: first)
    precondition(!live.active && live.attention == nil && live.recent.isEmpty)
  }
  print("PASS · disabled AI events clear only the pending session without creating a reminder")
}
