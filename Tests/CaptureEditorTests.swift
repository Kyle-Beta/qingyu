import AppKit

private final class TestPanel: NSPanel {
  override var canBecomeKey: Bool { true }

  func showForInput() {
    alphaValue = 0
    ignoresMouseEvents = true
    order(.below, relativeTo: 0)
    precondition(isVisible)
  }
}

@main
struct CaptureEditorTests {
  @MainActor private static func checkCaptureDisplays() {
    let screen = NSScreen.main!.frame
    let left = CGRect(x: screen.minX + 20, y: screen.minY + 20, width: 120, height: 100)
    let right = left.offsetBy(dx: 180, dy: 0)
    func panel(_ frame: CGRect) -> EditorPanel {
      let p = EditorPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
      p.setFrame(frame, display: false)
      p.alphaValue = 0
      p.ignoresMouseEvents = true
      p.contentView = NSView(frame: CGRect(origin: .zero, size: frame.size))
      return p
    }
    let a = panel(left), b = panel(right), router = CaptureDisplayRouter()
    let panels = [a, b]
    defer { router.stop(); panels.forEach { $0.orderOut(nil) } }
    var prepared = false
    router.start(panels: { [a] in [a] }, canSwitch: { _ in true }, prepare: { panel, _ in
      precondition(panel === a && !panel.isVisible, "Set the initial highlight before ordering the panel")
      prepared = true
    })
    precondition(prepared && a.isVisible && a.animationBehavior == .none)
    print("PASS · screenshot overlay prepares its first frame before presentation without transitions")
    let lp = CGPoint(x: left.midX, y: left.midY), rp = CGPoint(x: right.midX, y: right.midY)
    precondition(CaptureDisplayRouter.choose(panels, current: nil, at: lp, canSwitch: true, pressed: 0) === a)
    router.show(a, among: panels)
    precondition(a.isVisible && !b.isVisible && router.active === a)
    precondition(CaptureDisplayRouter.choose(panels, current: a, at: rp, canSwitch: true, pressed: 0) === b)
    precondition(CaptureDisplayRouter.choose(panels, current: a, at: rp, canSwitch: false, pressed: 0) === a)
    precondition(CaptureDisplayRouter.choose(panels, current: a, at: rp, canSwitch: true, pressed: 1) === a)
    router.show(b, among: panels)
    precondition(!a.isVisible && b.isVisible && router.active === b)
    // Returning from scroll capture or save must likewise re-show only its source.
    panels.forEach { $0.orderOut(nil) }
    router.show(b, among: panels)
    precondition(!a.isVisible && b.isVisible)
    let canvas = CaptureCanvas(frame: CGRect(origin: .zero, size: right.size))
    b.contentView = canvas
    var escaped = 0
    canvas.complete = { result in
      guard case .cancel = result else { fatalError("Escape exported an image") }
      escaped += 1
    }
    router.show(b, among: panels)
    let input = NSTextField(frame: CGRect(x: 4, y: 4, width: 60, height: 24))
    canvas.addSubview(input)
    _ = b.makeFirstResponder(input)
    let inputResponder = b.firstResponder
    if b.isKeyWindow {
      router.show(b, among: panels)
      precondition(b.firstResponder === inputResponder, "An active overlay must keep its text input")
    }
    b.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
      timestamp: 0, windowNumber: b.windowNumber, context: nil, characters: "\u{1b}",
      charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!)
    precondition(escaped == 1, "An overlay window must handle Escape before a child control")
    print("PASS · advanced overlay window routes Escape from a focused child before any export")
    router.stop()
    precondition(router.active == nil)
    print("PASS · two overlay windows: target-only visibility, pointer switching, drag and selection locking")
  }

  @MainActor private static func checkScrollViewports() {
    let point = CGPoint(x: 520, y: 350)
    let outer = CGRect(x: 0, y: 0, width: 1080, height: 700)
    let inner = CGRect(x: 240, y: 52, width: 640, height: 584)
    for enabled in [false, true] {
      var viewport = ScrollViewport(at: point)
      viewport.include(inner, scrollable: enabled)
      viewport.include(outer, scrollable: true)
      precondition(viewport.frame == outer)
      precondition(viewport.nested == (enabled ? [inner] : []))
      let hit = ScrollHit(frame: outer, nested: viewport.nested)
      let candidates = hit.candidates(in: outer, preferred: point)
      precondition(!candidates.isEmpty)
      if enabled {
        precondition(candidates.allSatisfy { !inner.insetBy(dx: -3, dy: -3).contains($0) })
        precondition(hit.target(in: outer, preferred: point) == nil)
        var verified = hit
        verified.verifiedPoint = candidates.first
        precondition(verified.target(in: outer, preferred: point) == candidates.first)
        precondition(verified.target(in: inner, preferred: point) == nil)
      } else {
        precondition(hit.target(in: outer, preferred: point) == point)
      }
    }
    var clipped = ScrollViewport(at: point)
    clipped.include(inner.offsetBy(dx: 0, dy: -180), scrollable: true)
    clipped.include(outer, scrollable: true)
    precondition(clipped.frame == outer)
    var oversizedChild = ScrollViewport(at: point)
    oversizedChild.include(CGRect(x: 240, y: -2000, width: 640, height: 4000), scrollable: true)
    oversizedChild.include(outer, scrollable: true)
    precondition(oversizedChild.frame == outer && oversizedChild.nested == [CGRect(x: 240, y: 0, width: 640, height: 700)])
    var three = ScrollViewport(at: point)
    let middle = CGRect(x: 150, y: 30, width: 850, height: 640)
    three.include(inner, scrollable: true)
    three.include(middle, scrollable: true)
    three.include(outer, scrollable: true)
    three.include(CGRect(x: -50, y: -50, width: 1180, height: 800), scrollable: false)
    precondition(three.frame == outer && three.nested == [inner, middle])
    three.pane = inner
    three.web = outer
    precondition(three.frame == outer, "Inner landmark cannot reselect the grid")
    let covered = ScrollHit(frame: outer, nested: [outer])
    precondition(covered.candidates(in: outer, preferred: point).isEmpty)
    for offset: CGFloat in [0, 137] {
      var page = ScrollViewport(at: point)
      page.include(outer, scrollable: true)
      page.web = CGRect(x: 0, y: 700 - 6422 + offset, width: 1063, height: 6422)
      page.pane = CGRect(x: 240, y: 636 - 6306 + offset, width: 823, height: 6306)
      page.header = CGRect(x: 0, y: 636, width: 1063, height: 64)
      page.footer = CGRect(x: 0, y: 0, width: 1063, height: 52)
      precondition(page.frame == CGRect(x: 240, y: 52, width: 823, height: 584))
      page.pane = inner
      precondition(page.frame == inner)
      page.pane = CGRect(x: 0, y: 52, width: 240, height: 584)
      precondition(page.frame?.contains(point) == true)
      page.pane = nil
      page.sidebars = [
        CGRect(x: 0, y: 52, width: 240, height: 584),
        CGRect(x: 880, y: 52, width: 183, height: 584),
      ]
      precondition(page.frame == inner)
    }
    precondition(ScrollSession.targetPoint(point, in: inner) == point)
    precondition(ScrollSession.targetPoint(.zero, in: inner) == CGPoint(x: inner.midX, y: inner.midY))
    print("PASS · nested scroll views, visible web landmarks and corrected scroll target")
  }

  @MainActor private static func checkPinnedFileIdentity() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }
    let link = folder.appendingPathComponent("alias.png")
    let files = ["black.png", "red.png"].map { folder.appendingPathComponent($0) }
    for (i, url) in files.enumerated() {
      let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      ctx.setFillColor(red: CGFloat(i), green: 0, blue: 0, alpha: 1)
      ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
      try NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!.write(to: url)
    }
    try CaptureRedactions.excludeAll.store(on: files[0])
    try fm.createSymbolicLink(at: link, withDestinationURL: files[0])
    let opened = try CaptureRedactions.OCRSource(link, managed: false)
    try fm.removeItem(at: link)
    try fm.createSymbolicLink(at: link, withDestinationURL: files[1])
    let original = opened.displayImage()!
    precondition((try? opened.masks()) == nil)
    try fm.removeItem(at: link)
    try fm.createSymbolicLink(at: link, withDestinationURL: files[0])
    let masks = try opened.masks()
    precondition(!masks.isEmpty)

    // Release each descriptor before loading the next pin. Inspect pixels
    // only after the descriptor numbers can be reused and paths are gone.
    var images = [original]
    for i in 1...6 {
      try autoreleasepool {
        let next = try CaptureRedactions.OCRSource(files[i % 2], managed: false)
        images.append(next.displayImage()!)
      }
    }
    for url in files { try fm.removeItem(at: url) }
    for (i, image) in images.enumerated() {
      let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
      let red = NSBitmapImageRep(cgImage: cg).colorAt(x: 0, y: 0)!.usingColorSpace(.sRGB)!.redComponent
      precondition(abs(red - CGFloat(i % 2)) < 0.1)
    }
    print("PASS · pinned file symlink swaps and descriptor reuse")
  }

  @MainActor private static func checkFilePin(_ image: NSImage) throws {
    try checkPinnedFileIdentity()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let source = folder.appendingPathComponent("shelf.png")
    let plain = folder.appendingPathComponent("plain.png")
    let link = folder.appendingPathComponent("alias.png")
    let session = folder.appendingPathComponent("session")
    let png = NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
    try png.write(to: source)
    try png.write(to: plain)
    try CaptureRedactions.of(image).store(on: source)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)

    let pins = PinnedPictures(sessionDirectory: session)
    defer { pins.closeAll() }
    precondition(board.writeObjects([source as NSURL]))
    precondition(pins.pinClipboard(board))
    let pin = pins.windows[0]
    func recognized(_ picture: NSImage) -> [String] {
      let cg = picture.cgImage(forProposedRect: nil, context: nil, hints: nil)!
      return try! CaptureLine.read(cg, excluding: .of(picture)).map { $0.text.lowercased() }
    }
    precondition(recognized(pin.displayedImage!) == ["public notice"])
    let copyBoard = NSPasteboard.withUniqueName()
    defer { copyBoard.releaseGlobally() }
    precondition(pin.copyImage(to: copyBoard))
    precondition(recognized(PinnedPictures.clipboardImage(copyBoard)!) == ["public notice"])
    precondition(copyBoard.setData(Data("corrupt".utf8), forType: CaptureRedactions.pasteboardType))
    precondition(recognized(PinnedPictures.clipboardImage(copyBoard)!).isEmpty)
    precondition(board.setData(png, forType: .png))
    precondition(!CaptureRedactions.of(PinnedPictures.clipboardImage(board)).isEmpty)
    precondition(pin.replaceImage(at: plain))
    precondition(CaptureRedactions.of(pin.displayedImage).isEmpty)
    precondition(pin.copyImage(to: copyBoard))
    precondition(copyBoard.types?.contains(CaptureRedactions.pasteboardType) == false)
    precondition(CaptureRedactions.of(PinnedPictures.clipboardImage(copyBoard)).isEmpty)
    precondition(pin.replaceImage(at: link))
    precondition(!CaptureRedactions.of(pin.displayedImage).isEmpty)
    pins.saveSession()
    pins.closeAll()
    try FileManager.default.removeItem(at: source)
    pins.restoreSession()
    precondition(recognized(pins.windows[0].displayedImage!) == ["public notice"])

    try png.write(to: source)
    let invalid = Data("corrupt".utf8)
    let rc = invalid.withUnsafeBytes {
      setxattr(source.path, "local.kyle.DropIsland.ocrExclusions.v1", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
    }
    precondition(rc == 0)
    precondition(recognized(PinnedPictures.clipboardImage(board)!).isEmpty)
    precondition(pins.windows[0].replaceImage(at: source))
    precondition(recognized(pins.windows[0].displayedImage!).isEmpty)
    print("PASS · file pins, mixed clipboard, replacement and restored pins preserve exclusions; malformed metadata blocks OCR")
  }

  // A real, cold system model may cross the 12-second boundary. Only the
  // explicit local-only state should require a second translation action.
  @MainActor private static func confirmColdTranslation(_ dialog: CaptureOCRView, since start: ContinuousClock.Instant) {
    guard dialog.subviews.compactMap({ $0 as? NSTextField }).contains(where: {
      !$0.isHidden && $0.stringValue == "本机识别，请手动翻译"
    }) else { return }
    precondition(ContinuousClock.now - start >= .seconds(12))
    precondition(!dialog.isReading && !dialog.isTranslating && dialog.translatedText.isEmpty)
    let translate = dialog.subviews.compactMap { $0 as? NSButton }.first { $0.title == "AI 翻译" }!
    precondition(translate.isEnabled && !translate.isHidden)
    translate.performClick(nil)
  }

  @MainActor private static func checkLongOCRPanel(_ image: CGImage, excluding masks: CaptureRedactions) {
    let panel = TestPanel(contentRect: CGRect(x: 0, y: 0, width: 520, height: 520),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.showForInput()
    defer { panel.orderOut(nil) }
    let host = panel.contentView!
    let board = NSPasteboard.withUniqueName()
    let oldProvider = CaptureOCRView.translationProvider
    defer { CaptureOCRView.translationProvider = oldProvider; board.releaseGlobally() }
    let overflow = String(repeating: "长", count: 32)
    var calls = 0
    CaptureOCRView.translationProvider = {
      .init(name: "Local fixture") { texts, _ in
        calls += 1
        precondition(texts.map { $0.lowercased() } == ["public notice", "center", "public notice", "bottom"])
        return ["🌊", "中文", overflow, "末行"]
      }
    }
    func editors(_ view: NSView) -> [NSTextView] {
      if let editor = view as? NSTextView { return [editor] }
      return view.subviews.flatMap { editors($0) }
    }
    func show(prepare: CaptureOCRView.PreparePixels? = nil) -> CaptureOCRView {
      CaptureOCRView.present(in: host, selection: host.bounds, pixels: image, excluding: masks,
                             copyBoard: board, translate: true, prepare: prepare, apply: { _, _ in
        preconditionFailure("Overflow must never apply")
      })
      let dialog = CaptureOCRView.current(in: host)!
      dialog.layoutSubtreeIfNeeded()
      precondition(dialog.recognizedText.isEmpty && dialog.translatedText.isEmpty && editors(dialog).isEmpty)
      return dialog
    }
    func snapshot(_ dialog: CaptureOCRView, _ name: String) {
      guard CommandLine.arguments.contains("--preview") else { return }
      dialog.layoutSubtreeIfNeeded()
      let rep = dialog.bitmapImageRepForCachingDisplay(in: dialog.bounds)!
      dialog.cacheDisplay(in: dialog.bounds, to: rep)
      try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/\(name).png"))
    }
    let dismissed = show()
    let buttons = dismissed.subviews.compactMap { $0 as? NSButton }
    let cancel = buttons.first { $0.title == "取消识别" }!
    let bar = dismissed.subviews.compactMap { $0 as? NSProgressIndicator }.first { !$0.isIndeterminate }!
    precondition(!bar.isHidden && bar.maxValue == 4 && !cancel.isHidden)
    precondition(dismissed.recognizedText.isEmpty && dismissed.isReading)
    cancel.performClick(nil)
    precondition(!dismissed.isReading && dismissed.superview == nil)
    precondition(editors(dismissed).isEmpty)
    var attempts = 0
    let unavailable = show {
      attempts += 1
      if attempts == 1 { throw CocoaError(.fileReadUnknown) }
      // Composition cannot change the coordinate space of the exclusions.
      return image.cropping(to: CGRect(x: 0, y: 0, width: 16, height: 16))!
    }
    for attempt in 1...2 {
      let limit = Date(timeIntervalSinceNow: 3)
      while unavailable.isReading && Date() < limit {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
      }
      precondition(!unavailable.isReading && attempts == attempt && calls == 0)
      precondition(editors(unavailable).isEmpty && unavailable.recognizedText.isEmpty)
      let retry = unavailable.subviews.compactMap { $0 as? NSButton }.first { $0.title == "重新识别" }
      precondition(retry?.isHidden == false)
      if attempt == 1 { retry?.performClick(nil) }
    }
    unavailable.dismiss()
    precondition(editors(unavailable).isEmpty)
    print("PASS · OCR opening, cancellation and failed composition never create editors or expose source pixels")
    let started = ContinuousClock.now
    let dialog = show { image }
    dialog.firstOverflow = { _, rows in rows.firstIndex(of: overflow) }
    let deadline = Date(timeIntervalSinceNow: 60)
    var snapshotted = false
    while (dialog.isReading || dialog.isTranslating) && Date() < deadline {
      if dialog.isReading {
        precondition(dialog.recognizedText.isEmpty && calls == 0)
        precondition(editors(dialog).allSatisfy { $0.inputContext == nil })
        if !snapshotted && dialog.subviews.compactMap({ $0 as? NSProgressIndicator })
          .contains(where: { !$0.isIndeterminate && $0.doubleValue > 0 }) {
          snapshot(dialog, "OCRProgress")
          snapshotted = true
        }
      }
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    confirmColdTranslation(dialog, since: started)
    while dialog.isTranslating && Date() < deadline {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    precondition(calls == 1 && !dialog.isReading && !dialog.isTranslating)
    precondition(editors(dialog).count == 2 && editors(dialog).allSatisfy { $0.writingToolsBehavior == .none })
    precondition(dismissed.recognizedText.isEmpty && dismissed.translatedText.isEmpty)
    let apply = dialog.subviews.compactMap { $0 as? NSButton }.first { $0.title == "应用到截图" }!
    apply.performClick(nil)
    let editor = panel.firstResponder as! NSTextView
    precondition(editor.selectedRange() == NSRange(location: "🌊\n中文\n".utf16.count, length: overflow.utf16.count))
    precondition(dialog.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue.hasPrefix("第 3 行译文过长") })
    snapshot(dialog, "TranslationOverflow")
    precondition(editor.inputContext != nil && editor.writingToolsBehavior == .none)
    editor.selectAll(nil)
    editor.insertText("", replacementRange: editor.selectedRange())
    editor.breakUndoCoalescing()
    precondition(dialog.translatedText.isEmpty && editor.inputContext != nil)
    editor.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0),
                         replacementRange: NSRange(location: 0, length: 0))
    precondition(editor.hasMarkedText())
    editor.insertText("拼音", replacementRange: NSRange(location: NSNotFound, length: 0))
    precondition(!editor.hasMarkedText() && dialog.translatedText == "拼音")
    precondition(editor.undoManager?.canUndo == true && calls == 1)
    editor.breakUndoCoalescing()
    editor.undoManager?.undo()
    precondition(dialog.translatedText != "拼音" && editor.undoManager?.canRedo == true)
    editor.undoManager?.redo()
    precondition(dialog.translatedText == "拼音" && calls == 1)
    dialog.dismiss()
    precondition(editor.inputContext == nil && editor.string.isEmpty && editor.undoManager?.canUndo == false)
    print("PASS · OCR defers input until complete, supports Chinese composition after clearing and drops undo on close")
    print("PASS · segmented OCR progress, cancellation without partial results and Unicode overflow selection")
  }

  @MainActor private static func checkLongOCR() {
    let w = 1440, h = 9000
    let image = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let frame = CGRect(x: 0, y: 0, width: w, height: h)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: image, flipped: false)
    NSColor.white.setFill()
    frame.fill()
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 52, weight: .bold), .foregroundColor: NSColor.black,
    ]
    // Include identical labels at distinct heights and one directly across a strip boundary.
    for (y, text) in [(8800, "Public notice"), (6750, "Secret number"), (4500, "Center"),
                      (2250, "Public notice"), (150, "Bottom")] {
      (text as NSString).draw(at: CGPoint(x: 120, y: y - 31), withAttributes: attributes)
    }
    NSGraphicsContext.restoreGraphicsState()
    let mask = CGPath(rect: CGRect(x: 200, y: 6680, width: 10, height: 140), transform: nil)
    let redactions = CaptureRedactions(paths: [mask], in: frame)
    checkLongOCRPanel(image.makeImage()!, excluding: redactions)
    var segments = [Int]()
    let lines = try! CaptureLine.read(image.makeImage()!, excluding: redactions, onSegment: { part, total in
      precondition(total == 4)
      segments.append(part)
    })
    precondition(segments == [1, 2, 3, 4])
    precondition(lines.map { $0.text.lowercased() } == ["public notice", "center", "public notice", "bottom"])
    for (line, y) in zip(lines, [8800.0, 4500.0, 2250.0, 150.0]) {
      precondition(abs(line.box.midY * CGFloat(h) - y) < 40)
    }
    let seam = CGPath(rect: CGRect(x: 0, y: 4300, width: w, height: 400), transform: nil)
    let saved = CaptureRedactions(paths: [mask, seam], in: frame).savedBoxes
    let restored = try! CaptureRedactions.restore(saved)
    let visible = try! CaptureLine.read(image.makeImage()!, excluding: restored)
    precondition(visible.map { $0.text.lowercased() } == ["public notice", "public notice", "bottom"],
                 "A saved mask at the seam must remove the line from both overlapping strips")
    // A thin mask catches the taller of two slightly offset observations.
    // Keep an identical label in the next row and in a different column.
    let masked = CGRect(x: 0.049, y: 0.499, width: 0.26, height: 0.004)
    let duplicate = CGRect(x: 0.05, y: 0.5, width: 0.25, height: 0.003)
    let neighbors = [duplicate.offsetBy(dx: 0, dy: 0.004), duplicate.offsetBy(dx: 0.4, dy: 0)]
    let candidates = ([duplicate] + neighbors).map { CaptureLine(text: "Notice", box: $0) }
    let filtered = CaptureLine.excludingDuplicates(candidates, of: [masked], height: 18_000)
    precondition(filtered.map { $0.box } == neighbors, "A shifted seam copy must stay redacted")
    // A screen-sized preview must never replace the full image or its exclusions.
    let canvas = CaptureCanvas(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    let original = NSImage(cgImage: image.makeImage()!, size: frame.size)
    restored.attach(to: original)
    canvas.installLong(original, inspect: false)
    precondition(canvas.longPreview == nil, "Installation must not wait for the reduced bitmap")
    canvas.clearSelection()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.06))
    precondition(canvas.longPreview == nil, "Closing the editor must discard the pending thumbnail")
    canvas.installLong(original, inspect: false)
    let deadline = Date(timeIntervalSinceNow: 3)
    while canvas.longPreview == nil && Date() < deadline {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    guard let preview = canvas.longPreview else { preconditionFailure("Missing long preview") }
    let thumbnail = preview.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    precondition(thumbnail.width == 135 && thumbnail.height == 840)
    precondition(canvas.longPixelSize?.width == w && canvas.longPixelSize?.height == h)
    var exported = false
    canvas.complete = { result in
      guard case .finish(let output, _) = result else { preconditionFailure() }
      precondition(output === original && CaptureRedactions.of(output).savedBoxes == saved)
      exported = true
    }
    canvas.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
      timestamp: 1, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
      isARepeat: false, keyCode: 36)!)
    precondition(exported, "Exporting a long preview must preserve the original")
    // Completing a long capture opens the native-size reader by default.
    canvas.installLong(original)
    precondition(canvas.subviews.contains { $0 is NSScrollView })
    precondition(canvas.subviews.compactMap { $0 as? NSScrollView }.first?.documentView?.frame.size == original.size)
    for (key, code, expected) in [("c", 8, CaptureEditor.Destination.copy), ("s", 1, .save), ("t", 17, .pin)] {
      var outputOK = false
      canvas.complete = { result in
        guard case .finish(let output, let action) = result else { preconditionFailure() }
        precondition(action == expected && output === original)
        precondition(output.cgImage(forProposedRect: nil, context: nil, hints: nil)?.height == h)
        outputOK = true
      }
      canvas.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
        timestamp: 1, windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
        isARepeat: false, keyCode: UInt16(code))!)
      precondition(outputOK, "Native-size preview must export the original")
    }
    canvas.clearSelection()
    print("PASS · native-size long preview scrolls and copy/save/pin export original")
    print("PASS · long OCR preserves order, seam ownership, repeated labels and original mask coordinates")
  }

  @MainActor private static func checkTranslationBounds() {
    let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
    let panel = TestPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
    let context = CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(frame)
    let image = NSImage(cgImage: context.makeImage()!, size: frame.size)
    let line = CaptureLine(text: "Notice", box: CGRect(x: 0.2, y: 0.4, width: 0.09, height: 0.03))
    let value = String(repeating: "i", count: 30)
    precondition(CaptureCanvas.translationsFit([line], [value], pixels: frame.size))
    let narrower = CaptureLine(text: "Again", box: CGRect(x: 0.2, y: 0.5, width: 0.01, height: 0.03))
    precondition(!CaptureCanvas.translationsFit([line, narrower], [value, value], pixels: frame.size),
                 "A repeated translation must still fit its own box")
    for zoom in [1.0, 0.1] {
      let canvas = CaptureCanvas(frame: frame)
      panel.contentView = canvas
      canvas.editPin(image, in: CGRect(x: 0, y: 0, width: 800 * zoom, height: 600 * zoom))
      canvas.applyTranslations([line], [value])
      var exported = false
      canvas.complete = { result in
        guard case .finish(let final, .pin) = result,
          let bitmap = final.representations.first as? NSBitmapImageRep else { preconditionFailure() }
        let end = Int((line.box.maxX * CGFloat(bitmap.pixelsWide)).rounded())
        var rightmost = 0
        for y in (bitmap.pixelsHigh * 55 / 100)..<(bitmap.pixelsHigh * 62 / 100) {
          for x in (end - 12)..<(end + 42)
          where bitmap.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!.redComponent < 0.95 {
            rightmost = max(x, rightmost)
          }
        }
        precondition(rightmost > 0 && rightmost < end, "Translated text must stay inside its OCR box")
        exported = true
      }
      canvas.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
        windowNumber: panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
        isARepeat: false, keyCode: 36)!)
      precondition(exported)
    }
    print("PASS · translation stays in the OCR box at full and reduced preview scales")
  }

  @MainActor private static func checkRedactions() {
    let bounds = CGRect(x: 0, y: 0, width: 1000, height: 560)
    let panel = TestPanel(
      contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    let canvas = CaptureCanvas(frame: bounds)
    panel.contentView = canvas
    panel.showForInput()
    defer { panel.orderOut(nil) }
    var sent: [String]?
    var holdAnswer = false
    var failAnswer = false
    var pending: CheckedContinuation<[String], Never>?
    let provider = CaptureOCRView.translationProvider
    defer { CaptureOCRView.translationProvider = provider }
    CaptureOCRView.translationProvider = {
      .init(name: "Local test") { texts, target in
        sent = texts
        if holdAnswer { return await withCheckedContinuation { pending = $0 } }
        if failAnswer { throw CocoaError(.fileReadUnknown) }
        precondition(target == "简体中文")
        return texts.map { $0 == "Edited notice" ? "修改后的通知" : "公共通知" }
      }
    }
    func waitFor(seconds: TimeInterval = 15, _ done: () -> Bool) {
      let limit = Date(timeIntervalSinceNow: seconds)
      while !done() && Date() < limit {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
      }
      precondition(done())
    }
    func button(_ title: String, in view: NSView) -> NSButton {
      view.subviews.compactMap { $0 as? NSButton }.first { $0.title == title && !$0.isHidden }!
    }
    var options = canvas.options
    options.area.insert(.shape)
    options.ink = .black
    canvas.apply(options)
    func page(_ size: CGSize, offset: CGPoint) -> NSImage {
      NSImage(size: size, flipped: false) { rect in
        NSColor.white.setFill()
        rect.fill()
        for (i, line) in ["Public notice", "Private client Alice Jones", "Hidden balance"].enumerated() {
          (line as NSString).draw(
            at: CGPoint(x: 210 - offset.x, y: CGFloat(354 - i * 100) - offset.y),
            withAttributes: [.font: NSFont.systemFont(ofSize: 38, weight: .bold),
                             .foregroundColor: NSColor.black])
        }
        return true
      }
    }
    canvas.source = page(bounds.size, offset: .zero)
    canvas.recent = [page(CGSize(width: 800, height: 320), offset: CGPoint(x: 100, y: 120))]
    func mouse(_ x: Int, _ y: Int, to end: CGPoint? = nil, duringDrag: (() -> Void)? = nil) {
      let start = CGPoint(x: x, y: y)
      let types: [NSEvent.EventType] = duringDrag == nil
        ? [.leftMouseDown, .leftMouseUp] : [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
      for type in types {
        let event = NSEvent.mouseEvent(
          with: type, location: type == .leftMouseDown ? start : end ?? start,
          modifierFlags: [], timestamp: 1, windowNumber: panel.windowNumber, context: nil,
          eventNumber: 0, clickCount: 1, pressure: 1)!
        if type == .leftMouseDown { canvas.mouseDown(with: event) }
        else if type == .leftMouseDragged { canvas.mouseDragged(with: event); duringDrag?() }
        else { canvas.mouseUp(with: event) }
      }
    }
    func key(_ code: UInt16, _ text: String = "", _ flags: NSEvent.ModifierFlags = []) {
      canvas.keyDown(with: NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1,
        windowNumber: panel.windowNumber, context: nil, characters: text,
        charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!)
    }
    var result: CaptureEditor.Result?
    canvas.complete = { result = $0 }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    canvas.copyBoard = board
    func click(_ action: CaptureEditor.Action) {
      let r = canvas.button(action)
      precondition(!r.isEmpty && canvas.bounds.contains(r))
      mouse(Int(r.midX), Int(r.midY))
    }
    func preview(_ name: String, area: CGRect? = nil) {
      guard CommandLine.arguments.contains("--preview") else { return }
      canvas.layoutSubtreeIfNeeded()
      let rect = area ?? bounds
      let rep = canvas.bitmapImageRepForCachingDisplay(in: rect)!
      canvas.cacheDisplay(in: rect, to: rep)
      try! rep.representation(using: .png, properties: [:])!.write(
        to: URL(fileURLWithPath: ".build/\(name).png"))
    }
    func pixels() -> Data {
      result = nil
      key(36, "\r")
      guard case .finish(let output, .copy) = result,
        let bitmap = output.representations.first as? NSBitmapImageRep
      else { fatalError("Missing annotated image") }
      return Data(bytes: bitmap.bitmapData!, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }
    key(31, "o", [.command, .shift])
    precondition(CaptureOCRView.current(in: canvas) == nil)
    mouse(100, 440, to: CGPoint(x: 900, y: 120))
    precondition(canvas.button(.ocr).isEmpty && canvas.button(.scroll).isEmpty)
    preview("CaptureToolbar")
    click(.tools)
    let readIcon = canvas.button(.ocr), translateIcon = canvas.button(.translate)
    precondition(readIcon.width >= 160 && readIcon.height >= 28)
    precondition(readIcon.size == translateIcon.size && readIcon.midX == translateIcon.midX)
    let scrollIcon = canvas.button(.scroll)
    precondition(scrollIcon.size == readIcon.size && scrollIcon.midX == readIcon.midX)
    precondition(readIcon.minY >= translateIcon.maxY && translateIcon.minY >= scrollIcon.maxY)
    func tip(_ rect: CGRect) -> String {
      canvas.view(canvas, stringForToolTip: 0, point: CGPoint(x: rect.midX, y: rect.midY), userData: nil)
    }
    precondition(tip(readIcon).contains("⇧⌘O") && tip(translateIcon).contains("发送给 AI"))
    precondition(tip(scrollIcon).contains("截长屏 (L)") && tip(scrollIcon).contains("⌥"))
    print("PASS · labeled screenshot menu preserves shortcuts and translation disclosure")
    preview("CaptureTools")
    let strip = readIcon.union(scrollIcon).union(canvas.button(.tools))
    preview("CaptureToolIcons", area: strip.insetBy(dx: -18, dy: -16).intersection(bounds))
    key(53)
    guard case .cancel = result else { fatalError("Escape must cancel the whole capture from tools") }
    precondition(!canvas.toolsOpen)
    result = nil
    click(.tools)
    mouse(130, 350)
    precondition(!canvas.toolsOpen && result == nil)
    click(.tools)
    key(125)
    key(125)
    key(36, "\r", .option)
    precondition(!canvas.toolsOpen && result == nil && sent == nil && CaptureOCRView.current(in: canvas) == nil,
                 "Option-Return is reserved for exact long capture, never AI")
    click(.tools)
    key(125)
    key(125)
    key(36, "\r", .command)
    guard case .finish(_, .shelf) = result else { fatalError("⌘↩ must not translate") }
    precondition(!canvas.toolsOpen && sent == nil)
    result = nil
    var scrollRegion: CGRect?
    canvas.startScroll = { scrollRegion = $0 }
    click(.tools)
    click(.scroll)
    let scrollLimit = Date(timeIntervalSinceNow: 2)
    while scrollRegion == nil && Date() < scrollLimit {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    precondition(scrollRegion == CGRect(x: 100, y: 120, width: 800, height: 320))
    precondition(!canvas.toolsOpen && sent == nil && canvas.refineScroll)
    scrollRegion = nil
    click(.tools)
    key(126)
    key(36, "\r", .option)
    let exactLimit = Date(timeIntervalSinceNow: 2)
    while scrollRegion == nil && Date() < exactLimit {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    precondition(scrollRegion != nil && !canvas.refineScroll)
    scrollRegion = nil
    click(.tools)
    key(124) // Right selects OCR.
    key(123) // Left wraps to long capture.
    key(36, "\r", .option)
    let arrowLimit = Date(timeIntervalSinceNow: 2)
    while scrollRegion == nil && Date() < arrowLimit {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    precondition(scrollRegion != nil && !canvas.refineScroll && sent == nil)
    print("PASS · More menu navigation wraps without sending a translation")
    let window = CGRect(x: 100, y: 120, width: 800, height: 320)
    let left = CGRect(x: 100, y: 120, width: 540, height: 320)
    let right = CGRect(x: 640, y: 140, width: 260, height: 280)
    canvas.windows = [window, bounds]
    canvas.scrollAt = { point, _ in ScrollHit(frame: left.contains(point) ? left : right) }
    func pointAtRightPane() {
      canvas.mouseMoved(with: NSEvent.mouseEvent(
        with: .mouseMoved, location: CGPoint(x: 780, y: 270), modifierFlags: [], timestamp: 1,
        windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!)
    }
    for manual in [false, true] {
      canvas.clearSelection()
      scrollRegion = nil
      if manual { mouse(120, 400, to: CGPoint(x: 860, y: 130)) } else { mouse(200, 300) }
      pointAtRightPane()
      key(37, "l")
      waitFor { scrollRegion != nil }
      let drawn = CGRect(x: 120, y: 130, width: 740, height: 270)
      precondition(scrollRegion == (manual ? drawn.intersection(right) : right))
      precondition(canvas.detectedScroll && canvas.scrollPoint == CGPoint(x: 780, y: 270))
    }
    canvas.clearSelection()
    scrollRegion = nil
    mouse(780, 270)
    click(.tools)
    click(.scroll)
    waitFor { scrollRegion != nil }
    precondition(scrollRegion == right && canvas.scrollPoint == CGPoint(x: 780, y: 270))
    canvas.clearSelection()
    scrollRegion = nil
    canvas.scrollAt = { point, _ in left.contains(point) ? ScrollHit(frame: left) : nil }
    mouse(780, 270)
    key(37, "l")
    waitFor { scrollRegion != nil }
    precondition(!canvas.detectedScroll && scrollRegion == window)
    precondition(canvas.scrollPoint == CGPoint(x: 780, y: 270))
    // The actual L/menu entry must preserve the outer rectangle and use an
    // independently verified wheel point, not the pointer over the inner list.
    canvas.clearSelection()
    scrollRegion = nil
    let safe = CGPoint(x: 140, y: 270)
    canvas.scrollAt = { _, _ in ScrollHit(frame: window, nested: [right], verifiedPoint: safe) }
    mouse(780, 270)
    key(37, "l")
    waitFor { scrollRegion != nil }
    precondition(scrollRegion == window && canvas.outerScrollLocked)
    precondition(canvas.scrollPoint == safe && canvas.autoScrollTargetAvailable)
    canvas.clearSelection()
    scrollRegion = nil
    canvas.scrollAt = { _, _ in ScrollHit(frame: window, nested: [right]) }
    mouse(780, 270)
    key(37, "l")
    waitFor { scrollRegion != nil }
    precondition(scrollRegion == window && canvas.outerScrollLocked && !canvas.autoScrollTargetAvailable)
    // A box drawn inside a nested list is upgraded to the outer pane by
    // default; explicitly preserving the box remains available with Option.
    canvas.clearSelection()
    scrollRegion = nil
    canvas.scrollAt = { _, _ in ScrollHit(frame: window, nested: [right], verifiedPoint: safe) }
    mouse(680, 380, to: CGPoint(x: 840, y: 190))
    pointAtRightPane()
    key(37, "l")
    waitFor { scrollRegion != nil }
    precondition(scrollRegion == window && canvas.scrollPoint == safe)
    // Exact/manual selection remains a deliberate exception.
    canvas.clearSelection()
    scrollRegion = nil
    mouse(680, 380, to: CGPoint(x: 840, y: 190))
    click(.tools)
    key(126)
    key(36, "\r", .option)
    waitFor { scrollRegion != nil }
    precondition(scrollRegion == CGRect(x: 680, y: 190, width: 160, height: 190))
    precondition(!canvas.outerScrollLocked && canvas.autoScrollTargetAvailable && !canvas.refineScroll)
    print("PASS · actual scroll entry locks outer pane, verifies wheel target, falls back safely and preserves exact selection")
    canvas.windows = []
    canvas.scrollAt = nil
    canvas.startScroll = nil
    print("PASS · L follows the pointer, menu preserves the click, and a missed hit cannot switch panes")
    print("PASS · grouped screenshot tools, dismissal without editing and long capture routing")
    for scale: CGFloat in [1, 2] {
      let ctx = CGContext(data: nil, width: 40, height: 40, bitsPerComponent: 8,
        bytesPerRow: 160, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      ctx.scaleBy(x: scale, y: scale)
      ctx.translateBy(x: 0.3, y: 0.7)
      let p = IslandGlass.pixelAligned(CGPoint(x: 3.2, y: 4.8), context: ctx)
      let pixels = ctx.convertToDeviceSpace(p)
      precondition(abs(pixels.x - pixels.x.rounded()) < 0.0001 && abs(pixels.y - pixels.y.rounded()) < 0.0001)
    }
    print("PASS · capture glyph origins align to device pixels at 1x and 2x")
    for scale in [1, 2] {
      func middlePixel(_ background: NSColor) -> NSColor {
        let length = 64 * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: length, pixelsHigh: length,
          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
          bytesPerRow: 0, bitsPerPixel: 0)!
        let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        background.setFill()
        CGRect(x: 0, y: 0, width: 64, height: 64).fill()
        IslandGlass.drawSurface(CGRect(x: 8, y: 8, width: 48, height: 48), shadowed: true)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.colorAt(x: length / 2, y: length / 2)!.usingColorSpace(.deviceRGB)!
      }
      let dark = middlePixel(.black)
      let light = middlePixel(.white)
      precondition(abs(dark.redComponent - light.redComponent) < 0.005
        && abs(dark.greenComponent - light.greenComponent) < 0.005
        && abs(dark.blueComponent - light.blueComponent) < 0.005
        && dark.alphaComponent > 0.99 && light.alphaComponent > 0.99)
    }
    print("PASS · opaque capture surface does not blend its center with the underlying screenshot")
    // Create a real button-2 event without posting it or touching the system pasteboard.
    let middle = NSEvent(cgEvent: CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown,
      mouseCursorPosition: CGPoint(x: 500, y: NSScreen.screens[0].frame.maxY - 275),
      mouseButton: .center)!)!
    precondition(middle.buttonNumber == 2)
    for replay in [false, true] {
      canvas.clearSelection()
      if replay { key(43, ",") } else { mouse(100, 440, to: CGPoint(x: 900, y: 120)) }
      click(.shape)
      click(.tools)
      click(.tools)
      result = nil
      mouse(160, 230, to: CGPoint(x: 840, y: 320)) {
        canvas.otherMouseDown(with: middle)
        precondition(result == nil, "An unfinished cover cannot be pinned")
      }
      canvas.otherMouseDown(with: middle)
      guard case .finish(let pin, .pin) = result else { fatalError("Missing completed pin") }
      precondition(CaptureRedactions.of(pin).savedBoxes.count == 1)
      let filled = pixels()
      click(.mosaic)
      // A narrow mosaic leaves legible letters. Exclude the entire intersecting OCR line.
      mouse(250, 140, to: CGPoint(x: 253, y: 210))
      click(.mosaic)
      let both = pixels()
      precondition(both != filled)
      let beforeShelf = board.changeCount
      click(.shelf)
      guard case .finish(let shelf, .shelf) = result else { fatalError("Missing shelf export") }
      precondition(CaptureRedactions.of(shelf).savedBoxes.count == 2)
      precondition(board.changeCount == beforeShelf && canvas.copyGeneration == nil)
      if replay { key(43, ",") } else { key(47, ".") }
      precondition(pixels() == both, "Navigating past the history boundary must preserve marks")
      guard case .finish(let output, .copy) = result,
        let image = output.cgImage(forProposedRect: nil, context: nil, hints: nil)
      else { fatalError("Missing export") }
      let exported = try! CaptureLine.read(image).map(\.text).joined().lowercased()
      precondition(exported.contains("public") && exported.contains("balance") && !exported.contains("private"))
      if replay {
        for _ in 0..<30 { key(124) }
        precondition(pixels() == both)
        key(6, "z", .command)
        precondition(pixels() == filled)
        for _ in 0..<30 { key(123) }
        key(6, "z", [.command, .shift])
        precondition(pixels() == both)
      }
      sent = nil
      let generation = board.changeCount
      result = nil
      click(.tools)
      click(.scroll)
      precondition(canvas.toolsOpen, "Long capture must be disabled on marked or replayed crops")
      if replay {
        key(125)
        key(36)
      } else {
        click(.ocr)
      }
      guard let ocr = CaptureOCRView.current(in: canvas) else { fatalError("missing OCR card") }
      let readLimit = Date(timeIntervalSinceNow: 60)
      while ocr.isReading && Date() < readLimit {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
      }
      precondition(!canvas.toolsOpen && ocr.recognizedText.lowercased() == "public notice")
      precondition(sent == nil && board.changeCount == generation && result == nil)
      if !replay { preview("CaptureOCR") }
      key(8, "c", .command)
      precondition(board.string(forType: .string)?.lowercased() == "public notice")
      precondition(board.types?.contains(.init("org.nspasteboard.TransientType")) == true)
      if !replay {
        let source = panel.firstResponder as! NSTextView
        let all = NSRange(location: 0, length: source.string.utf16.count)
        source.insertText("Edited notice", replacementRange: all)
        precondition(ocr.recognizedText == "Edited notice" && sent == nil)
        let lastCopy = board.changeCount
        let translateAction = button("AI 翻译", in: ocr)
        precondition(translateAction.image == nil && translateAction.frame.width >= translateAction.fittingSize.width)
        translateAction.performClick(nil)
        waitFor { !ocr.isTranslating }
        precondition(CaptureOCRView.current(in: canvas) === ocr && sent == ["Edited notice"])
        precondition(ocr.translatedText == "修改后的通知" && board.changeCount == lastCopy)
        let translated = panel.firstResponder as! NSTextView
        precondition(translated !== source && translated.isEditable)
        translated.insertText("新通知", replacementRange: NSRange(location: 0, length: 6))
        key(6, "z", .command)
        precondition(ocr.translatedText == "修改后的通知" && ocr.recognizedText == "Edited notice")
        key(6, "z", [.command, .shift])
        precondition(ocr.translatedText == "新通知")
        translated.setSelectedRange(NSRange(location: 1, length: 2))
        key(7, "x", .command)
        precondition(board.string(forType: .string) == "通知" && ocr.translatedText == "新")
        precondition(board.types?.contains(.init("org.nspasteboard.TransientType")) == true)
        key(9, "v", .command)
        precondition(ocr.translatedText == "新通知")
        key(8, "c", .command)
        precondition(board.string(forType: .string) == "新通知")
        let originalCopy = button("复制", in: source.enclosingScrollView!.superview!)
        let translationCopy = button("复制", in: translated.enclosingScrollView!.superview!)
        let retranslate = button("重新翻译", in: ocr)
        // Translation inserts the second editor asynchronously. Flush the
        // pending AppKit layout pass before measuring either copy button.
        ocr.layoutSubtreeIfNeeded()
        precondition(retranslate.image == nil && retranslate.frame.width >= retranslate.fittingSize.width)
        for icon in [originalCopy, translationCopy] {
          precondition(icon.imagePosition == .imageOnly && icon.image != nil && icon.toolTip != nil)
          precondition((30...44).contains(icon.frame.width))
        }
        originalCopy.performClick(nil)
        precondition(board.string(forType: .string) == "Edited notice")
        translated.setSelectedRange(NSRange(location: 0, length: 1))
        translationCopy.performClick(nil)
        precondition(board.string(forType: .string) == "新")
        let apply = button("应用到截图", in: ocr)
        precondition(apply.isEnabled)
        panel.makeFirstResponder(source)
        source.insertText(" now", replacementRange: NSRange(location: 13, length: 0))
        precondition(!apply.isEnabled && ocr.translatedText == "新通知")
        holdAnswer = true
        button("重新翻译", in: ocr).performClick(nil)
        waitFor { pending != nil }
        precondition(sent == ["Edited notice now"])
        precondition(source.inputContext != nil && translated.inputContext == nil)
        source.insertText("!", replacementRange: NSRange(location: 17, length: 0))
        pending!.resume(returning: ["过期结果"])
        pending = nil
        holdAnswer = false
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(!ocr.isTranslating && ocr.translatedText == "新通知" && !apply.isEnabled)
        precondition(translated.inputContext != nil && panel.firstResponder === source)
        failAnswer = true
        button("重新翻译", in: ocr).performClick(nil)
        waitFor { !ocr.isTranslating }
        precondition(ocr.recognizedText == "Edited notice now!" && ocr.translatedText == "新通知")
        failAnswer = false
        source.insertText("\n\nEdited notice", replacementRange: NSRange(location: 18, length: 0))
        button("重新翻译", in: ocr).performClick(nil)
        waitFor { !ocr.isTranslating }
        precondition(sent == ["Edited notice now!", "Edited notice"])
        precondition(ocr.translatedText == "公共通知\n\n修改后的通知" && !apply.isEnabled)
        panel.makeFirstResponder(source)
        holdAnswer = true
        button("重新翻译", in: ocr).performClick(nil)
        waitFor { pending != nil }
        source.setSelectedRange(NSRange(location: 0, length: 6))
        pending!.resume(returning: ["一", "二"])
        pending = nil
        holdAnswer = false
        waitFor { !ocr.isTranslating }
        precondition(panel.firstResponder === source)
        key(8, "c", .command)
        precondition(board.string(forType: .string) == "Edited")
        sent = nil
        source.insertText(String(repeating: "中", count: 33_334),
                          replacementRange: NSRange(location: 0, length: source.string.utf16.count))
        button("重新翻译", in: ocr).performClick(nil)
        precondition(!ocr.isTranslating && sent == nil)
        precondition(ocr.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("100 KB") })
        print("PASS · pending translation preserves selection and rejects oversized UTF-8 before starting")
        print("PASS · shared dialog uses edited source, isolated undo, transient cut/copy and rejects stale answers")
      }
      key(53)
      guard case .cancel = result else { fatalError("Escape must cancel capture from OCR") }
      precondition(CaptureOCRView.current(in: canvas) == nil && ocr.recognizedText.isEmpty && ocr.translatedText.isEmpty)
      result = nil
      precondition(sent == nil && result == nil && pixels() == both)
      let lastCopy = board.changeCount
      click(.tools)
      let started = ContinuousClock.now
      click(.translate)
      let dialog = CaptureOCRView.current(in: canvas)!
      waitFor(seconds: 60) { !dialog.isReading }
      confirmColdTranslation(dialog, since: started)
      waitFor { !dialog.isTranslating }
      precondition(dialog.translatedText == "公共通知" && board.changeCount == lastCopy)
      precondition(sent?.map { $0.lowercased() } == ["public notice"],
                   "Unexpected translation input \(String(describing: sent))")
      if !replay { preview("CaptureTranslation") }
      let translated = panel.firstResponder as! NSTextView
      let apply = button("应用到截图", in: dialog)
      translated.insertText("第一行\n第二行", replacementRange: NSRange(location: 0, length: 4))
      precondition(!apply.isEnabled, "Do not silently discard extra rows when applying")
      for blank in ["\u{200C}", "\0", "\u{07}", "\u{1B}", "\u{81}", "\u{2800}",
                    "\u{FFF9}", "\u{FFFA}", "\u{FFFB}", "\u{FFFC}"] {
        translated.insertText(blank, replacementRange: NSRange(location: 0, length: translated.string.utf16.count))
        precondition(!apply.isEnabled, "An invisible translation must not erase the original text")
      }
      let overflow = String(repeating: "译文", count: 125)
      translated.insertText(overflow, replacementRange: NSRange(location: 0, length: translated.string.utf16.count))
      apply.performClick(nil)
      precondition(CaptureOCRView.current(in: canvas) === dialog && dialog.translatedText == overflow)
      precondition(translated.selectedRange() == NSRange(location: 0, length: overflow.utf16.count))
      precondition(dialog.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("译文过长") })
      translated.insertText("公告", replacementRange: NSRange(location: 0, length: overflow.utf16.count))
      precondition(apply.isEnabled)
      apply.performClick(nil)
      precondition(CaptureOCRView.current(in: canvas) == nil && pixels() != both)
      key(6, "z", .command)
      precondition(pixels() == both, "Applying the edited translation must be a single undo step")
      if replay {
        // Reopening flattens the marks. OCR and translation must still exclude
        // the *readable* text that intersects the old narrow mosaic.
        let editor = CaptureEditor()
        editor.remember(output)
        canvas.clearSelection()
        canvas.recent = editor.recent
        key(43, ",")
        sent = nil
        click(.tools)
        let started = ContinuousClock.now
        click(.translate)
        let reopened = CaptureOCRView.current(in: canvas)!
        waitFor(seconds: 60) { !reopened.isReading }
        confirmColdTranslation(reopened, since: started)
        waitFor { !reopened.isTranslating }
        precondition(sent?.map { $0.lowercased() } == ["public notice"],
                     "Replay included a masked line \(String(describing: sent))")
        try! checkFilePin(output)
        print("PASS · flattened recent screenshots preserve intersecting OCR exclusions")
      }
    }
    print("PASS · middle click waits for committed covers and history boundaries preserve OCR exclusions")
    let available = CaptureOCRView.translationProvider
    CaptureOCRView.translationProvider = { nil }
    let offline = CaptureCanvas(frame: bounds)
    panel.contentView = offline
    offline.editPin(canvas.recent[0], in: CGRect(x: 40, y: 25, width: 800, height: 320))
    precondition(offline.button(.shelf).isEmpty, "Pin annotation must not show screenshot destinations")
    func offlineClick(_ action: CaptureEditor.Action) {
      let rect = offline.button(action)
      precondition(!rect.isEmpty && bounds.contains(rect))
      offline.mouseDown(with: NSEvent.mouseEvent(
        with: .leftMouseDown, location: CGPoint(x: rect.midX, y: rect.midY),
        modifierFlags: [], timestamp: 1, windowNumber: panel.windowNumber, context: nil,
        eventNumber: 0, clickCount: 1, pressure: 1)!)
    }
    offlineClick(.tools)
    let disabledIcon = offline.button(.translate)
    let disabledTip = offline.view(offline, stringForToolTip: 0,
      point: CGPoint(x: disabledIcon.midX, y: disabledIcon.midY), userData: nil)
    precondition(disabledTip.contains("AI 未连接"))
    offlineClick(.translate)
    precondition(offline.toolsOpen)
    offlineClick(.tools)
    CaptureOCRView.translationProvider = available
    offlineClick(.tools)
    offlineClick(.translate)
    precondition(!offline.toolsOpen, "Reopening must refresh translation availability")
    CaptureOCRView.current(in: offline)!.dismiss()
    CaptureOCRView.translationProvider = { nil }
    offlineClick(.tools)
    offlineClick(.translate)
    precondition(offline.toolsOpen)
    var connected = false
    CaptureOCRView.translationProvider = { connected ? available() : nil }
    connected = true
    CaptureOCRView.translationAvailabilityChanged()
    waitFor { offline.translationAvailable }
    func offlineKey(_ code: UInt16) {
      offline.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: 1, windowNumber: panel.windowNumber, context: nil, characters: "",
        charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
    }
    offlineKey(125)
    offlineKey(125)
    connected = false
    CaptureOCRView.translationAvailabilityChanged()
    waitFor { !offline.translationAvailable }
    connected = true
    CaptureOCRView.translationAvailabilityChanged()
    waitFor { offline.translationAvailable }
    offlineKey(36)
    precondition(!offline.toolsOpen && CaptureOCRView.current(in: offline) == nil,
                 "A stale keyboard selection must never start translation after reconnecting")
    connected = false
    offlineClick(.tools)
    precondition(!offline.translationAvailable)
    print("PASS · open capture tools track translation availability and clear stale keyboard focus")
    let shortcut = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
      timestamp: 1, windowNumber: panel.windowNumber, context: nil, characters: "O",
      charactersIgnoringModifiers: "O", isARepeat: false, keyCode: 31)!
    precondition(offline.performKeyEquivalent(with: shortcut))
    guard let reading = CaptureOCRView.current(in: offline) else { fatalError("offline OCR shortcut") }
    precondition(!offline.toolsOpen && reading.isReading)
    offline.clearSelection()
    precondition(!reading.isReading && reading.recognizedText.isEmpty && reading.superview == nil)
    offline.editPin(canvas.recent[0], in: CGRect(x: 40, y: 25, width: 800, height: 320))
    precondition(offline.performKeyEquivalent(with: shortcut))
    let reconnect = CaptureOCRView.current(in: offline)!
    waitFor(seconds: 60) { !reconnect.isReading }
    let translate = button("AI 翻译", in: reconnect)
    precondition(!translate.isEnabled)
    connected = true
    CaptureOCRView.translationAvailabilityChanged()
    waitFor { translate.isEnabled }
    connected = false
    CaptureOCRView.translationAvailabilityChanged()
    waitFor { !translate.isEnabled }
    reconnect.dismiss()
    print("PASS · OCR dialog updates availability in both directions without reopening")
    print("PASS · local OCR respects redactions, explicit copy, Esc, offline shortcut and cancellation")
    print("PASS · translation excludes covered and mosaicked lines, replay moves preserve undo/redo pixels")
  }

  private final class OriginalImage: NSImage {
    @MainActor private(set) var draws = 0

    override func draw(in rect: NSRect) {
      MainActor.assumeIsolated { draws += 1 }
      super.draw(in: rect)
    }

    override func draw(in rect: NSRect, from source: NSRect, operation: NSCompositingOperation, fraction: CGFloat) {
      MainActor.assumeIsolated { draws += 1 }
      super.draw(in: rect, from: source, operation: operation, fraction: fraction)
    }
  }

  @MainActor private static func checkMarkedLongBitmap(sourceScale: CGFloat) {
    // Fractional zoom, a short last strip and translucent wide-gamut pixels.
    let w = 373, h = 4213
    let source = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for row in 1..<(h - 1) {
      source.setFillColor(red: CGFloat(row % 251) / 250, green: 0.6, blue: 0.2, alpha: 0.73)
      source.fill(CGRect(x: 0, y: row, width: w, height: 1))
    }
    let size = CGSize(width: CGFloat(w) / sourceScale, height: CGFloat(h) / sourceScale)
    let original = OriginalImage(cgImage: source.makeImage()!, size: size)
    let inherited = CGRect(x: 0.1, y: 0.8, width: 0.1, height: 0.02)
    try! CaptureRedactions.restore([inherited]).attach(to: original)
    let bounds = CGRect(x: 0, y: 0, width: 720, height: 650)
    let panel = TestPanel(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
    let canvas = CaptureCanvas(frame: bounds)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    canvas.copyBoard = board
    panel.contentView = canvas
    canvas.installLong(original, inspect: false)
    precondition(canvas.longPixelSize?.width == w && canvas.longPixelSize?.height == h)
    precondition(canvas.ocrSelection()?.prepare == nil)
    func drag(_ start: CGPoint, _ end: CGPoint) {
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
        let event = NSEvent.mouseEvent(with: type, location: type == .leftMouseDown ? start : end,
          modifierFlags: [], timestamp: 1, windowNumber: panel.windowNumber, context: nil,
          eventNumber: 0, clickCount: 1, pressure: 1)!
        switch type {
        case .leftMouseDown: canvas.mouseDown(with: event)
        case .leftMouseDragged: canvas.mouseDragged(with: event)
        default: canvas.mouseUp(with: event)
        }
      }
    }
    func click(_ action: CaptureCanvas.Action) {
      if action != .tools && !canvas.toolsOpen && canvas.button(action).isEmpty { click(.tools) }
      let r = canvas.button(action), p = CGPoint(x: r.midX, y: r.midY)
      precondition(!r.isEmpty && canvas.bounds.contains(r))
      drag(p, p)
    }
    click(.pen)
    drag(CGPoint(x: 350, y: 310), CGPoint(x: 370, y: 340))
    click(.mosaic)
    drag(CGPoint(x: 347, y: 230), CGPoint(x: 374, y: 248))
    var options = canvas.options
    options.smooth = true
    options.area.remove(.mosaic)
    options.blurSize = 3
    canvas.apply(options)
    drag(CGPoint(x: 347, y: 261), CGPoint(x: 374, y: 273))
    // Cover most of the image. A second blur overlaps the freehand brush
    // at another strength and must still sample only the original pixels.
    options.area.insert(.mosaic)
    options.blurSize = 6
    canvas.apply(options)
    drag(CGPoint(x: 343, y: 110), CGPoint(x: 377, y: 525))
    click(.eraser)
    options.area.remove(.eraser)
    canvas.apply(options)
    drag(CGPoint(x: 352, y: 310), CGPoint(x: 360, y: 317))
    options.area.insert(.eraser)
    canvas.apply(options)
    drag(CGPoint(x: 342, y: 114), CGPoint(x: 378, y: 486))
    let lines = (0..<18).map {
      CaptureLine(text: "Test", box: CGRect(x: 0.3, y: 0.55 + CGFloat($0) * 0.02, width: 0.5, height: 0.015))
    }
    canvas.applyTranslations(lines, lines.map(\.text))
    var exported: NSImage?
    canvas.complete = { if case .finish(let image, .copy) = $0 { exported = image } }
    click(.copy)
    let expected = exported!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    let sourceDraws = original.draws
    precondition(sourceDraws > 0, "Export must draw the full-size source")
    let job = canvas.ocrSelection()!
    precondition(job.pixels.width == w && job.pixels.height == h && job.prepare != nil)
    precondition(job.redactions.savedBoxes.count == 5 && job.redactions.overlaps(inherited))
    precondition(job.redactions.savedBoxes == CaptureRedactions.of(exported).savedBoxes)
    let generation = board.changeCount
    let shortcut = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
      timestamp: 1, windowNumber: panel.windowNumber, context: nil, characters: "O",
      charactersIgnoringModifiers: "O", isARepeat: false, keyCode: 31)!
    let dismissed = (0..<3).map { _ in
      canvas.keyDown(with: shortcut)
      let overlay = CaptureOCRView.current(in: canvas)!
      precondition(overlay.isReading)
      overlay.dismiss()
      return overlay
    }
    let prepare = job.prepare!
    let cancelled = Task { try await prepare() }
    cancelled.cancel()
    var finished = false
    Task {
      do { _ = try await cancelled.value; preconditionFailure("Cancelled composition returned pixels") }
      catch is CancellationError {} catch { preconditionFailure("Unexpected cancellation error") }
      func compare(_ actual: CGImage, _ expected: CGImage) {
        precondition(actual.width == w && actual.height == h && expected.width == w && expected.height == h)
        let a = actual.dataProvider!.data!, b = expected.dataProvider!.data!
        for row in 0..<h {
          precondition(memcmp(CFDataGetBytePtr(a)! + actual.bytesPerRow * row,
                              CFDataGetBytePtr(b)! + expected.bytesPerRow * row, w * 4) == 0)
        }
      }
      compare(try! await prepare(), expected)
      precondition(original.draws == sourceDraws, "OCR pixelation must not resample the UI image on main")
      precondition(dismissed.allSatisfy { !$0.isReading && $0.recognizedText.isEmpty && $0.superview == nil })
      precondition(CaptureOCRView.current(in: canvas) == nil && board.changeCount == generation)
      // The reduced, lazily filtered preview must never become the OCR
      // input. Rendering twice must reuse the preview at each strength.
      let display = canvas.bitmapImageRepForCachingDisplay(in: bounds)!
      let ready = Date(timeIntervalSinceNow: 3)
      while canvas.longPreview == nil && Date() < ready { try! await Task.sleep(for: .milliseconds(5)) }
      canvas.cacheDisplay(in: bounds, to: display)
      let layer = canvas.translationPreview!
      precondition(layer.height < h)
      while canvas.blurPreviews.count < 2 && Date() < ready { try! await Task.sleep(for: .milliseconds(5)) }
      let previews = canvas.blurPreviews
      let thumbnail = canvas.longPreview!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
      let height = Int(470 * panel.backingScaleFactor)
      let width = Int(ceil(CGFloat(w * height) / CGFloat(h)))
      precondition(thumbnail.width == width && thumbnail.height == height)
      precondition(previews.count == 2 && previews.values.allSatisfy {
        let pixels = $0.cgImage(forProposedRect: nil, context: nil, hints: nil)!
        return pixels.width == width && pixels.height == height
      })
      canvas.cacheDisplay(in: bounds, to: display)
      precondition(original.draws == sourceDraws, "Screen erasers and mosaics must use the same reduced preview")
      precondition(previews.allSatisfy { canvas.blurPreviews[$0.key] === $0.value })
      precondition(canvas.translationPreview === layer)
      compare(try! await prepare(), expected)
      click(.copy)
      compare(exported!.cgImage(forProposedRect: nil, context: nil, hints: nil)!, expected)
      CaptureRedactions.excludeAll.attach(to: original)
      let changed = try? await prepare()
      precondition(changed == nil, "A previous job must not ignore newly inherited exclusions")
      let updated = canvas.ocrSelection()!.prepare!
      click(.undo)
      precondition(canvas.translationPreview == nil)
      canvas.cacheDisplay(in: bounds, to: display)
      precondition(canvas.translationPreview == nil)
      let obsolete = try? await updated()
      precondition(obsolete == nil, "A changed mark must invalidate pending composition")
      click(.redo)
      canvas.cacheDisplay(in: bounds, to: display)
      precondition(canvas.translationPreview != nil && canvas.translationPreview !== layer)
      let redone = canvas.translationPreview!
      let scale = display.pixelsWide / Int(bounds.width)
      @MainActor func labelPixel() -> CGFloat {
        display.colorAt(x: 368 * scale, y: (650 - 436) * scale)!.usingColorSpace(.sRGB)!.redComponent
      }
      precondition(labelPixel() > 0.9)
      options.ink = .black
      options.area.insert(.shape)
      canvas.apply(options)
      click(.shape)
      drag(CGPoint(x: 344, y: 405), CGPoint(x: 375, y: 467))
      canvas.cacheDisplay(in: bounds, to: display)
      precondition(canvas.translationPreview === redone && labelPixel() < 0.1,
                   "A new cover must paint above the preview labels")
      click(.undo)
      canvas.cacheDisplay(in: bounds, to: display)
      precondition(canvas.translationPreview === redone && labelPixel() > 0.9)
      click(.redo)
      canvas.cacheDisplay(in: bounds, to: display)
      precondition(canvas.translationPreview === redone && labelPixel() < 0.1)
      print("PASS · long translation previews reuse a display layer, keep paint order and preserve full OCR and export pixels")
      let current = canvas.ocrSelection()!.prepare!
      canvas.clearSelection()
      precondition(canvas.blurPreviews.isEmpty && canvas.translationPreview == nil && canvas.longPixelSize == nil)
      let stale = try? await current()
      precondition(stale == nil, "A stale long capture must not reach recognition")

      let recall = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: 1, windowNumber: panel.windowNumber, context: nil, characters: ",",
        charactersIgnoringModifiers: ",", isARepeat: false, keyCode: 43)!
      @MainActor func checkMoveCursor(at point: CGPoint) {
        let previous = NSCursor.current
        defer { previous.set() }
        canvas.mouseMoved(with: NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
          timestamp: 1, windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
          clickCount: 0, pressure: 0)!)
        precondition(NSCursor.current === NSCursor.openHand, "A replay has no resize handles")
      }
      // On an odd-sized canvas, the center lies halfway between whole
      // points. Both axes must remain hittable at 1× even at extreme zoom.
      panel.setContentSize(CGSize(width: 721, height: 601))
      let center = CGPoint(x: 360, y: 300)
      for (width, height) in [(48, 32_000), (32_000, 48)] {
        let thin = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        canvas.installLong(NSImage(cgImage: thin.makeImage()!, size: CGSize(width: width, height: height)), inspect: false)
        for replay in [false, true] {
          if replay { canvas.keyDown(with: recall) }
          checkMoveCursor(at: center)
          click(.pen)
          drag(width < height ? CGPoint(x: 360, y: 200) : CGPoint(x: 200, y: 300), center)
          precondition(canvas.ocrSelection()?.redactions.savedBoxes.count == 1,
                       "Drawing on a scaled image must not clear the selection")
          canvas.clearSelection()
        }
      }
      panel.setContentSize(bounds.size)
      print("PASS · thin images stay selectable with a move cursor after capture and recall")

      // Flattening marks and reopening the in-memory image in either editor
      // must preserve the full raster, inherited masks and background work.
      let history = CaptureEditor()
      let flattened = exported!
      history.remember(flattened)
      canvas.recent = history.recent
      canvas.keyDown(with: recall)
      let pin = CGRect(x: 340, y: 90, width: 40, height: 470)
      for isPin in [false, true] {
        if isPin {
          canvas.editPin(flattened, in: pin)
          checkMoveCursor(at: CGPoint(x: pin.minX + 1, y: pin.midY))
        }
        let limit = Date(timeIntervalSinceNow: 3)
        while canvas.longPreview == nil && Date() < limit { try! await Task.sleep(for: .milliseconds(5)) }
        precondition(canvas.longPreview != nil && canvas.blurPreviews.isEmpty)
        options.smooth = false
        canvas.apply(options)
        click(.mosaic)
        drag(CGPoint(x: 345, y: 110), CGPoint(x: 375, y: 510))
        let next = canvas.ocrSelection()!
        precondition(next.redactions.savedBoxes.count == 6 && next.redactions.overlaps(inherited))
        let actual = try! await next.prepare!()
        exported = nil
        click(.copy)
        precondition(next.redactions.savedBoxes == CaptureRedactions.of(exported).savedBoxes)
        compare(actual, exported!.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
      }
      // Same dimensions and pixels alone do not prove provenance. Arbitrary
      // pins can carry orientation metadata or alternate representations.
      let other = NSImage(cgImage: expected, size: flattened.size)
      CaptureRedactions.excludeAll.attach(to: other)
      canvas.editPin(other, in: pin)
      click(.pen)
      drag(CGPoint(x: 350, y: 310), CGPoint(x: 370, y: 340))
      let imported = canvas.ocrSelection()!
      precondition(imported.prepare == nil && imported.redactions.overlaps(inherited))
      precondition(canvas.longPreview == nil && canvas.longPixelSize == nil && board.changeCount == generation)
      print("PASS · long screenshot history and pins preserve preview, pixelated OCR and export exclusions")
      finished = true
    }
    let deadline = Date(timeIntervalSinceNow: 10)
    while !finished && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    precondition(finished)
    print("PASS · marked long OCR matches exported pixels and inherited masks across cancellation and retry")
  }

  @MainActor private static func checkShelfButton() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let generation = board.changeCount
    for width in [320, 470, 500, 800] {
      let frame = CGRect(x: 0, y: 0, width: width, height: 360)
      let panel = TestPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
      let canvas = CaptureCanvas(frame: frame)
      panel.contentView = canvas
      canvas.copyBoard = board
      canvas.source = NSImage(size: frame.size, flipped: false) { rect in
        NSColor.white.setFill()
        rect.fill()
        return true
      }
      var result: CaptureEditor.Result?
      canvas.complete = { result = $0 }
      func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags) {
        canvas.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero,
          modifierFlags: flags, timestamp: 1, windowNumber: panel.windowNumber, context: nil,
          characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!)
      }
      key(0, "a", .command)
      let primary: [CaptureEditor.Action] = [
        .tools, .shape, .arrow, .mosaic, .text, .undo, .cancel, .shelf, .pin, .save, .copy,
      ]
      let actions = CaptureEditor.Action.allCases
      precondition(actions.filter { !canvas.button($0).isEmpty }.count == primary.count)
      precondition(primary.allSatisfy { canvas.button($0).width >= 25 })
      func toggleMore() {
        let more = canvas.button(.tools)
        canvas.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown,
          location: CGPoint(x: more.midX, y: more.midY), modifierFlags: [], timestamp: 1,
          windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
      }
      toggleMore()
      let buttons = actions.map { canvas.button($0) }
      precondition(buttons.allSatisfy { !$0.isEmpty && frame.contains($0) })
      for (i, button) in buttons.enumerated() {
        precondition(!buttons.dropFirst(i + 1).contains(where: { button.intersects($0) }))
      }
      toggleMore()
      precondition(!canvas.toolsOpen && result == nil)
      let shelf = canvas.button(.shelf)
      let center = CGPoint(x: shelf.midX, y: shelf.midY)
      let tip = canvas.view(canvas, stringForToolTip: 0, point: center, userData: nil)
      precondition(tip.contains("放入暂存") && tip.contains("⌘↩"))
      canvas.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: center, modifierFlags: [],
        timestamp: 1, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
      guard case .finish(let image, .shelf) = result else { fatalError("Missing shelf button") }
      precondition(image.size == frame.size && canvas.copyGeneration == nil)
      key(36, "\r", [])
      guard case .finish(_, .copy) = result else { fatalError("Return must still copy") }
      key(36, "\r", .command)
      guard case .finish(_, .shelf) = result else { fatalError("Command-Return must send to shelf") }
      precondition(board.changeCount == generation)
    }
    print("PASS · narrow screenshot toolbars fit, shelf click and Return shortcuts have distinct destinations")
  }

  @MainActor static func main() {
    _ = NSApplication.shared
    checkCaptureDisplays()
    checkShelfButton()
    checkScrollViewports()
    _ = NSApplication.shared
    do {
      let canvas = CaptureCanvas(frame: CGRect(x: 0, y: 0, width: 720, height: 650))
      let pages = (1...8).map { NSImage(size: CGSize(width: 64, height: 64 * $0)) }
      for image in pages { canvas.installLong(image, inspect: false) }
      precondition(canvas.recent.count == 5 && zip(canvas.recent, pages.reversed()).allSatisfy { $0 === $1 })
      canvas.clearSelection()
      print("PASS · repeated long captures retain only the five newest pages in the editor")
    }
    checkRedactions()
    checkLongOCR()
    // Exercise both source densities regardless of the connected display.
    for scale: CGFloat in [1, 2] { checkMarkedLongBitmap(sourceScale: scale) }
    for separator in ["\n", "\r", "\r\n", "\u{b}", "\u{c}", "\u{85}", "\u{2028}", "\u{2029}"] {
      let prefix = "🌊" + separator + "中文" + separator
      let pasted = prefix + "超长👩‍💻"
      let parts = CaptureOCRView.translationRows(pasted, count: 3)!
      precondition(parts.map(String.init) == ["🌊", "中文", "超长👩‍💻"])
      let row = parts[2]
      precondition(NSRange(row.startIndex..<row.endIndex, in: row.base)
        == NSRange(location: prefix.utf16.count, length: "超长👩‍💻".utf16.count))
      precondition(CaptureOCRView.translationRows(pasted, count: 2) == nil)
      precondition(CaptureOCRView.translationRows(pasted, count: 4) == nil)
      precondition(CaptureOCRView.translationRows(prefix + "\u{200b} ", count: 3) == nil)
      precondition(CaptureOCRView.translationRows(prefix, count: 3) == nil)
    }
    precondition(CaptureOCRView.translationRows(String(repeating: "a\n", count: 1_000_000), count: 1) == nil)
    let veryLong = String(repeating: "长", count: 100_001)
    precondition(CaptureOCRView.translationRows(veryLong, count: 1)?.first == veryLong[...])
    print("PASS · translation edits preserve Unicode row ranges and reject extra or invisible rows")
    checkTranslationBounds()
    let bounds = CGRect(x: 0, y: 0, width: 1000, height: 560)
    let panel = TestPanel(
      contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    let canvas = CaptureCanvas(frame: bounds)
    panel.contentView = canvas
    canvas.source = NSImage(size: bounds.size, flipped: false) { rect in
      NSColor.white.setFill()
      rect.fill()
      NSColor.black.setFill()
      CGRect(x: 200, y: 200, width: 150, height: 150).fill()
      return true
    }
    let probe = canvas.source.cgImage(forProposedRect:nil, context:nil, hints:nil)!
    func surface(_ rect: CGRect, sharing: Int) -> [String: Any] {
      [kCGWindowBounds as String: rect.dictionaryRepresentation,
       kCGWindowSharingState as String: sharing, kCGWindowLayer as String: 0]
    }
    let screen = CGRect(x: -1000, y: 40, width: 1000, height: 560)
    let protected = surface(CGRect(x: -990, y: 60, width: 300, height: 200), sharing: 0)
    let front = surface(CGRect(x: -950, y: 100, width: 60, height: 60), sharing: 1)
    let hidden = CapturePrivacy.visibleBlocks([front, protected], display: screen)
    precondition((try? CapturePrivacy.visibleWindows(nil)) == nil)
    var unknown = protected
    unknown.removeValue(forKey: kCGWindowSharingState as String)
    precondition(!CapturePrivacy.visibleBlocks([unknown], display: screen).isEmpty)
    let appeared = CapturePrivacy.captureBlocks(before: [front], after: [front, protected], display: screen)
    let closed = CapturePrivacy.captureBlocks(before: [front, protected], after: [front], display: screen)
    precondition(appeared == hidden && closed == hidden)
    let moved = surface(CGRect(x: -630, y: 60, width: 300, height: 200), sharing: 0)
    let positions = CapturePrivacy.captureBlocks(before: [protected], after: [moved], display: screen)
    precondition(positions.count == 2 && positions[0].minX == 10 && positions[1].minX == 370)
    print("PASS · per-display privacy checks cover protected windows before and after capture")
    let protectedArea = CapturePrivacy.visibleBlocks([protected], display: screen)
    for level in [NSWindow.Level.floating, .modalPanel, .popUpMenu, .screenSaver] {
      var panel = protected
      panel[kCGWindowLayer as String] = level.rawValue
      precondition(CapturePrivacy.captureBlocks(before: [], after: [panel, front], display: screen) == protectedArea)
      panel[kCGWindowAlpha as String] = 0.0
      precondition(CapturePrivacy.visibleBlocks([panel], display: screen).isEmpty)
      panel[kCGWindowAlpha as String] = 1.0
      panel[kCGWindowSharingState as String] = 1
      precondition(CapturePrivacy.visibleBlocks([panel], display: screen).isEmpty)
      precondition(CapturePrivacy.visibleBlocks([panel, protected], display: screen) == protectedArea)
    }
    print("PASS · non-shareable floating panels are masked and shareable overlays cannot erase masks")
    precondition(hidden.reduce(0) { $0 + $1.width * $1.height } == 56400)
    precondition(CapturePrivacy.visibleBlocks([surface(screen, sharing: 1), protected], display: screen).isEmpty)
    let safe = try! CapturePrivacy.masked(probe, size: bounds.size, blocks: hidden)
    let bitmapSafe = NSBitmapImageRep(cgImage: safe)
    let ratio = CGFloat(safe.width) / bounds.width
    func brightness(_ x: Int, _ y: Int) -> CGFloat {
      bitmapSafe.colorAt(x: Int(CGFloat(x)*ratio), y: Int(CGFloat(y)*ratio))!.usingColorSpace(.deviceRGB)!.redComponent
    }
    precondition(brightness(20, 30) < 0.3 && brightness(70, 80) > 0.9 && brightness(20, 400) > 0.9)
    print("PASS · non-shareable surfaces masked below foreground windows on secondary displays")
    let dark = CaptureCanvas.translationBackground(probe,box:CGRect(x:0.22,y:0.4,width:0.08,height:0.15))
    let light = CaptureCanvas.translationBackground(probe,box:CGRect(x:0.65,y:0.4,width:0.08,height:0.15))
    precondition(dark.redComponent < 0.05 && light.redComponent > 0.95)
    // The fallback is also used by the brightness calculation, which requires RGB.
    let fallback = CaptureCanvas.translationBackground(probe, box: CGRect(x: 2, y: 0.2, width: 0.5, height: 0.5))
    precondition(fallback.redComponent == 1 && fallback.greenComponent == 1 && fallback.blueComponent == 1)
    print("PASS · out-of-image translation sampling uses an RGB fallback")
    func mouse(_ type: NSEvent.EventType, _ x: Int, _ y: Int) {
      let e = NSEvent.mouseEvent(
        with: type, location: CGPoint(x: x, y: y), modifierFlags: [], timestamp: 1,
        windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
      switch type {
      case .leftMouseDown: canvas.mouseDown(with: e)
      case .leftMouseUp: canvas.mouseUp(with: e)
      default: canvas.mouseDragged(with: e)
      }
    }
    func click(_ action: CaptureEditor.Action) {
      if action != .tools && !canvas.toolsOpen && canvas.button(action).isEmpty { click(.tools) }
      let rect = canvas.button(action)
      precondition(!rect.isEmpty && canvas.bounds.contains(rect))
      mouse(.leftMouseDown, Int(rect.midX), Int(rect.midY))
      mouse(.leftMouseUp, Int(rect.midX), Int(rect.midY))
    }
    var result: CaptureEditor.Result?
    canvas.complete = { result = $0 }
    precondition(canvas.helpRows.first?.1.contains("拖动框选") == true)
    mouse(.leftMouseDown, 910, 124)
    mouse(.leftMouseDragged, 100, 460)
    mouse(.leftMouseUp, 100, 460)
    precondition(result == nil)
    precondition(canvas.helpRows.first?.1 == "复制选区")
    precondition(canvas.helpRows.contains { $0.0 == ["⌘", "↩"] && $0.1.contains("暂存") })
    let preview = canvas.bitmapImageRepForCachingDisplay(in: bounds)!
    canvas.cacheDisplay(in: bounds, to: preview)
    if CommandLine.arguments.contains("--preview") {
      try! preview.representation(using: .png, properties: [:])!.write(
        to: URL(fileURLWithPath: ".build/CaptureEditorPreview.png"))
    }
    let scale = Int(panel.backingScaleFactor)
    // The selection stays bright and the rest of the screen dims.
    precondition(preview.colorAt(x: 400 * scale, y: 200 * scale)!.redComponent > 0.95)
    precondition(preview.colorAt(x: 20 * scale, y: 200 * scale)!.redComponent < 0.6)
    click(.arrow)
    mouse(.leftMouseDown, 150, 200)
    mouse(.leftMouseUp, 400, 350)
    func checkCopy(annotated: Bool) {
      result = nil
      click(.copy)
      guard case .finish(let image, .copy) = result else { fatalError("Expected copy") }
      precondition(image.size == NSSize(width: 810, height: 336))
      let rep = image.representations[0] as! NSBitmapImageRep
      precondition(rep.pixelsWide == 810 * scale && rep.pixelsHigh == 336 * scale)
      let center = rep.colorAt(x: 175 * scale, y: 185 * scale)!
      precondition(annotated ? center.redComponent > 0.7 : center.redComponent < 0.1)
      let corner = rep.colorAt(x: 0, y: 0)!
      precondition(corner.redComponent > 0.95 && corner.greenComponent > 0.95)
    }
    checkCopy(annotated: true)
    click(.undo)
    checkCopy(annotated: false)
    click(.redo)
    checkCopy(annotated: true)
    mouse(.leftMouseDown, 100, 460)
    mouse(.leftMouseUp, 110, 440)
    click(.save)
    guard case .finish(let resized, .save) = result else { fatalError("Expected save") }
    precondition(resized.size == NSSize(width: 800, height: 316))
    canvas.clearSelection()
    result = nil
    canvas.pinOnReturn = true
    mouse(.leftMouseDown, 30, 30)
    mouse(.leftMouseUp, 130, 90)
    precondition(result == nil, "Selecting a pin must leave the toolbar open")
    precondition(canvas.helpRows.first?.1 == "置顶贴图")
    key(36, "\r")
    guard case .finish(let pinned, .pin) = result else { fatalError("Expected pin") }
    precondition(pinned.size == NSSize(width: 100, height: 60))
    canvas.clearSelection()
    result = nil
    key(0, "a", .command)
    precondition(result == nil)
    key(17, "t", .command)
    guard case .finish(let allPinned, .pin) = result else { fatalError("pin full screen") }
    precondition(allPinned.size == bounds.size)
    canvas.clearSelection()
    result = nil
    canvas.windows = [CGRect(x: 100, y: 124, width: 810, height: 336)]
    canvas.mouseMoved(
      with: NSEvent.mouseEvent(
        with: .mouseMoved, location: CGPoint(x: 200, y: 200), modifierFlags: [], timestamp: 1,
        windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
    )
    func insideLeftHandle() -> NSColor {
      let image = canvas.bitmapImageRepForCachingDisplay(in: bounds)!
      canvas.cacheDisplay(in: bounds, to: image)
      // Two points inside the left edge, clear of both border strokes.
      return image.colorAt(x: 102 * scale, y: (560 - 292) * scale)!.usingColorSpace(.sRGB)!
    }
    let candidate = insideLeftHandle()
    precondition(min(candidate.redComponent, candidate.greenComponent, candidate.blueComponent) > 0.95)
    precondition(canvas.button(.tools).isEmpty)
    key(49, " ")
    let selected = insideLeftHandle()
    precondition(min(selected.redComponent, selected.greenComponent, selected.blueComponent) < 0.9)
    print("PASS · hovering shows an outline only, selecting a window enables resize handles")
    precondition(result == nil)
    click(.arrow)
    mouse(.leftMouseDown, 150, 200)
    mouse(.leftMouseUp, 400, 350)
    precondition(result == nil)
    click(.pin)
    guard case .finish(let markedPin, .pin) = result else { fatalError("pin toolbar") }
    precondition(markedPin.size == NSSize(width: 810, height: 336))
    canvas.windows = []
    canvas.pinOnReturn = false
    print("PASS · pin selection waits for toolbar, annotation, pin button, Return and Command-T")
    func select() {
      canvas.clearSelection()
      result = nil
      mouse(.leftMouseDown, 100, 460)
      mouse(.leftMouseUp, 910, 124)
    }
    func output() -> NSBitmapImageRep {
      click(.copy)
      guard case .finish(let image, .copy) = result else { fatalError("copy") }
      return image.representations[0] as! NSBitmapImageRep
    }
    func sample(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) -> NSColor {
      image.colorAt(x: (x - 100) * scale, y: (460 - y) * scale)!.usingColorSpace(.sRGB)!
    }
    func stroke(_ button: CaptureEditor.Action) {
      click(button)
      mouse(.leftMouseDown, 150, 200)
      mouse(.leftMouseDragged, 275, 275)
      mouse(.leftMouseUp, 400, 350)
    }
    func key(_ code: UInt16, _ value: String, _ flags: NSEvent.ModifierFlags = []) {
      canvas.keyDown(
        with: NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: flags,
          timestamp: 1, windowNumber: panel.windowNumber, context: nil, characters: value,
          charactersIgnoringModifiers: value, isARepeat: false, keyCode: code)!)
    }
    select()
    stroke(.shape)
    let rectangle = output()
    precondition(sample(rectangle, 150, 275).greenComponent < 0.65)
    precondition(sample(rectangle, 275, 275).redComponent < 0.1)
    select()
    stroke(.pen)
    precondition(sample(output(), 275, 275).redComponent > 0.8)
    click(.eraser)
    mouse(.leftMouseDown, 275, 275)
    mouse(.leftMouseUp, 275, 275)
    precondition(sample(output(), 275, 275).redComponent < 0.1)
    select()
    stroke(.marker)
    let highlight = sample(output(), 275, 275)
    precondition(highlight.redComponent > 0.2 && highlight.redComponent < 0.8)
    select()
    stroke(.mosaic)
    let mosaic = output()
    precondition(
      (194...207).contains { x in
        let c = sample(mosaic, x, 270).redComponent
        return c > 0.01 && c < 0.99
      }, "Mosaic should mix the black and white boundary")
    select()
    click(.text)
    mouse(.leftMouseDown, 260, 275)
    guard let input = canvas.subviews.first as? NSTextView else { fatalError("text input") }
    let editor = input
    let emptyWidth = input.frame.width
    editor.insertText("ABC中文", replacementRange: NSRange(location: NSNotFound, length: 0))
    precondition(editor.string == "ABC中文" && editor.frame.width > emptyWidth)
    let singleHeight = editor.frame.height
    let firstLine = editor.frame
    let edgeX = Int(firstLine.midX)
    let edgeY = Int(firstLine.maxY) + 6
    mouse(.leftMouseDown, edgeX, edgeY)
    mouse(.leftMouseUp, edgeX + 46, edgeY - 27)
    precondition(
      editor.frame == firstLine.offsetBy(dx: 46, dy: -27) && panel.firstResponder === editor)
    mouse(.leftMouseDown, edgeX + 46, edgeY - 27)
    mouse(.leftMouseUp, edgeX, edgeY)
    precondition(editor.frame == firstLine)
    func inputKey(_ code: UInt16, _ chars: String) {
      panel.sendEvent(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
          windowNumber: panel.windowNumber, context: nil, characters: chars,
          charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!)
    }
    inputKey(36, "\r")
    precondition(input.string == "ABC中文\n" && input.frame.height > singleHeight)
    precondition(editor.frame.minX == firstLine.minX && editor.frame.width == firstLine.width)
    editor.insertText("第二行", replacementRange: NSRange(location: NSNotFound, length: 0))
    precondition(editor.string == "ABC中文\n第二行")
    inputKey(53, "\u{1b}")
    precondition(input.superview == nil && panel.firstResponder === canvas)
    let multiline = output()
    precondition(
      (260...303).contains { x in
        (248...263).contains { y in sample(multiline, x, y).redComponent > 0.6 }
      })
    select()
    click(.text)
    mouse(.leftMouseDown, 260, 275)
    let single = canvas.subviews.first as! NSTextView
    single.insertText("ABC中文", replacementRange: NSRange(location: NSNotFound, length: 0))
    inputKey(53, "\u{1b}")
    let textKnob = CGPoint(x: single.frame.midX, y: single.frame.maxY + 20)
    let text = output()
    precondition(
      sample(text, Int(textKnob.x), Int(textKnob.y)).blueComponent < 0.1,
      "Handle leaked into output")
    precondition(
      (260...300).contains { x in
        (264...285).contains { y in sample(text, x, y).redComponent > 0.6 }
      })
    // Restore active text handles with a click, rotate and delete.
    mouse(.leftMouseDown, 265, 272)
    mouse(.leftMouseUp, 265, 272)
    mouse(.leftMouseDown, Int(textKnob.x), Int(textKnob.y))
    mouse(.leftMouseUp, 320, 274)
    key(51, "")
    let deleted = output()
    precondition((260...300).allSatisfy { x in sample(deleted, x, 274).redComponent < 0.1 })
    select()
    click(.text)
    mouse(.leftMouseDown, 420, 275)
    let ime = canvas.subviews.first as! NSTextView
    let current = NSRange(location: NSNotFound, length: 0)
    for (prefix, dx) in [("我", 24), ("你好", 39), ("你好世界", 68), ("你好世界\n", 9)] {
      ime.string = prefix
      ime.setSelectedRange(NSRange(location: (prefix as NSString).length, length: 0))
      ime.setMarkedText(
        "ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: current)
      let screen = panel.convertToScreen(ime.convert(ime.bounds, to: nil))
      let anchor = ime.firstRect(forCharacterRange: ime.markedRange(), actualRange: nil)
      precondition(
        anchor.minX == screen.minX.rounded() + CGFloat(dx),
        "Unexpected anchor for \(prefix): \(anchor) vs \(screen)")
      ime.unmarkText()
    }
    ime.string = ""
    ime.setMarkedText(
      "nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: current)
    precondition(ime.hasMarkedText())
    let anchor = ime.firstRect(forCharacterRange: NSRange(location: 0, length: 1), actualRange: nil)
    let screenFrame = panel.convertToScreen(ime.convert(ime.bounds, to: nil))
    precondition(anchor.minX == screenFrame.minX.rounded() + 9)
    precondition(anchor.minY == screenFrame.maxY - 20)
    precondition(ime.firstRect(forCharacterRange: ime.markedRange(), actualRange: nil) == anchor)
    let original = ime.frame
    precondition(original.width > 25, "Pinyin should expand before candidate selection")
    let handleX = Int(original.maxX + 7)
    let handleY = Int(original.minY - 7)
    mouse(.leftMouseDown, handleX, handleY)
    mouse(.leftMouseUp, handleX + 25, handleY - 10)
    precondition(ime.hasMarkedText() && panel.firstResponder === ime)
    precondition(ime.frame.width > original.width && abs(ime.frame.midX - original.midX) < 1)
    ime.insertText("你好", replacementRange: current)
    precondition(ime.string == "你好" && !ime.hasMarkedText())
    ime.insertText("！", replacementRange: current)
    precondition(ime.string == "你好！")
    let fontAfter = ime.textStorage!.attribute(.font, at: 2, effectiveRange: nil) as! NSFont
    precondition(fontAfter.pointSize > 14)
    inputKey(53, "\u{1b}")
    print("PASS · marked text, centered resize, candidate replacement and continued editing")
    select()
    click(.pin)
    guard case .finish(_, .pin) = result else { fatalError("pin") }
    click(.cancel)
    guard case .cancel = result else { fatalError("cancel") }
    select()
    key(36, "\r", .command)
    guard case .finish(_, .shelf) = result else { fatalError("shelf") }
    key(1, "s", [.shift, .command])
    guard case .finish(_, .quickSave) = result else { fatalError("quick save") }
    key(124, "", .control)
    precondition(output().pixelsWide == 810 * scale + 1)
    key(124, "", .shift)
    precondition(output().pixelsWide == 810 * scale)
    canvas.clearSelection()
    canvas.windows = [CGRect(x: 50, y: 50, width: 320, height: 180)]
    canvas.controlAt = { p, _ in
      p.x < 100
        ? CGRect(x: 70, y: 55, width: 180, height: 125)
        : CGRect(x: 100, y: 75, width: 80, height: 22)
    }
    func inspect(_ flags: NSEvent.ModifierFlags, x: Int = 120) {
      canvas.flagsChanged(
        with: NSEvent.keyEvent(
          with: .flagsChanged, location: CGPoint(x: x, y: 90), modifierFlags: flags, timestamp: 1,
          windowNumber: panel.windowNumber, context: nil, characters: "",
          charactersIgnoringModifiers: "", isARepeat: false, keyCode: 59)!)
      RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }
    let trigger = CaptureShortcut([.control, .option], pressed: [.control, .option], needsDismissal: false)
    precondition(trigger.activeModifiers([.control, .option, .shift]) == .shift)
    canvas.shortcut = trigger
    // Releasing Option first must not shrink the window to an inner control.
    inspect(.control)
    mouse(.leftMouseDown, 120, 90)
    mouse(.leftMouseUp, 120, 90)
    key(36, "\r")
    guard case .finish(let initialWindow, .copy) = result else { fatalError("Missing initial window") }
    precondition(initialWindow.size == NSSize(width: 320, height: 180))
    canvas.clearSelection()
    result = nil
    inspect([])
    precondition(trigger.activeModifiers(.option) == .option)
    inspect(.control, x: 85)
    inspect(.control)
    mouse(.leftMouseDown, 120, 90)
    mouse(.leftMouseUp, 120, 90)
    key(36, "\r")
    guard case .finish(let controlImage, .copy) = result else { fatalError("control") }
    precondition(controlImage.size == NSSize(width: 80, height: 22))
    print("PASS · shortcut release keeps window selection stable and a fresh Control press selects a control")
    canvas.shortcut = nil
    canvas.clearSelection()
    inspect([])
    mouse(.leftMouseDown, 120, 90)
    mouse(.leftMouseUp, 120, 90)
    key(36, "\r")
    guard case .finish(let snapped, .copy) = result else { fatalError("snap") }
    precondition(snapped.size == NSSize(width: 320, height: 180))
    canvas.clearSelection()
    canvas.recent = [snapped]
    key(43, ",")
    key(36, "\r")
    guard case .finish(let replay, .copy) = result else { fatalError("history") }
    precondition(replay === snapped)
    key(47, ".")
    select()
    click(.arrow)
    key(48, "\t")
    mouse(.leftMouseDown, 150, 200)
    mouse(.leftMouseUp, 150, 200)
    mouse(.leftMouseDown, 400, 350)
    mouse(.leftMouseUp, 400, 350)
    precondition(sample(output(), 275, 275).redComponent > 0.7)
    if CommandLine.arguments.contains("--preview") {
      let actions: [CaptureEditor.Action] = [.shape, .arrow, .pen, .marker, .mosaic, .text, .eraser]
      let row = CGRect(x: canvas.bounds.maxX - 580, y: 40, width: 580, height: 82)
      let strip = NSImage(size: NSSize(width: row.width, height: CGFloat(actions.count) * row.height))
      strip.lockFocus()
      for (i, action) in actions.enumerated() {
        select()
        click(action)
        let rep = canvas.bitmapImageRepForCachingDisplay(in: row)!
        canvas.cacheDisplay(in: row, to: rep)
        let y = CGFloat(actions.count - 1 - i) * row.height
        rep.draw(in: CGRect(origin: CGPoint(x: 0, y: y), size: row.size))
      }
      strip.unlockFocus()
      let data = NSBitmapImageRep(data: strip.tiffRepresentation!)!.representation(
        using: .png, properties: [:])!
      try! data.write(to: URL(fileURLWithPath: ".build/Toolbars.png"))
    }
    select()
    click(.shape)
    func option(_ offset: Int) {
      let x = Int(canvas.palette.minX) + offset, y = Int(canvas.palette.midY)
      mouse(.leftMouseDown, x, y)
      mouse(.leftMouseUp, x, y)
    }
    option(48)  // fill
    option(117)  // ellipse
    mouse(.leftMouseDown, 150, 200)
    mouse(.leftMouseUp, 400, 350)
    let solid = output()
    precondition(sample(solid, 275, 275).redComponent > 0.8)
    precondition(sample(solid, 155, 201).greenComponent > 0.9)
    click(.eraser)
    mouse(.leftMouseDown, 260, 245)
    mouse(.leftMouseUp, 290, 315)
    let partlyErased = output()
    precondition(sample(partlyErased, 275, 275).redComponent < 0.1)
    precondition(sample(partlyErased, 315, 275).redComponent > 0.8)
    click(.undo)
    precondition(sample(output(), 275, 275).redComponent > 0.8)
    click(.redo)
    precondition(sample(output(), 275, 275).redComponent < 0.1)
    // A rotated eraser restores the original pixels inside the rotated mask only.
    select()
    click(.shape)
    mouse(.leftMouseDown, 150, 200)
    mouse(.leftMouseUp, 400, 350)
    click(.eraser)
    mouse(.leftMouseDown, 260, 245)
    mouse(.leftMouseUp, 290, 315)
    mouse(.leftMouseDown, 275, 331)
    mouse(.leftMouseDragged, 331, 280)
    mouse(.leftMouseUp, 331, 280)
    let rotated = output()
    precondition(sample(rotated, 303, 280).redComponent < 0.1)
    precondition(sample(rotated, 275, 305).redComponent > 0.8)
    select()
    key(124, "", .command)
    precondition(output().pixelsWide == 810 * scale + 1)
    key(0, "a", .command)
    key(36, "\r")
    guard case .finish(let full, .copy) = result else { fatalError("full display") }
    precondition(full.size == bounds.size)
    select()
    click(.mosaic)
    option(161)
    precondition(canvas.options.mosaicSize == 24)
    option(84)
    precondition(canvas.options.smooth && canvas.options.blurSize == 6)
    option(108)
    precondition(canvas.options.blurSize == 3)
    option(136)
    let blurStrength = canvas.options.blurSize
    option(84)
    precondition(!canvas.options.smooth && canvas.options.mosaicSize == 24)
    option(84)
    precondition(canvas.options.blurSize == blurStrength)
    mouse(.leftMouseDown, 150, 225)
    mouse(.leftMouseUp, 290, 330)
    let blurred = output()
    let gray = sample(blurred, 200, 270).redComponent
    precondition(gray > 0.1 && gray < 0.95)
    precondition(sample(blurred, 200, 210).redComponent < 0.1)
    let other = CaptureCanvas(frame: bounds)
    other.apply(canvas.options)
    precondition(other.options.blurSize == blurStrength && other.options.smooth)
    var rendered = Set<Data>()
    for style in CaptureCanvas.LineStyle.allCases {
      select()
      var options = canvas.options
      options.style = style
      canvas.apply(options)
      stroke(.arrow)
      let data = output().representation(using: .png, properties: [:])!
      precondition(rendered.insert(data).inserted, "Duplicate arrow drawing")
    }
    select()
    click(.arrow)
    option(122)
    precondition(canvas.options.style == .line)
    key(48, "\t")
    precondition(canvas.options.style == canvas.options.lastArrow)
    select()
    click(.text)
    if !canvas.options.bold { option(15) }
    option(45)
    option(80)
    precondition(canvas.options.bold && canvas.options.italic && canvas.options.outlined)
    print(
      "PASS · rotated eraser, full display, keyboard adjustment, independent blur and mosaic, four line styles, text options"
    )
    let pins = PinnedPictures()
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("#22AAFF", forType: .string)
    guard let color = PinnedPictures.clipboardImage(board) else { fatalError("swatch") }
    precondition(color.size.height > 100)
    board.clearContents()
    board.setString("Example", forType: .string)
    precondition(PinnedPictures.clipboardImage(board)!.size.height < color.size.height)
    precondition(pins.pin(snapped))
    let pin = pins.windows[0]
    func pinKey(_ character: String, flags: NSEvent.ModifierFlags = [], code: UInt16 = 0) {
      pin.sendEvent(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1,
          windowNumber: pin.windowNumber, context: nil, characters: character,
          charactersIgnoringModifiers: character,
          isARepeat: false, keyCode: code)!)
    }
    precondition(pin.firstResponder === pin.contentView)
    let visible = pin.screen!.visibleFrame
    let otherDisplay = CGRect(x: -1440, y: 132, width: 1440, height: 860)
    for frame in [
      CGRect(x: -1440, y: 132, width: 32, height: 24),
      CGRect(x: -60, y: 880, width: 52, height: 100),
      CGRect(x: -920, y: 310, width: 320, height: 260),
      otherDisplay,
    ] {
      let origin = PinnedPictures.Picture.toolOrigin(image: frame, visible: otherDisplay)
      let bar = CGRect(origin: origin, size: CGSize(width: 334, height: 36))
      precondition(otherDisplay.contains(bar))
      if frame != otherDisplay { precondition(!frame.intersects(bar)) }
      let size = CGSize(width: 188, height: 32)
      let hint = CGRect(origin: PinnedPictures.Picture.hintOrigin(
        image: frame, visible: otherDisplay, size: size), size: size)
      precondition(otherDisplay.contains(hint) && !hint.intersects(bar))
      if frame != otherDisplay { precondition(!frame.intersects(hint)) }
    }
    do {
      guard let tools = pin.childWindows?.first(where: { $0.title == "贴图工具栏" }),
            let container = tools.contentView else { fatalError("missing pin toolbar") }
      let buttons = container.subviews.compactMap { $0 as? NSButton }
      precondition(tools.isVisible && !tools.canBecomeKey && buttons.count == 9)
      precondition(buttons.allSatisfy { container.bounds.contains($0.frame) && $0.action != nil })
      precondition(buttons.filter { $0.image == nil }.map(\.title) == ["100%"])
      buttons[0].performClick(nil)
      precondition(pin.frame.width == 288 && buttons[1].title == "90%")
      buttons[1].performClick(nil)
      precondition(pin.frame.width == 320)
      buttons[4].performClick(nil)
      precondition(!tools.isVisible && tools.parent == nil)
      pinKey("", code: 53)
      precondition(tools.isVisible && tools.parent === pin)
      if CommandLine.arguments.contains("--preview"),
         let bitmap = container.bitmapImageRepForCachingDisplay(in: container.bounds) {
        container.cacheDisplay(in: container.bounds, to: bitmap)
        try! bitmap.representation(using: .png, properties: [:])!.write(
          to: URL(fileURLWithPath: ".build/RefinePin.png"))
      }
      print("PASS · non-key pin controls, actual size, crop return and edge placement")
    }
    let nearEdge = CGRect(x: visible.minX + 5, y: visible.midY - 90, width: 320, height: 180)
    precondition(pin.snappedOrigin(nearEdge).x == visible.minX)
    precondition(pin.snappedOrigin(nearEdge.offsetBy(dx: 1, dy: 0)).x == visible.minX + 6)
    let savedFrame = pin.frame
    pinKey("", code: 123)
    pinKey("", code: 126)
    precondition(pin.frame == savedFrame.offsetBy(dx: -1, dy: 1))
    pinKey("", code: 124)
    pinKey("", code: 125)
    precondition(pin.frame == savedFrame)
    pinKey("", code: 83)
    precondition(pin.frame.width == 180)
    pinKey("", code: 19)
    pinKey("", code: 78)
    precondition(pin.frame.width == 288)
    pinKey("", code: 24)
    precondition(pin.frame.width == 320)
    pinKey("1")
    precondition(pin.frame.width == 180)
    pinKey("2")
    precondition(pin.frame.width == 320)
    pinKey("3")
    pinKey("4")
    precondition(pin.copyImage(to: board) && NSImage(pasteboard: board) != nil)
    pinKey("-", flags: .command)
    precondition(pin.alphaValue < 1)
    pinKey("-")
    precondition(
      pin.frame.width < 320,
      "width \(pin.frame.width) picture \((pin.contentView as! NSImageView).image!.size)")
    precondition(pin.frame.width == 288)
    pinKey("-")
    precondition(pin.frame.width == 256)
    pinKey("1")
    pin.resetSize()
    precondition(pin.frame.size == snapped.size && pin.alphaValue == 1)
    precondition((pin.contentView as? NSImageView)?.image === snapped)
    let beforeZoom = pin.frame
    pin.stepZoom(-0.1, at: CGPoint(x: 80, y: 40))
    precondition(pin.frame.origin == CGPoint(x: beforeZoom.minX + 8, y: beforeZoom.minY + 4))
    pin.stepZoom(0.1, at: CGPoint(x: 72, y: 36))
    precondition(pin.frame == beforeZoom)
    let menu = pin.pictureMenu()
    let zoom = menu.item(withTitle: "缩放")!.submenu!
    precondition(zoom.items.prefix(4).map { $0.title } == ["33.3%", "50%", "100%", "200%"])
    zoom.performActionForItem(at: 1)
    precondition(pin.frame.width == 160)
    zoom.performActionForItem(at: 2)
    precondition(pin.frame.width == 320)
    zoom.performActionForItem(at: 6)
    precondition(pin.pictureMenu().item(withTitle: "缩放")!.submenu!.items.last!.state == .off)
    let transforms = menu.item(withTitle: "图像处理")!.submenu!
    precondition(
      transforms.items.filter { !$0.isSeparatorItem }.map { $0.title } == [
        "向左旋转", "向右旋转", "水平翻转", "垂直翻转", "灰度显示", "反色显示",
      ])
    menu.performActionForItem(at: menu.indexOfItem(withTitle: "窗口阴影"))
    precondition(!pin.hasShadow)
    func submitUnchanged(_ picture: PinnedPictures.Picture) {
      picture.annotate()
      precondition(picture.owner?.annotating == true)
      guard let edit = NSApp.windows.compactMap({ $0.contentView as? CaptureCanvas }).first(where: {
        $0.editingPin && $0.window?.isVisible == true
      }) else { fatalError("missing editor") }
      precondition(!picture.isVisible)
      edit.keyDown(
        with: NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
          windowNumber: edit.window!.windowNumber, context: nil, characters: "\r",
          charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
      precondition(picture.isVisible)
      precondition(picture.owner?.annotating == false)
    }
    pin.annotate()
    precondition(pins.annotating)
    pins.toggleVisibility()
    precondition(!pins.annotating)
    pins.toggleVisibility()
    precondition(pins.annotating)
    guard let editor = NSApp.windows.compactMap({ $0.contentView as? CaptureCanvas }).first(where: {
      $0.editingPin && $0.window?.isVisible == true
    }) else { fatalError("missing visible pin editor") }
    editor.keyDown(with: NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
      windowNumber: editor.window!.windowNumber, context: nil, characters: "\u{1b}",
      charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!)
    precondition(!pins.annotating && pin.isVisible)
    print("PASS · pin editor shortcut suspension follows visibility, cancel and submit")
    let normalFrame = pin.frame
    for (newerCopy, frame) in [
      (false, normalFrame), (true, normalFrame),
      (true, CGRect(x: visible.minX, y: visible.minY, width: 65, height: 200)),
      (true, CGRect(x: visible.maxX - 200, y: visible.maxY - 15, width: 200, height: 15)),
    ] {
      pin.setFrame(frame, display: true)
      pin.annotate()
      precondition(pin.childWindows?.contains { $0.title == "贴图提示" } != true)
      let canvas = NSApp.windows.compactMap { $0.contentView as? CaptureCanvas }.first {
        $0.editingPin && $0.window?.isVisible == true
      }!
      board.clearContents()
      precondition(board.setString("original", forType: .string))
      canvas.copyBoard = board
      let commit = canvas.complete!
      // Simulate a different app copying between rendering and publishing the image.
      canvas.complete = { result in
        if newerCopy {
          board.clearContents()
          precondition(board.setString("newer", forType: .string))
        }
        commit(result)
      }
      canvas.keyDown(with: NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 1,
        windowNumber: canvas.window!.windowNumber, context: nil, characters: "c",
        charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8)!)
      precondition(!pins.annotating && pin.isVisible && pin.displayedImage != nil)
      if newerCopy {
        precondition(board.string(forType: .string) == "newer" && board.data(forType: .tiff) == nil)
        guard let hint = pin.childWindows?.first(where: { $0.title == "贴图提示" }),
          let view = hint.contentView, let label = view.subviews.compactMap({ $0 as? NSTextField }).first
        else { fatalError("Missing clipboard conflict hint") }
        precondition(hint.isVisible && !hint.canBecomeKey && hint.ignoresMouseEvents)
        precondition(visible.contains(hint.frame) && view.bounds.contains(label.frame))
        precondition(label.stringValue == "剪贴板已更新，请重新复制"
          && label.frame.width >= label.fittingSize.width && label.frame.height >= label.fittingSize.height)
        if let bar = pin.childWindows?.first(where: { $0.title == "贴图工具栏" }) {
          precondition(!bar.frame.intersects(hint.frame))
        }
        if frame != normalFrame { precondition(!hint.frame.intersects(pin.frame)) }
      } else {
        precondition(NSImage(pasteboard: board) != nil)
        precondition(pin.childWindows?.contains { $0.title == "贴图提示" } != true)
      }
    }
    pin.setFrame(normalFrame, display: true)
    precondition(pin.childWindows?.filter { $0.title == "贴图提示" }.count == 1)
    print("PASS · clipboard hints fit on narrow and shallow pins at opposite screen corners")
    print("PASS · pin annotation copies to an unchanged clipboard and preserves newer text")
    let beforeCrop = pin.frame
    pin.beginCrop()
    let crop = pin.contentView!.subviews.compactMap { $0 as? PinCropView }.first!
    crop.rect = crop.bounds.insetBy(dx: 10, dy: 10)
    pinKey("\r", code: 36)
    precondition(pin.frame != beforeCrop)
    submitUnchanged(pin)
    pin.undoCrop()
    precondition(pin.frame == beforeCrop)
    pins.toggleVisibility()
    precondition(!pin.isVisible)
    pins.toggleVisibility()
    precondition(pin.isVisible)
    pin.close()
    pins.restoreLast()
    precondition(pin.isVisible)
    menu.performActionForItem(at: menu.indexOfItem(withTitle: "销毁"))
    pins.restoreLast()
    precondition(pins.windows.isEmpty)
    pins.closeAll()
    print("PASS · pin editor, menu order, presets, smoothing, shadow, close vs destroy")
    let suite = "test.pins." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let session = PinnedPictures(defaults: defaults, sessionDirectory: folder)
    precondition(session.pin(snapped))
    let target = session.windows[0]
    let area = target.screen!.visibleFrame
    target.setFrameOrigin(CGPoint(x: area.midX - 160, y: area.midY - 90))
    let unscaledFrame = target.frame
    target.pinch(-0.25, phase: .began, at: CGPoint(x: 80, y: 40))
    precondition(
      target.frame.width == 240
        && target.frame.origin == CGPoint(x: unscaledFrame.minX + 20, y: unscaledFrame.minY + 10))
    target.pinch(1.0 / 3, phase: .ended, at: CGPoint(x: 60, y: 30))
    precondition(target.frame == unscaledFrame)
    precondition(session.pin(snapped) && session.pin(snapped))
    let left = session.windows[1]
    let right = session.windows[2]
    left.setFrame(
      CGRect(x: area.midX - 300, y: unscaledFrame.minY, width: 100, height: 100), display: false)
    right.setFrame(
      CGRect(x: area.midX + 200, y: unscaledFrame.minY, width: 100, height: 100), display: false)
    precondition(target.snappedOrigin(unscaledFrame.offsetBy(dx: 4, dy: 0)).x == unscaledFrame.minX)
    right.close()
    precondition(session.createGroup("恢复测试", moving: left, activate: false))
    let startingMask = CGRect(x: 0.2, y: 0.6, width: 0.05, height: 0.1)
    CaptureRedactions(paths: [CGPath(rect: startingMask, transform: nil)],
      in: CGRect(x: 0, y: 0, width: 1, height: 1)).attach(to: snapped)
    let processMenu = target.pictureMenu().item(withTitle: "图像处理")!.submenu!
    processMenu.performActionForItem(at: 0)
    processMenu.performActionForItem(at: 2)
    processMenu.performActionForItem(at: 5)
    let changedMask = CGRect(x: 0.62, y: 0.21, width: 0.02, height: 0.02)
    precondition(CaptureRedactions.of(target.displayedImage).overlaps(changedMask))
    precondition(!CaptureRedactions.of(target.displayedImage).overlaps(startingMask))
    submitUnchanged(target)
    target.alphaValue = 0.7
    target.hasShadow = false
    let turnedFrame = target.frame
    session.saveSession()
    session.closeAll()
    let resume = PinnedPictures(defaults: defaults, sessionDirectory: folder)
    resume.restoreSession()
    precondition(resume.windows.count == 2 && resume.windows[0].frame == turnedFrame)
    precondition(resume.windows[0].displayedImage?.size == turnedFrame.size)
    precondition(CaptureRedactions.of(resume.windows[0].displayedImage).overlaps(changedMask))
    precondition(!CaptureRedactions.of(resume.windows[0].displayedImage).overlaps(startingMask))
    precondition(resume.windows[0].pictureMenu().items.last!.submenu!.items[4].title == "水平镜像: 是")
    precondition(
      resume.windows[0].isVisible && !resume.windows[1].isVisible && resume.count(in: "恢复测试") == 1)
    precondition(!resume.windows[0].hasShadow && abs(resume.windows[0].alphaValue - 0.7) < 0.01)
    precondition(
      resume.windows[0].pictureMenu().item(withTitle: "图像处理")!.submenu!.items[5].state == .on)
    precondition(!FileManager.default.fileExists(atPath: folder.path))
    let settings = resume.groupMenu()
    settings.performActionForItem(at: settings.indexOfItem(withTitle: "重启后恢复打开的贴图"))
    resume.saveSession()
    precondition(!FileManager.default.fileExists(atPath: folder.path))
    resume.closeAll()
    defaults.removePersistentDomain(forName: suite)
    print(
      "PASS · pinch anchor, equal spacing, session restore, hidden group, effects, opt-out and cleanup"
    )
    let sets = PinnedPictures(defaults: defaults)
    precondition(sets.pin(snapped))
    let first = sets.windows[0]
    precondition(sets.createGroup("  Test  ", moving: first, activate: false))
    precondition(!first.isVisible && sets.activeGroup == "Default")
    precondition(!sets.createGroup("Test", activate: true))
    precondition(!sets.createGroup("  ", activate: true))
    precondition(sets.pin(snapped))
    let second = sets.windows[1]
    let move = second.pictureMenu().item(withTitle: "移动到分组")!.submenu!
    precondition(move.items[0].state == .on && !move.items[0].isEnabled)
    precondition(move.items[1].title.hasSuffix("1") && move.items.last!.title == "新分组…")
    move.performActionForItem(at: 1)
    precondition(!second.isVisible && sets.count(in: "Test") == 2)
    sets.groupMenu().performActionForItem(at: 1)
    precondition(first.isVisible && second.isVisible)
    let neighbor = first.frame
    let proposed = CGRect(
      x: neighbor.maxX + 3, y: neighbor.minY + 2, width: neighbor.width, height: neighbor.height)
    precondition(second.snappedOrigin(proposed) == CGPoint(x: neighbor.maxX, y: neighbor.minY))
    precondition(
      second.snappedOrigin(proposed.offsetBy(dx: 15, dy: 13))
        == proposed.offsetBy(dx: 15, dy: 13).origin)
    precondition(sets.createGroup("Next", moving: second, activate: true))
    precondition(!first.isVisible && second.isVisible)
    sets.toggleVisibility()
    sets.toggleVisibility()
    precondition(!first.isVisible && second.isVisible)
    second.close()
    sets.switchGroup("Test")
    first.close()
    sets.restoreLast()
    precondition(first.isVisible && !second.isVisible)
    sets.switchGroup("Next")
    sets.restoreLast()
    precondition(!first.isVisible && second.isVisible)
    let reloaded = PinnedPictures(defaults: defaults)
    precondition(
      reloaded.groups == ["Default", "Test", "Next"] && reloaded.activeGroup == "Next"
        && reloaded.windows.isEmpty)
    let processing = second.pictureMenu().item(withTitle: "图像处理")!.submenu!
    processing.performActionForItem(at: 0)
    processing.performActionForItem(at: 2)
    second.pictureMenu().item(withTitle: "缩放")!.submenu!.performActionForItem(at: 1)
    let details = second.pictureMenu().items.last!
    precondition(details.title == "90 × 160")
    precondition(
      details.submenu!.items.map { $0.title } == [
        "所在组: Next", "缩放: 50%", "旋转: 270°", "不透明度: 100%", "水平镜像: 是", "垂直镜像: 否", "灰度显示: 否",
        "反色显示: 否",
      ])
    second.toggleOriginalSize()
    precondition(second.frame.width == 180)
    second.toggleOriginalSize()
    precondition(second.frame.width == 90)
    let sample = NSImage(size: NSSize(width: 96, height: 72))
    sample.lockFocus()
    NSColor(srgbRed: 0.85, green: 0.2, blue: 0.05, alpha: 1).setFill()
    NSRect(origin: .zero, size: sample.size).fill()
    sample.unlockFocus()
    precondition(sets.pin(sample))
    let testPin = sets.windows.last!
    func channels(_ source: NSImage? = nil) -> [CGFloat] {
      let image = (source ?? testPin.displayedImage!).cgImage(
        forProposedRect: nil, context: nil, hints: nil)!
      let pixel = CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      pixel.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
      let bytes = pixel.data!.assumingMemoryBound(to: UInt8.self)
      return (0...2).map { CGFloat(bytes[$0]) / 255 }
    }
    func filterKey(_ key: UInt16) {
      testPin.sendEvent(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
          windowNumber: testPin.windowNumber, context: nil, characters: "",
          charactersIgnoringModifiers: "", isARepeat: false, keyCode: key)!)
    }
    PinnedPictures.releaseFilterCache()
    precondition(!PinnedPictures.releaseFilterCache())
    let before = channels()
    filterKey(23)
    let grayChannels = channels()
    precondition(grayChannels.max()! - grayChannels.min()! < 0.01)
    let grayImage = testPin.displayedImage
    precondition(PinnedPictures.releaseFilterCache())
    precondition(!PinnedPictures.releaseFilterCache())
    precondition(testPin.displayedImage === grayImage && channels() == grayChannels)
    filterKey(22)
    let both = channels()
    precondition(abs(grayChannels[0] + both[0] - 1) < 0.03, "gray=\(grayChannels) inverted=\(both)")
    precondition(
      testPin.pictureMenu().items.last!.submenu!.items.suffix(2).allSatisfy {
        $0.title.hasSuffix("是")
      })
    filterKey(87)
    let inverted = channels()
    precondition(
      zip(before, inverted).allSatisfy { abs($0 + $1 - 1) < 0.03 },
      "original=\(before) inverted=\(inverted)")
    precondition(PinnedPictures.releaseFilterCache())
    precondition(testPin.copyImage(to: board))
    precondition(channels(NSImage(pasteboard: board)!)[0] < 0.25)
    filterKey(88)
    precondition(testPin.displayedImage === sample)
    precondition(!PinnedPictures.releaseFilterCache())
    testPin.close()
    precondition(sets.renameGroup("Next", to: "Photos"))
    precondition(!sets.renameGroup("Photos", to: "Test"))
    precondition(sets.activeGroup == "Photos" && sets.count(in: "Photos") == 1)
    sets.restoreLast()
    precondition(testPin.isVisible && sets.count(in: "Photos") == 2)
    precondition(sets.reorderGroup("Photos", to: 0))
    let saved = PinnedPictures(defaults: defaults)
    precondition(saved.groups == ["Photos", "Default", "Test"] && saved.activeGroup == "Photos")
    precondition(sets.deleteGroup("Photos"))
    precondition(sets.count(in: "Default") == 2 && testPin.isVisible)
    precondition(sets.deleteGroup("Test") && sets.count(in: "Default") == 3)
    precondition(!sets.deleteGroup("Default"))
    print(
      "PASS · grayscale, invert, combined effects, copy, restore, rename, reorder and nonempty group removal"
    )
    sets.closeAll()
    print("PASS · groups, counts, persistence, scoped restore, image status and zoom toggle")
    // Pixel-for-pixel scroll reconstruction with irregular steps and a repeated frame.
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    func bitmap(_ height: Int) -> CGContext {
      CGContext(data:nil,width:160,height:height,bitsPerComponent:8,bytesPerRow:640,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    }
    let page = bitmap(680)
    for y in 0..<680 {
      for x in 0..<8 {
        let level = CGFloat((y*137+x*47+y*y*11+x*y*17)%251)/250
        page.setFillColor(red:level,green:level,blue:level,alpha:1)
        page.fill(CGRect(x:20*x,y:y,width:20,height:1))
      }
    }
    let sourcePage = page.makeImage()!
    var stitched = ScrollMosaic()
    for offset in [0,0,45,180,264,356,480] {
      let frame = sourcePage.cropping(to:CGRect(x:0,y:offset,width:160,height:200))!
      let status = stitched.append(frame)
      precondition(stitched.height==offset+200,status)
    }
    let windowRect = CGRect(x: -1500, y: 77, width: 1080, height: 772)
    let scrollRect = CGRect(x: -1240, y: 199, width: 762, height: 610)
    do {
      let source = ScrollSource(id: 42, owner: 77, frame: windowRect)
      func record(id: CGWindowID = 42, owner: pid_t = 77, share: Int = 1,
                  visible: Bool = true, frame: CGRect = windowRect) -> [String: Any] {
        [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: owner,
          kCGWindowLayer as String: 0, kCGWindowSharingState as String: share,
          kCGWindowIsOnscreen as String: visible, kCGWindowBounds as String: frame.dictionaryRepresentation]
      }
      func accepts(_ windows: [[String: Any]]?, composite: CGRect? = scrollRect) -> Bool {
        (try? ScrollSource.validate(source, composite: composite, windows: windows)) != nil
      }
      precondition(accepts([record()]) && accepts([record()], composite: nil))
      precondition(!accepts(nil) && !accepts([]) && !accepts([record(id: 43)]))
      precondition(!accepts([record(owner: 78)]) && !accepts([record(visible: false)]))
      precondition(!accepts([record(frame: windowRect.offsetBy(dx: 1, dy: 0))]))
      precondition(!accepts([record(share: 0)]) && !accepts([record(share: 0)], composite: nil))
      let overlay = record(id: 43, share: 0, frame: scrollRect.insetBy(dx: 6, dy: 12))
      precondition(!accepts([overlay, record()]))
      var floating = overlay
      floating[kCGWindowLayer as String] = NSWindow.Level.floating.rawValue
      precondition(!accepts([floating, record()]))
      precondition(accepts([floating, record()], composite: nil))
      precondition(accepts([record(), overlay]) && accepts([overlay, record()], composite: nil))
      precondition((try? ScrollSource.validate(nil, composite: scrollRect, windows: [overlay])) == nil)
      precondition((try? ScrollSource.validate(nil, composite: nil, windows: [])) == nil)
      print("PASS · scroll capture rechecks source, bounds and privacy of each display sample")
    }
    for scale: CGFloat in [1, 2] {
      let pixels = ScrollSession.windowPixels(scrollRect, in: windowRect, scale: scale)
      precondition(pixels == CGRect(x: 260 * scale, y: 122 * scale, width: 762 * scale, height: 610 * scale))
    }
    precondition(stitched.segmentCount == 6 && stitched.viewportHeight == 200)
    precondition(ScrollSession.atEdge(0, upward: true) && ScrollSession.atEdge(1, upward: false))
    precondition(!ScrollSession.atEdge(nil, upward: false) && !ScrollSession.atEdge(0.65, upward: true))
    precondition(!ScrollSession.atEdge(0, upward: false) && !ScrollSession.atEdge(1, upward: true))
    print("PASS · preview counts only accepted frames and confirms scroll endpoints")
    let restored = bitmap(680)
    restored.draw(stitched.render()!,in:CGRect(x:0,y:0,width:160,height:680))
    precondition(memcmp(restored.data!,page.data!,680*640)==0)
    print("PASS · scroll stitched, duplicate suppression and exact pixel comparison")

    // A moving overlay scrollbar should appear zero times in the completed
    // image, including one that was hidden when the first frame was sampled.
    // All document pixels left of the proven gutter remain byte-identical.
    do {
      let w = 720, h = 240, full = 760
      func context(_ height: Int) -> CGContext {
        CGContext(data: nil, width: w, height: height, bitsPerComponent: 8,
          bytesPerRow: w * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      }
      for dark in [false, true] {
        let paper = context(full)
        paper.setFillColor(gray: dark ? 0.12 : 0.96, alpha: 1)
        paper.fill(CGRect(x: 0, y: 0, width: w, height: full))
        for row in 0..<full {
          paper.setFillColor(gray: CGFloat((row * 137 + row * row * 11) % 251) / 250, alpha: 1)
          paper.fill(CGRect(x: 8 + row % 4, y: row, width: w - 30, height: 1))
        }
        let original = paper.makeImage()!
        func frame(_ off: Int, hidden: Bool = false, edgeContent: Bool = false, divisor: Int = 4) -> CGImage {
          let c = context(h)
          c.draw(original.cropping(to: CGRect(x: 0, y: off, width: w, height: h))!,
                 in: CGRect(x: 0, y: 0, width: w, height: h))
          if !hidden {
            c.setFillColor(gray: dark ? 0.65 : 0.42, alpha: 1)
            c.fill(CGRect(x: w - 10, y: h - 55 - off / divisor, width: 7, height: 44))
          }
          if edgeContent {
            for y in stride(from: 0, to: h, by: 12) {
              c.setFillColor(gray: dark ? 0.9 : 0.1, alpha: 1)
              c.fill(CGRect(x: w - 7, y: y, width: 7, height: 5))
            }
          }
          return c.makeImage()!
        }
        for up in [false, true] {
          var mosaic = ScrollMosaic()
          mosaic.setDirection(up: up)
          let offsets = up ? [520, 390, 260, 130, 0] : [0, 130, 260, 390, 520]
          for (i, off) in offsets.enumerated() {
            let result = mosaic.append(frame(off, hidden: i == 0))
            precondition(result == mosaic.status, result)
          }
          let rendered = mosaic.render()!
          precondition(rendered.width == w - 10 && rendered.height == full,
            "Expected only the proven scrollbar gutter to be omitted: \(rendered.width)x\(rendered.height)")
          let actual = context(full)
          // Draw in the leftmost columns without scaling.
          actual.draw(rendered, in: CGRect(x: 0, y: 0, width: w - 10, height: full))
          for row in 0..<full {
            precondition(memcmp(actual.data! + row*w*4, paper.data! + row*w*4, (w - 10)*4) == 0)
          }
        }
        // Automatic pane refinement also removes the indicator without
        // resampling the surviving document. Its existing pane crop may
        // remove blank chrome, unlike the exact/manual selection.
        var automatic = ScrollMosaic()
        automatic.refineEdges = true
        for off in [0, 130, 260, 390, 520] { _ = automatic.append(frame(off, hidden: off == 0)) }
        let auto = automatic.render()!
        let x = Int(automatic.crop?.minX ?? 0)
        precondition(x + auto.width <= w - 10 && auto.height == full)
        let actual = context(full)
        actual.draw(auto, in: CGRect(x: x, y: 0, width: auto.width, height: full))
        for row in 0..<full {
          let start = row * w * 4 + x * 4
          precondition(memcmp(actual.data! + start, paper.data! + start, auto.width * 4) == 0)
        }
        // A later page draws content in the edge. Never irrevocably remove it.
        var veto = ScrollMosaic()
        for off in [0, 130, 260, 390, 520] {
          _ = veto.append(frame(off, edgeContent: off == 520))
        }
        precondition(veto.render()?.width == w, "Later edge content must veto the crop")
        var slow = ScrollMosaic()
        for off in [0, 130, 260, 390, 520] { _ = slow.append(frame(off, divisor: 130)) }
        precondition(slow.render()?.width == w - 10, "Small thumb steps must accumulate")
        var noBar = ScrollMosaic()
        for off in [0, 130, 260, 390, 520] { _ = noBar.append(frame(off, hidden: true)) }
        precondition(noBar.render()?.width == w, "Blank margins alone must never be cropped")
      }
      print("PASS · hidden/reappearing overlay scrollbars, both directions and themes, exact pixels, edge veto")
    }

    do {
      let session = ScrollSession()
      var samples = 0
      var final: NSImage?
      session.done = { final = $0 }
      session.start(screen: NSScreen.main!, rect: CGRect(x: 48, y: 60, width: 160, height: 200)) {
        samples += 1
        guard samples <= 2 else { throw ScrollCaptureError.changed }
        return sourcePage.cropping(to: CGRect(x: 0, y: (samples - 1) * 45, width: 160, height: 200))!
      }
      let deadline = Date(timeIntervalSinceNow: 3)
      while samples < 3 && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.24))
      precondition(samples == 3 && session.label.stringValue.contains("重新框选"))
      let error = session.label.stringValue
      let controls = session.label.superview!.subviews.compactMap { $0 as? NSButton }
      let scrollButtons = controls.filter { $0.title.hasPrefix("自动向") }
      precondition(scrollButtons.count == 2 && scrollButtons.allSatisfy { !$0.isEnabled && $0.toolTip == error })
      controls.first { $0.title == "放大" }!.performClick(nil)
      precondition(session.label.stringValue.contains(error) && session.label.stringValue.contains("可完成已有截图"))
      session.handleEscape()
      precondition(session.label.stringValue == error && session.label.toolTip == error)
      session.finish()
      while final == nil && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
      let output = final?.cgImage(forProposedRect: nil, context: nil, hints: nil)
      precondition(output?.height == 245 && output?.width == 160 && samples == 3)
      print("PASS · invalidated scroll stops polling, retaining only previously accepted frames")
    }
    var polls = 0
    let partial = stitched.render {
      polls += 1
      return polls == 3
    }
    precondition(partial == nil && polls == 3, "Stop between strips and discard the partial bitmap")
    print("PASS · cancelled composition stops drawing additional strips")
    do {
      let cancelled = ScrollSession()
      var cancellations = 0
      cancelled.done = { image in
        precondition(image == nil)
        cancellations += 1
      }
      cancelled.complete(stitched)
      cancelled.cancel()
      let escaped = ScrollSession()
      var didExit = false
      escaped.done = { _ in preconditionFailure("Escape must discard the pending render") }
      escaped.onEscape = { didExit = true }
      escaped.complete(stitched)
      escaped.handleEscape()
      precondition(didExit && escaped.done == nil)
      let session = ScrollSession()
      var ready: NSImage?
      session.done = { ready = $0 }
      session.complete(stitched)
      precondition(ready == nil, "Composition must not run inline on the main thread")
      let deadline = Date(timeIntervalSinceNow: 3)
      while ready == nil && Date() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
      }
      precondition(cancellations == 1 && ready?.size == CGSize(width: 160, height: 680))
      let check = bitmap(680)
      check.draw(ready!.cgImage(forProposedRect: nil, context: nil, hints: nil)!,
                 in: CGRect(x: 0, y: 0, width: 160, height: 680))
      precondition(memcmp(check.data!, page.data!, 680 * 640) == 0)
    }
    print("PASS · background composition preserves pixels and discards cancelled sessions")
    // Sticky controls should only appear once, even after fast scrolling.
    func fixedFrame(_ offset: Int) -> CGImage {
      let view = bitmap(240)
      view.setFillColor(red:0.1,green:0.2,blue:0.4,alpha:1)
      view.fill(CGRect(x:0,y:0,width:160,height:240))
      view.draw(sourcePage.cropping(to:CGRect(x:0,y:offset,width:160,height:180))!,
                in:CGRect(x:0,y:24,width:160,height:180))
      return view.makeImage()!
    }
    var fixed = ScrollMosaic()
    for offset in [0, 7, 14, 124, 269, 370, 500] {
      let status = fixed.append(fixedFrame(offset))
      precondition(fixed.height == offset+240, "fixed bars at \(offset): \(status)")
    }
    let body = bitmap(680)
    body.draw(fixed.render()!.cropping(to:CGRect(x:0,y:36,width:160,height:680))!,
              in:CGRect(x:0,y:0,width:160,height:680))
    precondition(memcmp(body.data!,page.data!,680*640)==0)
    print("PASS · sticky header and footer, fast scroll and exact seams")
    var reverse=ScrollMosaic()
    reverse.setDirection(up:true)
    for offset in [500,370,269,124,14,7,0] {
      let status=reverse.append(fixedFrame(offset))
      precondition(reverse.height==740-offset,status)
    }
    let reverseBody=bitmap(680)
    reverseBody.draw(reverse.render()!.cropping(to:CGRect(x:0,y:36,width:160,height:680))!,in:CGRect(x:0,y:0,width:160,height:680))
    precondition(memcmp(reverseBody.data!,page.data!,680*640)==0)
    print("PASS · upward stitching, sticky controls and original reading order")
    // Four fixed edges, including sidebars with content. Only the document belongs in the output.
    func framedPage(_ offset:Int)->CGImage {
      let view=bitmap(240)
      view.setFillColor(gray:0.16,alpha:1)
      view.fill(CGRect(x:0,y:0,width:160,height:240))
      view.setFillColor(gray:0.98,alpha:1)
      for x in [10,145]{view.fill(CGRect(x:x,y:8,width:5,height:220))}
      for y in [10,220]{view.fill(CGRect(x:4,y:y,width:152,height:4))}
      view.draw(sourcePage.cropping(to:CGRect(x:20,y:offset,width:120,height:180))!,in:CGRect(x:20,y:24,width:120,height:180))
      return view.makeImage()!
    }
    for up in [false,true] {
      var auto=ScrollMosaic()
      auto.refineEdges=true
      auto.setDirection(up:up)
      for offset in [0,0,50,127,216,315,410,500] {
        _=auto.append(framedPage(up ? 500-offset : offset))
      }
      precondition(auto.crop==CGRect(x:20,y:36,width:120,height:180),"crop \(String(describing:auto.crop))")
      precondition(auto.width==120 && auto.height==680 && auto.segmentCount==7)
      let rendered=bitmap(680)
      rendered.draw(auto.render()!,in:CGRect(x:20,y:0,width:120,height:680))
      for y in 0..<680 {precondition(memcmp(rendered.data!+y*640+80,page.data!+y*640+80,480)==0)}
    }
    print("PASS · automatic four-edge crop in both directions and exact document pixels")
    func withTrack(_ offset: Int) -> CGImage {
      let view = bitmap(240)
      view.draw(framedPage(offset), in: CGRect(x: 0, y: 0, width: 160, height: 240))
      view.setFillColor(gray: offset == 0 ? 0.6 : 0.9, alpha: 1)
      view.fill(CGRect(x: 157, y: 0, width: 3, height: 240))
      return view.makeImage()!
    }
    var track = ScrollMosaic()
    track.refineEdges = true
    _ = track.append(withTrack(0))
    _ = track.append(withTrack(50))
    precondition(track.crop == CGRect(x: 20, y: 36, width: 120, height: 180))
    print("PASS · changing full-height scrollbar does not mask fixed bars")
    func padded(_ offset: Int, padding: Int) -> CGImage {
      let view = bitmap(240)
      view.setFillColor(gray: 0.93, alpha: 1)
      view.fill(CGRect(x: 0, y: 0, width: 160, height: 240))
      view.setFillColor(gray: 1, alpha: 1)
      view.fill(CGRect(x: 40, y: 0, width: 120, height: 240))
      view.setFillColor(gray: 0.2, alpha: 1)
      view.fill(CGRect(x: 12, y: 90 + offset, width: 12, height: 12))
      view.draw(sourcePage.cropping(to: CGRect(x: 0, y: offset, width: 100, height: 240))!,
                in: CGRect(x: 40 + padding, y: 0, width: 100, height: 240))
      return view.makeImage()!
    }
    for padding in [0, 1, 2, 3, 4, 5, 6, 8, 10, 12, 16, 20] {
      var paddedScroll = ScrollMosaic()
      paddedScroll.refineEdges = true
      _ = paddedScroll.append(padded(0, padding: padding))
      _ = paddedScroll.append(padded(50, padding: padding))
      // The 4 px margin on the right at padding=16 can stay. Verify the
      // sidebar is gone and every column of the scrolling document survives.
      precondition(paddedScroll.crop?.minX == 40 && paddedScroll.width >= 100 + padding,
                   "sidebar and padding \(padding)")
    }
    print("PASS · retain padding beside a repainted sidebar")
    // Sparse rows of text can be shorter than a scrollbar repaint.
    for right in [false, true] {
      for gap in [0, 4, 12] {
        for lineHeight in [4, 8, 16] {
          var page = ScrollMosaic()
          page.refineEdges = true
          for offset in [0, 53, 108] {
            let view = bitmap(240)
            view.setFillColor(gray: right ? 0.16 : 0.93, alpha: 1)
            view.fill(CGRect(x: 0, y: 0, width: 160, height: 240))
            view.setFillColor(gray: 1, alpha: 1)
            view.fill(CGRect(x: right ? 0 : 40, y: 0, width: 120, height: 240))
            view.setFillColor(gray: 0.2, alpha: 1)
            view.fill(CGRect(x: right ? 136 : 12, y: 80 + offset, width: 12, height: 30))
            for row in 0..<240 where (row + offset) % 25 < lineHeight {
              let i = (row + offset) / 25
              view.setFillColor(gray: CGFloat(i * 11 % 32) / 55, alpha: 1)
              let width = 60 + i * 17 % 41
              let left = right ? 120 - gap - width : 40 + gap
              view.fill(CGRect(x: left, y: 239 - row, width: width, height: 1))
            }
            _ = page.append(view.makeImage()!)
          }
          precondition(right ? page.crop?.maxX == 120 : page.crop?.minX == 40)
          precondition(page.height == 348 && page.width >= 100 + gap)
        }
      }
    }
    print("PASS · preserve sparse text and padding on both sides of a long screenshot")
    func numberedPage(_ offset: Int) -> CGImage {
      let view = bitmap(200)
      let frame = sourcePage.cropping(to: CGRect(x: 0, y: offset, width: 160, height: 200))!
      view.draw(frame, in: CGRect(x: 0, y: 0, width: 160, height: 200))
      view.setFillColor(gray: 1, alpha: 1)
      view.fill(CGRect(x: 12, y: 0, width: 16, height: 200))
      view.setFillColor(gray: 0.7, alpha: 1)
      view.fill(CGRect(x: 20, y: 0, width: 1, height: 200))
      return view.makeImage()!
    }
    var table = ScrollMosaic()
    table.refineEdges = true
    _ = table.append(numberedPage(0))
    _ = table.append(numberedPage(48))
    precondition(table.crop == nil && table.width == 160 && table.height == 248)
    print("PASS · fixed table divider preserves a scrolling row number column")
    // Narrow text, fixed light chrome, one-pixel separators and a sidebar repaint.
    // The first and last glyphs are inside the pane and do not define its edges.
    func lightPage(_ offset: Int, split: Bool) -> CGImage {
      let view = CGContext(data: nil, width: 720, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      let end = split ? 440 : 703
      view.setFillColor(gray: 1, alpha: 1)
      view.fill(CGRect(x: 0, y: 0, width: 720, height: 320))
      view.setFillColor(gray: 0.86, alpha: 1)
      for row in [39, 264] { view.fill(CGRect(x: 0, y: row, width: split ? 720 : end, height: 1)) }
      view.fill(CGRect(x: 299, y: 40, width: 1, height: 224))
      if split { view.fill(CGRect(x: end, y: 40, width: 1, height: 224)) }
      view.fill(CGRect(x: 16, y: offset == 0 ? 90 : 135, width: 30, height: 12))
      for row in 0..<224 where (row + offset) % 29 < 9 {
        let index = (row + offset) / 29
        view.setFillColor(gray: CGFloat(index * 19 % 47) / 64, alpha: 1)
        view.fill(CGRect(x: 322, y: 263 - row, width: 56 + index * 13 % 35, height: 1))
      }
      return view.makeImage()!
    }
    for split in [false, true] {
      for up in [false, true] {
        var light = ScrollMosaic()
        light.refineEdges = true
        light.setDirection(up: up)
        for pos in [0, 48, 119] { _ = light.append(lightPage(up ? 119 - pos : pos, split: split)) }
        let expected = CGRect(x: 300, y: 56, width: split ? 140 : 403, height: 224)
        precondition(light.crop == expected, "light crop \(String(describing: light.crop))")
        precondition(light.height == 343 && light.segmentCount == 3)
      }
    }
    print("PASS · light fixed bars, narrow columns, blank scroll track and document padding")
    var gate = ScrollFrameGate()
    precondition(gate.ready(framedPage(0), at: 0))
    precondition(!gate.ready(framedPage(50), at: 0.1))
    precondition(!gate.ready(framedPage(95), at: 0.2))
    precondition(gate.ready(framedPage(95), at: 0.3))
    precondition(!gate.ready(framedPage(110), at: 0.4))
    precondition(gate.ready(framedPage(170), at: 0.75))
    print("PASS · skip transient frames with bounded wait during continuous scrolling")
    print("Capture editor tests passed")
  }
}
