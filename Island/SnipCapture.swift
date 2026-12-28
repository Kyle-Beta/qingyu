import AppKit
import ScreenCaptureKit
import UniformTypeIdentifiers

private extension ScreenshotMarkup {
  // In-place OCR and exported crops must exclude the same obscured text.
  var ocrRedactions: CaptureRedactions {
    let paths = marks.compactMap { mark -> CGPath? in
      guard mark.tool == .mosaic || mark.tool == .pen else { return nil }
      return CGPath(rect: markBounds(mark).integral, transform: nil)
    }
    return CaptureRedactions(paths: paths, in: bounds)
  }
}

/// Freeze the displays once, select and annotate in the original screen coordinates.
/// Full-display snapshots exist only in memory; only the selected, flattened PNG is delivered.
@MainActor
final class SnipCapture: NSObject {
  struct Snapshot {
    let frame: CGRect                  // AppKit global points, origin bottom-left
    let image: CGImage                 // native display pixels, origin top-left
    let windows: [CGRect]              // display-local points, front-to-back

    static func pixelRect(_ rect: CGRect, points: CGSize, pixels: CGSize) -> CGRect {
      guard points.width > 0, points.height > 0 else { return .null }
      let sx = pixels.width / points.width, sy = pixels.height / points.height
      return CGRect(x: rect.minX * sx, y: (points.height - rect.maxY) * sy,
                    width: rect.width * sx, height: rect.height * sy).integral
        .intersection(CGRect(origin: .zero, size: pixels))
    }
    @MainActor func document(_ rect: CGRect) -> ScreenshotMarkup? {
      let crop = Self.pixelRect(rect, points: frame.size, pixels: CGSize(width: image.width, height: image.height))
      guard !crop.isNull, crop.width >= 2, crop.height >= 2, let cg = image.cropping(to: crop) else { return nil }
      let size = CGSize(width: crop.width * frame.width / CGFloat(image.width),
                        height: crop.height * frame.height / CGFloat(image.height))
      return ScreenshotMarkup(source: cg, logicalSize: size)
    }
  }

  private let preferPin: Bool
  private let folder: URL
  private let board: NSPasteboard
  private(set) var redactions = CaptureRedactions.empty
  private var panels: [SnipPanel] = []
  private let displayRouter = CaptureDisplayRouter()
  private var pending: CheckedContinuation<ScreenshotMarkupEditor.Result?, Never>?
  private var keyMonitor: Any?
  private var savePanel: NSSavePanel?
  private var exporting: Task<Void, Never>?
  private var cancelled = false
  private weak var previousApp: NSRunningApplication?
  init(preferPin: Bool, folder: URL, board: NSPasteboard = .general) {
    self.preferPin = preferPin
    self.folder = folder
    self.board = board
  }

