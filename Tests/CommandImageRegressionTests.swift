import AppKit
import Combine

@MainActor
func checkCommandImages(in scratch: URL) async throws {
  let root = scratch.appendingPathComponent("command-images-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  let context = CGContext(data: nil, width: 288, height: 110, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
  let hidden = CaptureLine(text: "masked", box: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1))
  let visible = CaptureLine(text: "visible", box: CGRect(x: 0.1, y: 0.8, width: 0.3, height: 0.1))
  let masks = try CaptureRedactions.restore([hidden.box])
  let ocr = PaletteItem.catalog.first { $0.route == .ocr }!
  let search = UnifiedSearch()
  func makeDesktop() -> Desktop {
    let desktop = Desktop()
    desktop.clips = ClipboardController(model: desktop.model, board: board)
    desktop.model.scratch = root.appendingPathComponent("shelf", isDirectory: true)
    desktop.model.capture.recognitionOptions.detect = { _ in [hidden, visible] }
    return desktop
  }
  func wait(_ predicate: () -> Bool, line: UInt = #line) async throws {
    let limit = ContinuousClock.now + .seconds(5)
    while !predicate(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
    precondition(predicate(), "Command source did not settle", line: line)
  }
  func run(_ palette: CommandPalette, item: PaletteItem? = nil) async throws {
    palette.execute(item ?? ocr)
    await palette.fileAction?.value
    try await wait { !palette.model.capture.reading }
  }
  func add(_ url: URL, to model: Model) async throws {
    try png.write(to: url, options: .atomic)
    try masks.store(on: url)
    model.capture.receive(url, model: model, systemFile: true)
    try await wait { !model.capture.reading }
    precondition(model.capture.text == "visible")
  }

  for route in ["active", "parked", "suggestions", "afterPreview", "maskChanged"] {
    let desktop = makeDesktop(), url = root.appendingPathComponent("\(route).png")
    let model = desktop.model, palette = desktop.commands
    try await add(url, to: model)
    let entry = model.entries[0]
    let identity = entry.imageSource
    var results = [PaletteItem]()
    await search.find("png", scope: .files, desktop: desktop) { results = $0 }
    precondition(results.count == 1)
    if route == "parked" { model.switchGroup("Other") }
    if route == "maskChanged" {
      try CaptureRedactions.excludeAll.store(on: url)
    } else if route != "afterPreview" {
      try png.write(to: url, options: .atomic)
    }
    if route == "suggestions" {
      palette.load(.files(model.shelfURLs, origin: .shelf(model.entries)))
    } else { palette.execute(results[0], keep: true) }
    await palette.previewTask?.value
    precondition((palette.thumbnail != nil) == (route == "afterPreview"))
    if route == "afterPreview" { try png.write(to: url, options: .atomic) }
    let token = model.capture.textID
    try await run(palette)
    precondition(palette.input != nil && palette.thumbnail == nil && palette.feedback.contains("原图"))
    precondition(model.capture.textID == token && !model.capture.text.contains("masked"))
    precondition(entry.imageSource == identity)
    palette.close()
    if route == "active" {
      model.add([url])
      precondition(model.entries[0].id == entry.id && model.entries[0] !== entry)
      palette.execute(results[0], keep: true)
      precondition(palette.input == nil && palette.feedback.contains("移除"))
      palette.load(.files([url], origin: .shelf(model.entries)))
      try await run(palette)
      precondition(model.capture.text.contains("masked"))
    }
  }
  print("PASS · commands reject stale search and suggestion images before and after thumbnail decoding")

  do {
    let desktop = makeDesktop(), palette = desktop.commands, model = desktop.model
    let current = root.appendingPathComponent("selected", isDirectory: true)
    let other = root.appendingPathComponent("other", isDirectory: true)
    let fm = FileManager.default
    for directory in [current, other] {
      try fm.createDirectory(at: directory, withIntermediateDirectories: false)
      try png.write(to: directory.appendingPathComponent("item.png"))
    }
    let url = current.appendingPathComponent("item.png")
    try masks.store(on: url)
    board.clearContents()
    precondition(board.writeObjects([url as NSURL]))
    let input = CommandInput.read(board)!
    // None of the image file's own timestamps change when its parent moves.
    try fm.moveItem(at: current, to: root.appendingPathComponent("old"))
    try fm.moveItem(at: other, to: current)
    try Data().write(to: current.appendingPathComponent("sibling"))
    palette.load(input)
    await palette.previewTask?.value
    precondition(palette.thumbnail == nil)
    try await run(palette)
    precondition(model.entries.isEmpty && palette.feedback.contains("原图"))
    palette.load(CommandInput.read(board)!)
    await palette.previewTask?.value
    precondition(palette.thumbnail != nil)
    palette.query = "OCR"
    palette.execute(ocr)
    let pending = palette.fileAction
    precondition(pending != nil)
    palette.back()
    await pending?.value
    precondition(model.entries.isEmpty && !model.capture.reading && palette.fileAction == nil)
    precondition(palette.input != nil && palette.feedback.isEmpty)
    for code: UInt16 in [9, 125] {
      board.clearContents()
      palette.execute(ocr)
      let changed = palette.fileAction
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: code == 9 ? .command : [],
        timestamp: 0, windowNumber: 0, context: nil, characters: code == 9 ? "v" : "",
        charactersIgnoringModifiers: code == 9 ? "v" : "", isARepeat: false, keyCode: code)!
      precondition(changed != nil && palette.handle(event))
      await changed?.value
      precondition(model.entries.isEmpty && !model.capture.reading && palette.fileAction == nil)
    }
    print("PASS · commands reject a directory swap and cancel pending actions on Esc, paste or navigation")
  }

  do {
    let desktop = makeDesktop(), palette = desktop.commands, model = desktop.model
    let url = root.appendingPathComponent("implicit.png")
    try png.write(to: url)
    try masks.store(on: url)
    model.add([url])
    let entry = model.entries[0]
    precondition(entry.imageSource == nil)
    palette.load(.files([url], origin: .shelf([entry])))
    await palette.previewTask?.value
    precondition(entry.imageSource != nil && palette.thumbnail != nil)
    palette.load(nil)
    palette.execute(ocr)
    let pending = palette.fileAction
    model.switchGroup("Changed")
    await pending?.value
    precondition(pending != nil && model.entries.isEmpty && palette.feedback.contains("重新选择"))
    model.switchGroup(model.parked.first { $0.value.entries.first === entry }!.key)
    try await run(palette)
    precondition(model.capture.text == "visible" && model.entries.first === entry)
    let token = model.capture.textID
    try png.write(to: url, options: .atomic)
    try await run(palette)
    precondition(model.capture.textID == token && palette.feedback.contains("原图"))
    print("PASS · implicit commands bind the same live shelf batch across asynchronous checks")
  }

  do {
    let desktop = makeDesktop(), model = desktop.model, palette = desktop.commands
    let collect = PaletteItem(.collect, "添加到暂存区", "tray.and.arrow.down")
    for replace in [false, true] {
      let url = root.appendingPathComponent(replace ? "changed-before-preview.png" : "same-before-preview.png")
      try png.write(to: url)
      try masks.store(on: url)
      model.add([url])
      let row = model.entries.last!
      precondition(row.imageSource == nil)
      if replace { try png.write(to: url, options: .atomic) }
      board.clearContents()
      precondition(board.writeObjects([url as NSURL]))
      palette.load(CommandInput.read(board)!)
      try await run(palette, item: collect)
      if replace {
        precondition(palette.feedback.contains("分组") && model.entries.last === row && row.imageSource == nil)
      } else {
        let original = try CaptureRedactions.OCRSource(url, managed: false).identity()
        precondition(palette.input == nil && model.entries.count == 1 && model.entries[0].imageSource == original)
      }
    }
    print("PASS · unpreviewed duplicate collection accepts the original and rejects a replacement")
  }

  do {
    let desktop = makeDesktop(), url = root.appendingPathComponent("both.png")
    let model = desktop.model, palette = desktop.commands
    try await add(url, to: model)
    let group = model.groupName, older = model.entries[0], oldIdentity = older.imageSource
    model.switchGroup("New")
    try await add(url, to: model)
    let newer = model.entries[0]
    model.switchGroup(group)
    precondition(model.entries[0] === older && oldIdentity != newer.imageSource)
    search.execute(.files, key: newer.searchRevision.uuidString, in: palette, process: true)
    await palette.previewTask?.value
    precondition(palette.thumbnail != nil)
    try await run(palette, item: .init(.collect, "添加到暂存区", "tray.and.arrow.down"))
    precondition(palette.feedback.contains("分组") && model.entries[0] === older)
    try await run(palette)
    precondition(model.capture.text == "visible" && model.groupName != group)
    precondition(model.entries[0].imageSource == newer.imageSource)
    precondition(model.parked[group]?.entries.first === older && older.imageSource == oldIdentity)
    precondition(model.parked["New"]?.entries.first === newer)
    print("PASS · processing a same-path image from another group cannot overwrite the active source")
  }

  do {
    let desktop = makeDesktop(), url = root.appendingPathComponent("history.png")
    let model = desktop.model, palette = desktop.commands, history = desktop.clips.state.history
    func copy() async throws -> ClipItem {
      board.clearContents()
      precondition(board.writeObjects([url as NSURL]))
      history.poll()
      try await wait { history.items.first?.canPreview == true }
      return history.items[0]
    }
    try png.write(to: url)
    try masks.store(on: url)
    let card = try await copy()
    history.releaseThumbnails()
    try png.write(to: url, options: .atomic)
    let before = board.changeCount
    search.execute(.clips, key: card.searchRevision.uuidString, in: palette, process: false)
    await palette.fileAction?.value
    precondition(board.changeCount == before && palette.feedback.contains("原图"))
    search.execute(.clips, key: card.searchRevision.uuidString, in: palette, process: true)
    await palette.previewTask?.value
    precondition(palette.thumbnail == nil)
    try await run(palette)
    precondition(model.entries.isEmpty && palette.feedback.contains("原图"))
    let replaced = try await copy()
    precondition(card.id == replaced.id && card.searchRevision != replaced.searchRevision)
    try await run(palette)
    precondition(model.entries.isEmpty && palette.feedback.contains("重新选择"))
    palette.load(nil)
    let key = replaced.searchRevision.uuidString
    search.execute(.clips, key: key, in: palette, process: false)
    let changing = palette.fileAction
    board.clearContents()
    precondition(board.setString("Newer copy", forType: .string))
    await changing?.value
    precondition(changing != nil && palette.feedback.contains("重新选择"))
    precondition(board.string(forType: .string) == "Newer copy")
    search.execute(.clips, key: key, in: palette, process: false)
    let typing = palette.fileAction
    palette.query = "New search"
    await typing?.value
    precondition(typing != nil && palette.fileAction == nil && board.string(forType: .string) == "Newer copy")
    for useData in [false, true] {
      board.clearContents()
      precondition(board.setString("Original", forType: .string))
      history.poll()
      let current = board.changeCount
      search.execute(.clips, key: key, in: palette, process: false)
      let pending = palette.fileAction
      let next = useData ? "New data" : "New text"
      if useData {
        precondition(board.setData(Data(next.utf8), forType: .string))
      } else {
        precondition(board.setString(next, forType: .string))
      }
      precondition(pending != nil && current == board.changeCount)
      await pending?.value
      precondition(board.changeCount == current && board.string(forType: .string) == next)
      precondition(palette.feedback.contains("重新选择"))
    }
    board.clearContents()
    precondition(board.setString("Unchanged", forType: .string))
    history.poll()
    precondition(history.pendingWrite().isObserved)
    // The two-process tests exercise the receipt directly. Also verify that
    // both production copy paths actually wait before replacing a known copy.
    let started = ContinuousClock.now
    search.execute(.clips, key: key, in: palette, process: false)
    await palette.fileAction?.value
    precondition(started.duration(to: .now) >= .milliseconds(16))
    precondition(PasteboardFiles.read(board, matching: [url]) == [url])
    print("PASS · search checks image copies before writing and preserves newer clipboard data or searches")
    palette.load(CommandInput(replaced))
    await palette.previewTask?.value
    precondition(palette.thumbnail != nil)
    let generation = board.changeCount
    palette.execute(ocr)
    let old = palette.fileAction
    precondition(old != nil)
    palette.load(.text("new input"))
    await old?.value
    precondition(model.entries.isEmpty && palette.input?.text == "new input" && board.changeCount == generation)
    palette.load(CommandInput(replaced))
    try await run(palette)
    precondition(model.capture.text.contains("masked") && board.changeCount == generation)
    print("PASS · history commands retain file identity through cleanup, recopy and input cancellation")
  }

  for bound in [false, true] {
    let desktop = makeDesktop(), model = desktop.model, palette = desktop.commands
    let url = root.appendingPathComponent(bound ? "bound.png" : "unbound.png")
    try png.write(to: url)
    model.add([url])
    let entry = model.entries[0], input = CommandInput.files([url], origin: .shelf([entry]))
    if bound {
      palette.load(input)
      await palette.previewTask?.value
      precondition(entry.imageSource != nil && palette.thumbnail != nil)
    }
    let identity = entry.imageSource
    try png.write(to: url, options: .atomic)
    // A metadata-only check leaves the replacement's access time alone.
    // This detects a read even if the resulting thumbnail was discarded.
    var info = stat()
    precondition(lstat(url.path, &info) == 0)
    let marker = timespec(tv_sec: 1_000_000_000, tv_nsec: 0)
    var times = [marker, info.st_mtimespec]
    precondition(utimensat(AT_FDCWD, url.path, &times, 0) == 0)
    palette.load(input)
    await palette.previewTask?.value
    precondition(lstat(url.path, &info) == 0 && info.st_atimespec.tv_sec == marker.tv_sec)
    precondition(palette.thumbnail == nil && entry.imageSource == identity)
    palette.close()
  }
  print("PASS · command thumbnails reject replaced shelf files before reading pixels")

  do {
    let desktop = makeDesktop(), model = desktop.model, palette = desktop.commands
    let clips = desktop.clips, history = clips.state.history
    defer { clips.stop() }
    let url = root.appendingPathComponent("target.png")
    try png.write(to: url)
    board.clearContents()
    precondition(board.writeObjects([url as NSURL]))
    history.poll()
    try await wait { history.items.first?.canPreview == true }
    let card = history.items[0], group = model.groupName
    model.add([url])
    let inputs: [CommandInput] = [.files([url], origin: .shelf(model.entries)), .files([url]), CommandInput(card)]
    for input in inputs {
      palette.load(input)
      await palette.previewTask?.value
      precondition(palette.thumbnail != nil)
      palette.execute(.init(.collect, "添加到暂存区", "tray.and.arrow.down"))
      let action = palette.fileAction
      model.switchGroup("Other")
      await action?.value
      precondition(action != nil && model.empty && palette.input != nil && palette.feedback.contains("重新选择"))
      model.switchGroup(group)
    }
    palette.close()

    // A plain copy has no shelf destination, so switching groups is harmless.
    let before = board.changeCount
    palette.copyHistoryItem(card)
    let copying = palette.fileAction
    model.switchGroup("Other")
    await copying?.value
    precondition(copying != nil && board.changeCount != before && model.empty)
    clips.toggle()
    board.clearContents()
    precondition(board.setString("Before strip write", forType: .string))
    history.poll()
    precondition(history.pendingWrite().isObserved)
    let previous = board.changeCount
    let started = ContinuousClock.now
    var finished: ContinuousClock.Instant?
    let subscription = clips.state.$feedback.dropFirst().sink { feedback in
      if feedback != ClipState.checkingImages && finished == nil { finished = .now }
    }
    clips.state.commit([card], false, true)
    model.switchGroup(group)
    try await wait { clips.state.feedback != ClipState.checkingImages }
    subscription.cancel()
    precondition(finished.map { started.duration(to: $0) >= .milliseconds(16) } == true)
    precondition(!clips.isVisible && board.changeCount != previous && PasteboardFiles.read(board, matching: [url]) == [url])
    print("PASS · both search and strip wait for propagation before writing an observed clipboard")
    print("PASS · switching groups cancels pending file commands but preserves clipboard-only copies")
  }

  do {
    let desktop = makeDesktop(), model = desktop.model, palette = desktop.commands
    let url = root.appendingPathComponent("shared.png")
    try await add(url, to: model)
    let group = model.groupName, active = model.entries[0]
    model.switchGroup("Shared")
    model.add([url])
    let parked = model.entries[0]
    model.switchGroup(group)
    let input = CommandInput.files([url], origin: .shelf([parked]))
    palette.load(input)
    await palette.previewTask?.value
    precondition(active.imageSource != nil && active.imageSource == parked.imageSource)
    try await run(palette, item: .init(.collect, "添加到暂存区", "tray.and.arrow.down"))
    precondition(palette.input == nil && model.groupName == group && model.entries.count == 1 && model.entries[0] === active)
    palette.load(input)
    try await run(palette)
    precondition(model.groupName != group && model.groupName != "Shared" && model.capture.text == "visible")
    precondition(model.parked[group]?.entries.first === active && model.parked["Shared"]?.entries.first === parked)
    print("PASS · equal image versions deduplicate across groups only for collection")
  }

  do {
    let first = root.appendingPathComponent("early.png"), second = root.appendingPathComponent("late.png")
    let link = root.appendingPathComponent("link.png")
    try png.write(to: first)
    try png.write(to: second)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
    let alias = Entry(link)
    alias.imageSource = try CaptureRedactions.OCRSource(link, managed: false).identity()
    let paste = CommandImageSource.images([first, second], origin: .selection(Date()), scratch: scratch)
    let shelf = CommandImageSource.images([link, second], origin: .shelf([alias, Entry(second)]), scratch: scratch)
    // Change the early file between passes without racing a timer or relying
    // on the speed of a particular disk. Explicit shelf links remain valid.
    let pasted = try await CommandImageSource.validate(paste, rendered: nil)
    let linked = try await CommandImageSource.validate(shelf, rendered: nil)
    try png.write(to: first, options: .atomic)
    for (images, checked) in [(paste, pasted), (shelf, linked)] {
      precondition(checked.count == 2)
      do {
        try await Task.detached {
          try CommandImageSource.recheck(images, checked: checked, batch: .init())
        }.value
        preconditionFailure("Changed batch passed its final check")
      } catch is CaptureRedactions.OCRSource.Changed {}
    }
    print("PASS · a final metadata pass rejects changes made during a batch")
  }
}
