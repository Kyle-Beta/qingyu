import AppKit
import ImageIO

@main @MainActor
struct ScreenshotMarkupTests {
  static func main() {
    setbuf(stdout, nil)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
      do {
        try await run()
        exit(0)
      } catch {
        print("Markup tests failed: \(error)")
        exit(1)
      }
    }
    // Native save panels need AppKit's real event loop, unlike a CLI async main.
    app.run()
    fatalError("AppKit loop stopped before test completed")
  }

  static func run() async throws {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 320,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = CGSize(width: 320, height: 160)
    for y in 0..<320 { for x in 0..<640 {
      let intensity: UInt8 = (x+y).isMultiple(of: 2) ? 255 : 0
      let offset = y * bitmap.bytesPerRow + x * 4
      bitmap.bitmapData![offset] = intensity
      bitmap.bitmapData![offset+1] = intensity
      bitmap.bitmapData![offset+2] = intensity
      bitmap.bitmapData![offset+3] = 255
    }}
    let original = bitmap.representation(using: .png, properties: [:])!
    let markup = ScreenshotMarkup(data: original)!
    precondition(markup.png() == original, "No edits must preserve the original file")
    precondition(markup.size == CGSize(width: 640, height: 320))
    precondition(markup.pixelScale > 1.9 && markup.pixelScale < 2.1, "Retina metadata lost")
    let rect = ScreenshotMarkup.fitted(markup.size, in: CGRect(x: 20, y: 20, width: 320, height: 320))
    precondition(rect == CGRect(x: 20, y: 100, width: 320, height: 160))
    precondition(markup.imagePoint(CGPoint(x: 180, y: 180), in: rect) == CGPoint(x: 320, y: 160))
    precondition(markup.imagePoint(CGPoint(x: -10, y: 9999), in: rect) == CGPoint(x: 0, y: 320))
    markup.append(.init(tool: .rectangle, points: [CGPoint(x: 10, y: 10), .init(x: 95, y: 80)], color: .red))
    markup.append(.init(tool: .arrow, points: [CGPoint(x: 130, y: 30), .init(x: 220, y: 70)], color: .green))
    markup.append(.init(tool: .pen, points: [CGPoint(x: 230, y: 30), .init(x: 270, y: 90), .init(x: 300, y: 30)], color: .blue))
    markup.append(.init(tool: .text, points: [CGPoint(x: 330, y: 135)], color: .red, text: "标注"))
    markup.append(.init(tool: .mosaic, points: [CGPoint(x: 400, y: 180), .init(x: 610, y: 290)], color: .clear))
    precondition(markup.marks.count == 5)
    markup.append(.init(tool: .mosaic, points: [.zero, .init(x: 0, y: 100)], color: .clear))
    markup.append(.init(tool: .text, points: [.zero], color: .clear, text: "  "))
    precondition(markup.marks.count == 5)
    let rendered = markup.png()!
    let rep = NSBitmapImageRep(data: rendered)!
    precondition(rep.pixelsWide == 640 && rep.pixelsHigh == 320)
    precondition(abs(rep.size.width - bitmap.size.width) < 1 && abs(rep.size.height - bitmap.size.height) < 1,
                 "Export incorrectly changed physical size")
    func pixel(_ x: Int, _ y: Int) -> NSColor { rep.colorAt(x: x, y: 319-y)!.usingColorSpace(.deviceRGB)! }
    let red = pixel(10, 40)
    precondition(red.redComponent > 0.8 && red.greenComponent < 0.15, "Rectangle missing/inverted: \(red)")
    let green = pixel(130, 30)
    precondition(green.greenComponent > 0.7 && green.redComponent < 0.2, "Arrow missing")
    let blue = pixel(270, 90)
    precondition(blue.blueComponent > 0.7 && blue.redComponent < 0.2, "Pen missing")
    let textRed = (330..<410).contains { x in (90..<135).contains { y in
      let c = pixel(x, y); return c.redComponent > 0.75 && c.greenComponent < 0.3
    }}
    precondition(textRed, "Text missing")
    let mosaic = pixel(500, 230)
    let adjacent = pixel(501, 230)
    precondition(abs(mosaic.redComponent-adjacent.redComponent) < 0.05, "Mosaic failed to merge neighboring source pixels")
    let relative = pixel(390, 230)
    let outside = pixel(391, 230)
    precondition(abs(relative.redComponent-outside.redComponent) > 0.5, "Mosaic exceeded selected bounds")
    // A move is one undo action and the original mark keeps its identity/z-order.
    let movable=ScreenshotMarkup(data:original)!
    let rectMark=ScreenshotMarkup.Mark(tool:.rectangle,points:[.init(x:50,y:50),.init(x:150,y:150)],color:.red)
    let arrow=ScreenshotMarkup.Mark(tool:.arrow,points:[.init(x:50,y:50),.init(x:150,y:150)],color:.blue)
    movable.append(rectMark);movable.append(arrow)
    precondition(movable.hitTestMark(at:CGPoint(x:50,y:50),includeInterior:true)?.id==arrow.id,"Topmost mark must win at overlapping strokes")
    precondition(movable.hitTestMark(at:CGPoint(x:75,y:125),includeInterior:false)==nil)
    precondition(movable.hitTestMark(at:CGPoint(x:75,y:125),includeInterior:true)?.id==rectMark.id,"Pointer mode should select inside shape")
    let initial=movable.png()!
    let shifted=movable.translated(arrow,by:CGPoint(x:20,y:30));movable.move(shifted)
    precondition(movable.png() != initial && movable.marks[1].id == arrow.id)
    let beyond=movable.translated(shifted,by:CGPoint(x:10_000,y:10_000))
    precondition(movable.bounds.contains(movable.markBounds(beyond)),"Mark movement must be clamped to selection")
    movable.undo();precondition(movable.marks[1].points==arrow.points && movable.png()==initial)
    movable.delete(id:rectMark.id);precondition(movable.marks.count==1)
    movable.undo();precondition(movable.marks.map(\.id)==[rectMark.id,arrow.id])
    print("PASS · precise and interior hit testing, z-order, bounded movement, rendering, deletion and grouped undo")
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    precondition(ScreenshotMarkup.copy(rendered, to: board))
    precondition(board.data(forType: .png) == rendered)
    let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    precondition(!board.types!.contains(transient) && !board.types!.contains(CaptureRedactions.pasteboardType))
    let generation = board.changeCount
    let masks = CaptureRedactions(paths: [
      CGPath(rect: CGRect(x: 400, y: 180, width: 210, height: 110), transform: nil)
    ], in: markup.bounds)
    precondition(ScreenshotMarkup.write(png: rendered, tiff: rep.tiffRepresentation, to: board,
      ifUnchangedSince: generation, redactions: masks))
    let item = board.pasteboardItems!.first!
    precondition(item.types.contains(transient) && item.types.contains(CaptureRedactions.pasteboardType))
    precondition(item.data(forType: .png) == rendered && item.data(forType: .tiff) != nil)
    let restored = CaptureRedactions.read(from: item)
    precondition(restored.savedBoxes == masks.savedBoxes)
    precondition(restored.overlaps(CGRect(x: 0.74, y: 0.72, width: 0.1, height: 0.05)))
    precondition(!restored.overlaps(CGRect(x: 0.02, y: 0.03, width: 0.2, height: 0.1)))
    let updated = board.changeCount
    precondition(!ScreenshotMarkup.write(png: original, tiff: nil, to: board,
      ifUnchangedSince: generation, redactions: .excludeAll))
    precondition(board.changeCount == updated && board.data(forType: .png) == rendered)
    print("PASS · clipboard images retain OCR exclusions and stale exports preserve newer content")
    for _ in 0..<6 { markup.undo() }
    precondition(markup.png() == original)
    print("PASS · pixel-space scaling, five tools, mosaic bounds, Retina export, PNG clipboard, undo")
    if CommandLine.arguments.contains("--ui") {
      guard NSScreen.main != nil else { fatalError("Interactive display required") }
      let editor = ScreenshotMarkupEditor(data: original, preferPin: false,
        folder: FileManager.default.temporaryDirectory)!
      let pending = Task { await editor.edit() }
      try await Task.sleep(for: .milliseconds(300))
      guard let window = NSApp.windows.first(where: { $0.title.hasPrefix("截图标注") && $0.isVisible }) else {
        fatalError("Editor did not appear")
      }
      let canvas = editor.canvas
      precondition(canvas.bounds.width > 100 && canvas.bounds.height > 100)
      func event(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: [],
          timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
      }
      let from = CGPoint(x: canvas.imageRect.minX + 20, y: canvas.imageRect.minY + 20)
      let to = CGPoint(x: canvas.imageRect.midX, y: canvas.imageRect.midY)
      canvas.mouseDown(with: event(.leftMouseDown, from))
      canvas.mouseDragged(with: event(.leftMouseDragged, to))
      canvas.mouseUp(with: event(.leftMouseUp, to))
      precondition(editor.document.marks.count == 1)
      // Invoke real toolbar controls, not system-wide clicks/clipboard.
      func button(_ title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title { return button }
        for child in view.subviews { if let result = button(title, in: child) { return result } }
        return nil
      }
      button("撤销", in: window.contentView!)!.performClick(nil)
      precondition(editor.document.marks.isEmpty)
      canvas.mouseDown(with: event(.leftMouseDown, from)); canvas.mouseUp(with: event(.leftMouseUp, to))
      button("完成上岛", in: window.contentView!)!.performClick(nil)
      let result = await pending.value
      guard let result else { fatalError("Editor returned no image") }
      if case .shelf = result.destination {} else { fatalError("Incorrect default action") }
      precondition(result.data != original)
      print("PASS · synthetic editor window, drag, toolbar undo and complete result")
    }
    if CommandLine.arguments.contains("--cancel-ui") {
      let cancelled = ScreenshotMarkupEditor(data: original, preferPin: true,
        folder: FileManager.default.temporaryDirectory)!
      let cancelTask = Task { await cancelled.edit() }
      try await Task.sleep(for: .milliseconds(250)); cancelled.cancel()
      let cancellation = await cancelTask.value
      precondition(cancellation == nil)
      print("PASS · cancelling screenshot editor without output")
    }
    if CommandLine.arguments.contains("--save-abort-ui") || CommandLine.arguments.contains("--save-ui") {
      let abort = CommandLine.arguments.contains("--save-abort-ui")
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent("markup-smoke-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: folder) }
      let saving = ScreenshotMarkupEditor(data: original, preferPin: false, folder: folder)!
      let saveTask = Task { await saving.edit() }
      try await Task.sleep(for: .milliseconds(250))
      guard let saveWindow = NSApp.windows.first(where: { $0.title.hasPrefix("截图标注") && $0.isVisible }) else {
        fatalError("Save editor did not appear")
      }
      func button(_ title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title { return button }
        for child in view.subviews { if let result = button(title, in: child) { return result } }
        return nil
      }
      saving.document.append(.init(tool: .rectangle,
        points: [.init(x: 10, y: 10), .init(x: 90, y: 80)], color: .red))
      button("保存", in: saveWindow.contentView!)!.performClick(nil)
      try await Task.sleep(for: .milliseconds(350))
      precondition(saveWindow.attachedSheet != nil, "Save panel did not attach")
      if abort {
        saving.abort()
        let saved = await saveTask.value
        precondition(saved == nil)
        print("PASS · terminating editor with save sheet open")
      } else {
        guard let panel = saveWindow.attachedSheet as? NSSavePanel else {
          fatalError("Save panel is not directly addressable")
        }
        panel.nameFieldStringValue = "annotated-smoke.png"
        // Optional manual UI smoke: confirm the temporary filename using the actual Save button.
        print("Confirm the synthetic file in the native save panel: \(panel.nameFieldStringValue), \(String(describing: panel.directoryURL))")
        let deadline = Task { try? await Task.sleep(for: .seconds(90)); if !Task.isCancelled { saving.abort() } }
        defer { deadline.cancel() }
        guard let saved = await saveTask.value, case .save(let url) = saved.destination else {
          fatalError("Editor did not return save destination")
        }
        precondition(url.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL)
        precondition(url.lastPathComponent == "annotated-smoke.png")
        precondition(saved.data != original)
        try saved.data.write(to: url, options: .atomic)
        let savedBytes = try Data(contentsOf: url)
        precondition(savedBytes == saved.data)
        let result = NSBitmapImageRep(data: savedBytes)!
        precondition(result.pixelsWide == 640 && result.pixelsHigh == 320)
        let red = result.colorAt(x: 10, y: 279)!.usingColorSpace(.deviceRGB)!
        precondition(red.redComponent > 0.8 && red.greenComponent < 0.15)
        print("PASS · real Save panel returns temporary destination and annotated PNG is written at native resolution")
      }
    }
  }
}