  func capture() async throws -> ScreenshotMarkupEditor.Result? {
    let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    try Task.checkCancellation()
    if cancelled { return nil }
    var snapshots: [Snapshot] = []
    for screen in NSScreen.screens {
      guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32,
        let display = shareable.displays.first(where: { $0.displayID == id }) else { continue }
      let filter = SCContentFilter(display: display, excludingWindows: [])
      let config = SCStreamConfiguration()
      let scale = CGFloat(filter.pointPixelScale)
      config.width = max(2, Int((screen.frame.width * scale).rounded()))
      config.height = max(2, Int((screen.frame.height * scale).rounded()))
      config.showsCursor = false
      let topBounds = CGDisplayBounds(id)
      let visible = try CapturePrivacy.visibleWindows()
      let raw = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
      try Task.checkCancellation()
      if cancelled { return nil }
      guard CGDisplayBounds(id) == topBounds else { throw CapturePrivacy.Unavailable() }
      let blocks = try CapturePrivacy.captureBlocks(before: visible, after: CapturePrivacy.visibleWindows(),
                                                    display: topBounds)
      let image = try CapturePrivacy.masked(raw, size: screen.frame.size, blocks: blocks)
      let local = visible.compactMap { info -> CGRect? in
        guard info[kCGWindowLayer as String] as? Int == 0,
          (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
          let dict = info[kCGWindowBounds as String] as? [String: Any],
          let window = CGRect(dictionaryRepresentation: dict as CFDictionary) else { return nil }
        let hit = window.intersection(topBounds)
        guard !hit.isNull, hit.width >= 16, hit.height >= 16 else { return nil }
        return CGRect(x: hit.minX - topBounds.minX, y: topBounds.maxY - hit.maxY,
                      width: hit.width, height: hit.height)
      }
      snapshots.append(Snapshot(frame: screen.frame, image: image, windows: local))
    }
    guard !snapshots.isEmpty else { throw CocoaError(.fileReadUnknown) }
    try Task.checkCancellation()
    return await select(snapshots)
  }

  /// Also used by UI tests with synthetic display pixels rather than private desktop content.
  func select(_ snapshots: [Snapshot]) async -> ScreenshotMarkupEditor.Result? {
    guard !snapshots.isEmpty, !cancelled, !Task.isCancelled, pending == nil else { return nil }
    previousApp = NSWorkspace.shared.frontmostApplication
    return await withCheckedContinuation { continuation in
      pending = continuation
      for snapshot in snapshots {
        let panel = SnipPanel(contentRect: snapshot.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        // The shared display router acquires keyboard focus as soon as the
        // capture opens, including for Escape before the first click.
        panel.becomesKeyOnlyIfNeeded = false
        panel.isFloatingPanel = true
        panel.worksWhenModal = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = true; panel.backgroundColor = .black; panel.hasShadow = false
        panel.isReleasedWhenClosed = false; panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        let overlay = SnipView(snapshot: snapshot, preferPin: preferPin, board: board)
        overlay.onSelect = { [weak self, weak overlay] in
          guard let self, let overlay, let panel = overlay.window as? SnipPanel else { return }
          self.displayRouter.show(panel, among: self.panels)
          for other in self.panels where other !== panel { (other.contentView as? SnipView)?.resetSelection() }
        }
        overlay.onFinish = { [weak self, weak overlay] destination in
          if let overlay { self?.submit(overlay, destination) }
        }
        overlay.onCancel = { [weak self] in self?.abort() }
        overlay.onSave = { [weak self, weak overlay] in if let overlay { self?.save(overlay) } }
        panel.contentView = overlay
        panel.setFrame(snapshot.frame, display: false)
        panels.append(panel)
      }
      keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self, self.savePanel == nil, self.exporting == nil, let panel = (event.window ?? NSApp.keyWindow) as? SnipPanel,
          self.panels.contains(where: { $0 === panel }), let view = panel.contentView as? SnipView else { return event }
        return view.handleKey(event) ? nil : event
      }
      NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
        name: NSApplication.didChangeScreenParametersNotification, object: nil)
      displayRouter.start(panels: { [weak self] in self?.panels ?? [] }, canSwitch: { [weak self] panel in
        guard let self, self.pending != nil, self.savePanel == nil, self.exporting == nil,
              let view = panel.contentView as? SnipView else { return false }
        return view.canSwitchDisplays
      }, onShow: { panel in (panel.contentView as? SnipView)?.trackCurrentPosition() })
    }
  }

  private func submit(_ view: SnipView, _ destination: ScreenshotMarkupEditor.Destination) {
    guard pending != nil, exporting == nil, savePanel == nil else { return }
    let generation = destination == .copy ? board.changeCount : nil
    guard let document = view.document, let pixels = document.renderedImage() else {
      NSSound.beep()
      restore(view)
      return
    }
    let size = document.logicalSize
    if destination == .shelf || destination == .pin || destination == .copy {
      redactions = document.ocrRedactions
    }
    for window in panels { window.orderOut(nil) }
    exporting = Task { [weak self] in
      let result = await ScreenshotMarkup.encode(pixels, size: size, forCopy: destination == .copy)
      guard !Task.isCancelled, let self else { return }
      self.exporting = nil
      guard let result else {
        NSSound.beep()
        self.restore(view)
        return
      }
      self.finish(.init(data: result.png, destination: destination, tiff: result.tiff,
                        copyGeneration: generation))
    }
  }
  private func restore(_ view: SnipView) {
    if let panel = view.window as? SnipPanel { displayRouter.show(panel, among: panels) }
  }
  private func save(_ view: SnipView) {
    guard savePanel == nil, exporting == nil, view.document != nil else { return }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.png]; panel.directoryURL = folder
    panel.nameFieldStringValue = "截图-" + UUID().uuidString.prefix(8) + ".png"
    panel.canCreateDirectories = true
    savePanel = panel
    // Avoid a save sheet underneath a level-screenSaver capture overlay.
    for window in panels { window.orderOut(nil) }
    NSApp.activate(ignoringOtherApps: true) // Only when the user opens the native save dialog.
    panel.begin { [weak self, weak view] response in
      guard let self, self.savePanel === panel, let view else { return }
      self.savePanel = nil
      if response == .OK, let url = panel.url { self.submit(view, .save(url)) }
      else { self.restore(view) }
    }
  }
  @objc private func screenChanged() {
    // A submitted crop has its own pixels. Only an interactive selection still
    // depends on display geometry. Explicit abort() remains available at quit.
    if exporting == nil { abort() }
  }
  func abort() {
    cancelled = true
    if let panel = savePanel { savePanel = nil; panel.cancel(nil) }
    finish(nil)
  }
  private func finish(_ result: ScreenshotMarkupEditor.Result?) {
    displayRouter.stop()
    exporting?.cancel()
    exporting = nil
    let continuation = pending; pending = nil
    if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
    NotificationCenter.default.removeObserver(self)
    for panel in panels {
      if let view = panel.contentView { CaptureOCRView.current(in: view)?.dismiss() }
      panel.orderOut(nil); panel.close()
    }
    panels.removeAll()
    if let previousApp, previousApp.processIdentifier != getpid(),
      NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
      previousApp.activate(options: [])
    }
    continuation?.resume(returning: result)
  }
  private final class SnipPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func sendEvent(_ event: NSEvent) {
      if event.type == .keyDown, event.keyCode == 53,
        let view = contentView as? SnipView, view.handleKey(event) { return }
      super.sendEvent(event)
    }
  }
}

@MainActor
final class SnipView: NSView, NSTextFieldDelegate {
  let snapshot: SnipCapture.Snapshot
  let preferPin: Bool
  private let board: NSPasteboard
  let base: NSImage
  var onSelect: () -> Void = {}
  var onFinish: (ScreenshotMarkupEditor.Destination) -> Void = { _ in }
  var onCancel: () -> Void = {}
  var onSave: () -> Void = {}
  private(set) var selection: CGRect?
  private(set) var document: ScreenshotMarkup?
  private var hover: CGRect?
  private var anchor: CGPoint?
  private var originalSelection: CGRect?
  private var dragMode: Drag = .new
  private enum Drag { case new, move, resize(Int), mark, moveMark }
  private var draft: ScreenshotMarkup.Mark?
  private(set) var selectedMarkID: UUID?
  private var originalMark: ScreenshotMarkup.Mark?
  private var movedMark: ScreenshotMarkup.Mark?
  private var activeTool: ScreenshotMarkup.Tool?
  private var selectedColor = NSColor.systemRed
  private var lineWidth: CGFloat = 4
  private var textInput: NSTextField?
  private var textAnchor: CGPoint?
  private let toolbar = NSView()
  private let palette = NSView()
  private var toolButtons: [ScreenshotMarkup.Tool:NSButton] = [:]
  private var widthButtons: [NSButton] = []
  private var colorButtons: [NSButton] = []
  private var selectionButton: NSButton!
  private var undoButton: NSButton!
  private let colorChoices: [NSColor] = [.systemRed,.systemOrange,.systemYellow,.systemGreen,.systemBlue,.white,.black]
  private var border: NSColor { ButtonTheme.current.nsColor }
  private var mainWidth: CGFloat = 0
  private var ocr: CaptureOCRView? { CaptureOCRView.current(in: self) }
  // The document only contains the last committed crop. During a drag the
  // visible mosaic or its new position exists solely in the preview.
  private var readyForAction: Bool { anchor == nil && ocr == nil }
  var canSwitchDisplays: Bool { selection == nil && anchor == nil && ocr == nil && textInput == nil }
  func trackCurrentPosition() {
    guard canSwitchDisplays, let window else { return }
    hover = hoveredWindow(window.convertPoint(fromScreen: NSEvent.mouseLocation))
    needsDisplay = true
  }

  init(snapshot: SnipCapture.Snapshot, preferPin: Bool, board: NSPasteboard = .general) {
    self.snapshot = snapshot; self.preferPin = preferPin; self.board = board
    base = NSImage(cgImage: snapshot.image, size: snapshot.frame.size)
    super.init(frame: CGRect(origin: .zero, size: snapshot.frame.size))
    setAccessibilityLabel("截图选区")
    configureToolbar()
    updateToolbarColors()
    toolbar.isHidden = true; palette.isHidden = true
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    window?.acceptsMouseMovedEvents = true
    updateToolbarColors()
  }
  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    updateToolbarColors()
    layoutToolbar()
    needsDisplay = true
  }
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    updateToolbarColors()
    needsDisplay = true
  }
  override func updateTrackingAreas() {
    for area in trackingAreas { removeTrackingArea(area) }
    addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways,.mouseMoved,.mouseEnteredAndExited,.inVisibleRect], owner: self, userInfo: nil))
    super.updateTrackingAreas()
  }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
  private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
  private func clipped(_ rect: CGRect) -> CGRect { rect.standardized.intersection(bounds) }
  private func hoveredWindow(_ point: CGPoint) -> CGRect? { snapshot.windows.first { $0.contains(point) } }
  override func mouseMoved(with event: NSEvent) {
    guard anchor == nil, ocr == nil else { return }
    if let selection,let document,selection.contains(point(event)) {
      let p=document.imagePoint(point(event),in:selection)
      if document.hitTestMark(at:p,includeInterior:activeTool==nil) != nil { NSCursor.openHand.set() }
      else { (activeTool==nil ? NSCursor.arrow : NSCursor.crosshair).set() }
      return
    }
    if selection == nil { hover=hoveredWindow(point(event)); needsDisplay=true }
  }
  override func mouseExited(with event: NSEvent) { if selection == nil { hover = nil; needsDisplay = true } }
  override func rightMouseDown(with event: NSEvent) {
    if let ocr { ocr.dismiss(); return }
    if selectedMarkID != nil { deselectMark() }
    else if selection != nil { resetSelection() }
    else { onCancel() }
  }
  private func deselectMark() {
    selectedMarkID=nil; originalMark=nil; movedMark=nil; draft=nil; anchor=nil
    refresh(); needsDisplay=true
  }

  override func mouseDown(with event: NSEvent) {
    guard ocr == nil else { return }
    let p = point(event)
    commitText()
    window?.makeKey(); window?.makeFirstResponder(self)
    onSelect()
    if let selection, let document {
      // An existing mark remains a separate editable object. The pointer tool
      // selects any mark, and drawing tools can grab a mark on its stroke.
      // Option-drag forces a fresh overlapping annotation.
      let imagePoint=document.imagePoint(p,in:selection)
      let selectedInterior=document.mark(id:selectedMarkID).flatMap { document.markBounds($0).contains(imagePoint) ? $0 : nil }
      if selection.contains(p), !event.modifierFlags.contains(.option),
        let mark=document.hitTestMark(at:imagePoint,includeInterior:activeTool==nil) ?? selectedInterior {
        selectedMarkID=mark.id; originalMark=mark; movedMark=mark
        dragMode = .moveMark; anchor=p; refresh(); needsDisplay=true; NSCursor.closedHand.set(); return
      }
      selectedMarkID=nil
      if event.clickCount == 2, selection.contains(p), activeTool == nil { complete(preferPin ? .pin : .copy); return }
      if let tool = activeTool, selection.contains(p) {
        let imagePoint = document.imagePoint(p, in: selection)
        if tool == .text { startText(at: p, imagePoint: imagePoint); return }
        dragMode = .mark; anchor = p
        draft = .init(tool: tool, points: [imagePoint], color: selectedColor, lineWidth: lineWidth)
        needsDisplay = true; return
      }
      // Moving/resizing after annotation would discard marks. Undo first or right-click to reselect.
      if document.marks.isEmpty, let handle = handleIndex(at: p, rect: selection) {
        dragMode = .resize(handle); originalSelection = selection; anchor = p; return
      }
      if document.marks.isEmpty, activeTool == nil, selection.contains(p) {
        dragMode = .move; originalSelection = selection; anchor = p; return
      }
      if !document.marks.isEmpty { refresh(); needsDisplay=true; return }
    }
    resetSelection(); dragMode = .new; anchor = p; hover = hoveredWindow(p)
    needsDisplay = true
  }
  override func mouseDragged(with event: NSEvent) {
    guard let anchor else { return }
    let p = point(event)
    switch dragMode {
    case .new:
      selection = clipped(ScreenshotMarkup.rect(anchor,p)); hover = nil; layoutToolbar(hide: true)
    case .move:
      if let rect = originalSelection {
        let x = min(bounds.maxX - rect.width, max(bounds.minX, rect.minX + p.x - anchor.x))
        let y = min(bounds.maxY - rect.height, max(bounds.minY, rect.minY + p.y - anchor.y))
        selection = CGRect(x: x,y: y,width: rect.width,height: rect.height); document = nil; layoutToolbar(hide: true)
      }
    case .resize(let index):
      if let rect = originalSelection {
        let fixed = handles(rect)[(index + 4) % 8]
        var next = p
        if index == 1 || index == 5 { next.x = rect.midX }
        if index == 3 || index == 7 { next.y = rect.midY }
        var candidate = ScreenshotMarkup.rect(fixed,next)
        if index == 1 || index == 5 { candidate.origin.x = rect.minX; candidate.size.width = rect.width }
        if index == 3 || index == 7 { candidate.origin.y = rect.minY; candidate.size.height = rect.height }
        selection = clipped(candidate); document = nil; layoutToolbar(hide: true)
      }
    case .moveMark:
      guard let original=originalMark,let selection,let document else { return }
      let dx=(p.x-anchor.x)*document.size.width/selection.width
      let dy=(p.y-anchor.y)*document.size.height/selection.height
      movedMark=document.translated(original,by:CGPoint(x:dx,y:dy))
    case .mark:
      guard var mark = draft, let selection, let document else { return }
      let pixel = document.imagePoint(p, in: selection)
      if mark.tool == .pen || mark.tool == .highlighter { mark.points.append(pixel) }
      else { mark.points = [mark.points[0], pixel] }
      draft = mark
    }
    needsDisplay = true
  }
  override func mouseUp(with event: NSEvent) {
    guard let anchor else { return }
    if case .new = dragMode, hypot(point(event).x-anchor.x,point(event).y-anchor.y) < 4 {
      selection = hoveredWindow(point(event)) ?? bounds
    } else { mouseDragged(with: event) }
    switch dragMode {
    case .mark:
      if let draft { document?.append(draft); selectedMarkID=document?.mark(id:draft.id)?.id }; self.draft=nil
    case .moveMark:
      if let movedMark { document?.move(movedMark) }
      originalMark=nil; movedMark=nil; NSCursor.openHand.set()
    default:
      if let selection, selection.width >= 4, selection.height >= 4 { document = snapshot.document(selection) }
      else { selection = originalSelection; if let selection { document = snapshot.document(selection) } }
      if document == nil { selection = nil }
    }
    self.anchor = nil; originalSelection = nil
    refresh(); needsDisplay = true
  }

  func resetSelection() {
    ocr?.dismiss()
    textInput?.removeFromSuperview(); textInput = nil; textAnchor = nil
    anchor = nil; originalSelection = nil; draft = nil; selectedMarkID=nil; originalMark=nil; movedMark=nil; selection = nil; document = nil
    activeTool = nil; hover = nil; refresh(); needsDisplay = true
  }
  private func handles(_ r: CGRect) -> [CGPoint] {
    [.init(x:r.minX,y:r.minY),.init(x:r.midX,y:r.minY),.init(x:r.maxX,y:r.minY),.init(x:r.maxX,y:r.midY),
     .init(x:r.maxX,y:r.maxY),.init(x:r.midX,y:r.maxY),.init(x:r.minX,y:r.maxY),.init(x:r.minX,y:r.midY)]
  }
  private func handleIndex(at p: CGPoint, rect: CGRect) -> Int? { handles(rect).firstIndex { hypot($0.x-p.x,$0.y-p.y) < 9 } }

  override func draw(_ dirtyRect: CGRect) {
    base.draw(in: bounds, from: .zero, operation: .copy, fraction: 1)
    let r = selection ?? hover
    let dim = NSBezierPath(rect: bounds); dim.windingRule = .evenOdd
    if let r { dim.appendRect(r) }
    NSColor.black.withAlphaComponent(0.48).setFill(); dim.fill()
    if let r, !r.isEmpty {
      if let doc = document, let cg = NSGraphicsContext.current?.cgContext {
        cg.saveGState(); cg.translateBy(x: r.minX, y: r.minY)
        cg.scaleBy(x:r.width/doc.size.width, y:r.height/doc.size.height)
        doc.draw(preview:draft,replacing:movedMark); cg.restoreGState()
        if let mark=movedMark ?? doc.mark(id:selectedMarkID) {
          let b=doc.markBounds(mark),scaleX=r.width/doc.size.width,scaleY=r.height/doc.size.height
          let rect=CGRect(x:r.minX+b.minX*scaleX,y:r.minY+b.minY*scaleY,width:b.width*scaleX,height:b.height*scaleY).insetBy(dx:-4,dy:-4)
          NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect:r).addClip()
          let path=NSBezierPath(rect:rect); path.lineWidth=1.3; path.setLineDash([4,3],count:2,phase:0)
          border.setStroke(); path.stroke(); NSGraphicsContext.restoreGraphicsState()
        }
      }
      border.setStroke(); let outline = NSBezierPath(rect: r.insetBy(dx: -0.5, dy: -0.5)); outline.lineWidth = 1.5; outline.stroke()
      if selection != nil, activeTool == nil, document?.marks.isEmpty != false {
        border.setFill(); for p in handles(r) { NSBezierPath(rect: CGRect(x:p.x-3,y:p.y-3,width:6,height:6)).fill() }
      }
      let label = "\(Int(r.width * CGFloat(snapshot.image.width) / bounds.width)) × \(Int(r.height * CGFloat(snapshot.image.height) / bounds.height))" as NSString
      let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.monospacedDigitSystemFont(ofSize:12,weight:.medium),.foregroundColor:NSColor.labelColor]
      let size = label.size(withAttributes: attrs)
      let y = r.maxY + 31 <= bounds.maxY ? r.maxY + 5 : r.maxY - 31
      let box = CGRect(x:min(max(4,r.minX),bounds.width-size.width-16),y:y,width:size.width+12,height:26)
      IslandGlass.drawSurface(box)
      label.draw(at:.init(x:box.minX+6,y:box.midY-size.height/2),withAttributes:attrs)
    }
  }

  private func configureToolbar() {
    let symbols: [(ScreenshotMarkup.Tool,String)] = [(.rectangle,"rectangle"),(.ellipse,"circle"),(.arrow,"arrow.up.right"),(.pen,"pencil"),(.highlighter,"highlighter"),(.text,"textformat"),(.mosaic,"square.grid.3x3.fill")]
    configureBar(toolbar); configureBar(palette)
    var x: CGFloat = 5
    selectionButton = button("cursorarrow", "选择/移动标记或选区", #selector(selectTool(_:)), tag: -1)
    install(selectionButton, in:toolbar, x:&x)
    for (tool,symbol) in symbols {
      let button = button(symbol,tool.title,#selector(selectTool(_:)),tag:tool.rawValue)
      toolButtons[tool] = button; install(button,in:toolbar,x:&x)
    }
    undoButton = button("arrow.uturn.backward","撤销 ⌘Z",#selector(undo))
    install(undoButton,in:toolbar,x:&x); x += 5
    for (symbol,title,action) in [
      ("text.viewfinder","识别文字 ⇧⌘O",#selector(recognizeText)),
      ("pin","贴图",#selector(pin)),("tray.and.arrow.down","上岛 / OCR",#selector(shelf)),
      ("square.and.arrow.down","保存",#selector(save)),("doc.on.doc","复制 ⌘C",#selector(copyResult)),
      ("xmark","取消 Esc",#selector(cancel)),("checkmark","完成 Enter",#selector(done))
    ] {
      install(button(symbol,title,action),in:toolbar,x:&x)
    }
    mainWidth = x + 5
    var px: CGFloat = 6
    for (i,color) in colorChoices.enumerated() {
      let b = button("circle.fill","颜色",#selector(changeColor(_:)),tag:i)
      b.contentTintColor = color; colorButtons.append(b); install(b,in:palette,x:&px,width:24)
    }
    px += 5
    for (i,width) in [CGFloat(2),4,7].enumerated() {
      let b = NSButton(title:["细","中","粗"][i],target:self,action:#selector(changeWidth(_:)))
      b.tag = i; b.isBordered = false; b.font = .systemFont(ofSize:12); b.contentTintColor = .labelColor
      widthButtons.append(b); install(b,in:palette,x:&px,width:27)
      if width == 4 { b.state = .on }
    }
    palette.frame.size = CGSize(width:px+6,height:36)
  }
  private func configureBar(_ bar: NSView) {
    bar.wantsLayer = true
    bar.layer?.cornerRadius = 10; bar.layer?.cornerCurve = .continuous; bar.layer?.borderWidth = 0.6
    bar.layer?.shadowColor = NSColor.black.cgColor; bar.layer?.shadowOpacity = 0.22; bar.layer?.shadowRadius = 8; bar.layer?.shadowOffset = .init(width:0,height:-2)
    // Opaque native chrome keeps foreground glyphs independent of frozen
    // desktop pixels. The window and controls continue to render at native scale.
    addSubview(bar)
  }
  private func button(_ symbol:String,_ help:String,_ action:Selector,tag:Int = 0)-> NSButton {
    let b = NSButton(image:NSImage(systemSymbolName:symbol,accessibilityDescription:help) ?? NSImage(),target:self,action:action)
    b.isBordered = false; b.imagePosition = .imageOnly; b.contentTintColor = .labelColor; b.tag = tag
    b.symbolConfiguration = .init(pointSize: 16, weight: .medium)
    b.toolTip = help; b.setAccessibilityLabel(help); b.wantsLayer = true; b.layer?.cornerRadius = 7
    return b
  }
  private func install(_ b:NSButton,in bar:NSView,x:inout CGFloat,width:CGFloat = 31) {
    b.frame = CGRect(x:x,y:4,width:width,height:28); bar.addSubview(b); x += width
  }
  static func toolbarFrame(selection r:CGRect, in bounds:CGRect, size:CGSize, gap:CGFloat=6) -> CGRect {
    let x = min(max(bounds.minX+5,r.maxX-size.width), max(bounds.minX+5,bounds.maxX-size.width-5))
    // Prefer below the selection, then above, then inside its bottom edge when it fills the screen.
    let y = r.minY-size.height-gap >= bounds.minY+5 ? r.minY-size.height-gap
      : r.maxY+gap+size.height <= bounds.maxY-5 ? r.maxY+gap
      : max(bounds.minY+5,min(r.minY+gap,bounds.maxY-size.height-5))
    return CGRect(origin:.init(x:x,y:y),size:size)
  }
  private func layoutToolbar(hide:Bool=false) {
    guard !hide, let r=selection, document != nil else { toolbar.isHidden=true; palette.isHidden=true; return }
    // Fit the installed actions on narrow displays.
    let available = min(mainWidth,bounds.width-10)
    toolbar.frame = backingAlignedRect(Self.toolbarFrame(selection:r,in:bounds,size:.init(width:available,height:36)),
      options: .alignAllEdgesNearest)
    toolbar.isHidden=false
    if available < mainWidth {
      let buttons = toolbar.subviews.compactMap { $0 as? NSButton }
      let width = (available - 10) / CGFloat(buttons.count)
      for (index,button) in buttons.enumerated() { button.frame = toolbar.backingAlignedRect(CGRect(x:5+CGFloat(index)*width,y:4,width:width,height:28),
          options: .alignAllEdgesNearest) }
    }
    let pw = palette.frame.width
    let y = toolbar.frame.minY >= palette.frame.height+11 ? toolbar.frame.minY-palette.frame.height-3 : toolbar.frame.maxY+3
    palette.frame.origin = .init(x:min(toolbar.frame.minX,max(5,bounds.width-pw-5)),y:min(max(5,y),bounds.height-palette.frame.height-5))
    palette.frame = backingAlignedRect(palette.frame, options: .alignAllEdgesNearest)
    palette.isHidden = activeTool == nil || activeTool == .mosaic
  }
  private func updateToolbarColors() {
    effectiveAppearance.performAsCurrentDrawingAppearance {
      for bar in [toolbar, palette] {
        bar.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(1).cgColor
        bar.layer?.borderColor = NSColor.separatorColor.cgColor
        let scale = window?.backingScaleFactor ?? 1
        bar.layer?.contentsScale = scale
        bar.layer?.borderWidth = 1 / scale
        for button in bar.subviews.compactMap({ $0 as? NSButton }) {
          button.layer?.contentsScale = scale
        }
      }
      @MainActor func select(_ button: NSButton?, _ active: Bool) {
        button?.layer?.backgroundColor = active ? border.cgColor : nil
        button?.contentTintColor = active ? ButtonTheme.current.selectedInk : .labelColor
      }
      select(selectionButton, activeTool == nil)
      for (tool, b) in toolButtons { select(b, activeTool == tool) }
      for (i, b) in colorButtons.enumerated() {
        b.layer?.borderWidth = selectedColor == colorChoices[i] ? 1.5 : 0
        b.layer?.borderColor = border.cgColor
      }
      for (i, b) in widthButtons.enumerated() {
        b.wantsLayer = true
        b.layer?.cornerRadius = 7
        select(b, lineWidth == [CGFloat(2),4,7][i])
      }
    }
  }
  private func refresh() {
    updateToolbarColors()
    undoButton?.isEnabled = document?.canUndo == true
    layoutToolbar()
  }
  @objc private func selectTool(_ sender:NSButton) { commitText(); activeTool=ScreenshotMarkup.Tool(rawValue:sender.tag); selectedMarkID=nil; refresh(); needsDisplay=true; window?.makeFirstResponder(self) }
  @objc private func changeColor(_ sender:NSButton) { selectedColor=colorChoices[sender.tag]; refresh() }
  @objc private func changeWidth(_ sender:NSButton) { lineWidth=[CGFloat(2),4,7][sender.tag]; refresh() }
  @objc private func undo() {
    guard readyForAction else { return }
    commitText(); document?.undo()
    if document?.mark(id:selectedMarkID)==nil { selectedMarkID=nil }
    refresh(); needsDisplay=true
  }
  @objc private func recognizeText() {
    guard readyForAction, let selection, let document else { return }
    commitText()
    guard let pixels = document.renderedImage() else { NSSound.beep(); return }
    CaptureOCRView.present(in: self, selection: selection, pixels: pixels,
                           excluding: document.ocrRedactions, copyBoard: board)
  }
  @objc private func pin() { complete(.pin) }
  @objc private func shelf() { complete(.shelf) }
  @objc private func copyResult() { complete(.copy) }
  @objc private func done() { complete(preferPin ? .pin : .shelf) }
  @objc private func save() { guard readyForAction else { return }; commitText(); onSave() }
  @objc private func cancel() { onCancel() }
  private func complete(_ destination: ScreenshotMarkupEditor.Destination) {
    guard readyForAction else { return }
    commitText()
    if document != nil { onFinish(destination) } else { NSSound.beep() }
  }

  private func startText(at p:CGPoint,imagePoint:CGPoint) {
    guard let r=selection else { return }
    let width = min(220,max(32,min(r.width,r.maxX-p.x)))
    let field = NSTextField(frame:CGRect(x:max(r.minX,min(p.x,r.maxX-width)),y:max(r.minY,p.y-23),width:width,height:26))
    field.placeholderString="输入文字"; field.font = .systemFont(ofSize:17,weight:.medium); field.textColor=selectedColor
    field.isEditable=true; field.isSelectable=true
    field.delegate=self; field.target=self; field.action=#selector(commitText)
    addSubview(field); textInput=field
    textAnchor = document?.imagePoint(CGPoint(x:field.frame.minX+2,y:min(r.maxY,field.frame.maxY-1)),in:r) ?? imagePoint
    window?.makeKeyAndOrderFront(nil)
    window?.makeFirstResponder(field)
  }
  @objc private func commitText() {
    guard let field=textInput,let point=textAnchor else { return }
    textInput=nil; textAnchor=nil
    let value = (field.currentEditor() as? NSTextView)?.string ?? field.stringValue
    // Remove the field editor as first responder before detaching its owner.
    window?.makeFirstResponder(self)
    let mark=ScreenshotMarkup.Mark(tool:.text,points:[point],color:selectedColor,text:value,lineWidth:lineWidth)
    document?.append(mark); selectedMarkID=document?.mark(id:mark.id)?.id
    field.removeFromSuperview(); refresh(); needsDisplay=true
  }
  func handleKey(_ event:NSEvent)->Bool {
    if event.keyCode == 53 {
      // Preserve candidate-list Escape. Otherwise exit the whole capture,
      // including OCR, selected marks, or uncommitted annotation text.
      if (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
        || (textInput?.currentEditor() as? NSTextView)?.hasMarkedText() == true { return false }
      guard !event.isARepeat else { return true }
      ocr?.dismiss()
      onCancel()
      return true
    }
    if let ocr { return ocr.handleKey(event) }
    if let input=textInput {
      // The menu-bar app may not own the global Edit menu while this panel is key.
      // Route standard text shortcuts to the actual focused field editor.
      if event.modifierFlags.contains(.command), let editor=input.currentEditor() as? NSTextView {
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "v": editor.paste(nil); return true
        case "c": editor.copy(nil); return true
        case "x": editor.cut(nil); return true
        case "a": editor.selectAll(nil); return true
        default: break
        }
      }
      return false
    }
    if event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift],
      event.charactersIgnoringModifiers?.lowercased() == "o" {
      if !event.isARepeat { recognizeText() }
      return true
    }
    if (event.keyCode == 51 || event.keyCode == 117),let id=selectedMarkID {
      guard anchor == nil else { return true }
      document?.delete(id:id); selectedMarkID=nil; refresh(); needsDisplay=true; return true
    }
    if let document, let mark=document.mark(id:selectedMarkID), (123...126).contains(event.keyCode),
       !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.control) {
      guard anchor == nil else { return true }
      let step:CGFloat=event.modifierFlags.contains(.shift) ? 10 : 1
      let delta:CGPoint
      switch event.keyCode { case 123:delta=CGPoint(x:-step,y:0);case 124:delta=CGPoint(x:step,y:0)
      case 125:delta=CGPoint(x:0,y:-step);default:delta=CGPoint(x:0,y:step) }
      document.move(document.translated(mark,by:delta));refresh();needsDisplay=true;return true
    }
    if event.modifierFlags.contains(.command) {
      switch event.charactersIgnoringModifiers?.lowercased() { case "z":undo();return true; case "c":copyResult();return true;case "s":save();return true;default:break }
    }
    if event.keyCode == 36 || event.keyCode == 76 { done();return true }
    if event.keyCode == 49, selection == nil {
      if let hover { selection=hover;document=snapshot.document(hover);refresh();needsDisplay=true;return true }
    }
    return false
  }
}
