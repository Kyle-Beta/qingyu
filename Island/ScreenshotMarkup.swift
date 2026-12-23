import AppKit
import ImageIO
import UniformTypeIdentifiers

/// All coordinates use image pixels (origin at bottom left), not window points.
/// The draft is independent of the fitted canvas so resizing never changes output.
@MainActor
final class ScreenshotMarkup {
  enum Tool: Int, CaseIterable {
    case rectangle, arrow, pen, text, mosaic, ellipse, highlighter
    var title: String { ["矩形", "箭头", "画笔", "文字", "马赛克", "椭圆", "荧光笔"][rawValue] }
  }
  struct Mark {
    var tool: Tool
    var points: [CGPoint]
    var color: NSColor
    var text: String = ""
    var lineWidth: CGFloat = 3
  }

  let source: CGImage
  let original: Data
  let logicalSize: CGSize
  private(set) var marks: [Mark] = []
  var size: CGSize { CGSize(width: source.width, height: source.height) }
  var bounds: CGRect { CGRect(origin: .zero, size: size) }
  var pixelScale: CGFloat { max(1, size.width / max(1, logicalSize.width)) }
  private lazy var originalImage = NSImage(cgImage: source, size: size)

  init?(data: Data) {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
      image.width > 0, image.height > 0 else { return nil }
    self.original = data
    source = image
    logicalSize = NSImage(data: data)?.size ?? CGSize(width: image.width, height: image.height)
  }

  static func fitted(_ size: CGSize, in bounds: CGRect) -> CGRect {
    guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
    let scale = min(bounds.width / size.width, bounds.height / size.height)
    let fitted = CGSize(width: size.width * scale, height: size.height * scale)
    return CGRect(x: bounds.midX - fitted.width / 2, y: bounds.midY - fitted.height / 2,
                  width: fitted.width, height: fitted.height)
  }

  func imagePoint(_ point: CGPoint, in fitted: CGRect) -> CGPoint {
    guard fitted.width > 0, fitted.height > 0 else { return .zero }
    return CGPoint(x: min(size.width, max(0, (point.x - fitted.minX) / fitted.width * size.width)),
                   y: min(size.height, max(0, (point.y - fitted.minY) / fitted.height * size.height)))
  }

  func append(_ mark: Mark) {
    guard let a = mark.points.first, let b = mark.points.last else { return }
    switch mark.tool {
    case .text: guard !mark.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    case .rectangle, .mosaic, .ellipse: guard abs(a.x-b.x) >= 2 && abs(a.y-b.y) >= 2 else { return }
    case .arrow: guard hypot(a.x-b.x, a.y-b.y) >= 2 else { return }
    case .pen, .highlighter: break
    }
    marks.append(mark)
  }

  func undo() { if !marks.isEmpty { marks.removeLast() } }

  func png() -> Data? {
    if marks.isEmpty { return original }
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: source.width,
      pixelsHigh: source.height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    draw()
    NSGraphicsContext.restoreGraphicsState()
    // Keep Retina physical size as well as native pixel dimensions.
    bitmap.size = logicalSize
    return bitmap.representation(using: .png, properties: [:])
  }

  func draw(preview: Mark? = nil) {
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(rect: bounds).addClip()
    originalImage.draw(in: bounds, from: .zero, operation: .copy, fraction: 1)
    for mark in marks { draw(mark) }
    if let preview { draw(preview) }
    NSGraphicsContext.restoreGraphicsState()
  }

  private func draw(_ mark: Mark) {
    guard let a = mark.points.first, let b = mark.points.last else { return }
    let width = max(1, mark.lineWidth) * pixelScale * (mark.tool == .highlighter ? 4 : 1)
    (mark.tool == .highlighter ? mark.color.withAlphaComponent(0.35) : mark.color).set()
    let path = NSBezierPath()
    path.lineWidth = width
    path.lineCapStyle = .round
    path.lineJoinStyle = .round
    switch mark.tool {
    case .rectangle:
      path.appendRect(Self.rect(a, b))
      path.stroke()
    case .ellipse:
      path.appendOval(in: Self.rect(a, b))
      path.stroke()
    case .arrow:
      let length = hypot(b.x - a.x, b.y - a.y)
      guard length > 0 else { return }
      let angle = atan2(b.y-a.y, b.x-a.x)
      let head = min(length * 0.55, 14 * pixelScale)
      path.move(to: a)
      path.line(to: b)
      for sign: CGFloat in [-1, 1] {
        path.move(to: b)
        path.line(to: CGPoint(x: b.x - head * cos(angle + sign * .pi/6),
                              y: b.y - head * sin(angle + sign * .pi/6)))
      }
      path.stroke()
    case .pen, .highlighter:
      if mark.points.count == 1 {
        NSBezierPath(ovalIn: CGRect(x: a.x - width/2, y: a.y - width/2, width: width, height: width)).fill()
      } else {
        path.move(to: a)
        for p in mark.points.dropFirst() { path.line(to: p) }
        path.stroke()
      }
    case .text:
      let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 17 * pixelScale, weight: .medium),
        .foregroundColor: mark.color
      ]
      let string = mark.text as NSString
      let extent = string.size(withAttributes: attrs)
      string.draw(at: CGPoint(x: a.x, y: a.y - extent.height), withAttributes: attrs)
    case .mosaic:
      drawMosaic(Self.rect(a, b))
    }
  }

  static func rect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
    CGRect(x: min(a.x,b.x), y: min(a.y,b.y), width: abs(a.x-b.x), height: abs(a.y-b.y))
  }

  private func drawMosaic(_ rect: CGRect) {
    let clipped = rect.integral.intersection(bounds)
    guard !clipped.isEmpty,
      let cropped = source.cropping(to: CGRect(x: clipped.minX, y: size.height - clipped.maxY,
                                               width: clipped.width, height: clipped.height)) else { return }
    let block = 14 * pixelScale
    let w = max(1, Int((clipped.width / block).rounded(.up)))
    let h = max(1, Int((clipped.height / block).rounded(.up)))
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    ctx.interpolationQuality = .medium
    ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let pixelated = ctx.makeImage() else { return }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current?.imageInterpolation = .none
    NSImage(cgImage: pixelated, size: clipped.size).draw(in: clipped, from: .zero, operation: .copy, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
  }

  static func copy(_ data: Data, to board: NSPasteboard = .general) -> Bool {
    guard let image = NSImage(data: data), image.isValid else { return false }
    let item = NSPasteboardItem()
    item.setData(data, forType: .png)
    if let tiff = image.tiffRepresentation { item.setData(tiff, forType: .tiff) }
    board.clearContents()
    return board.writeObjects([item])
  }
}

@MainActor
final class ScreenshotMarkupCanvas: NSView {
  let document: ScreenshotMarkup
  var tool: ScreenshotMarkup.Tool = .rectangle
  var color: NSColor = .systemRed
  var textValue: () -> String = { "" }
  var changed: () -> Void = {}
  private var draft: ScreenshotMarkup.Mark?
  var imageRect: CGRect { ScreenshotMarkup.fitted(document.size, in: bounds.insetBy(dx: 8, dy: 8)) }

  init(document: ScreenshotMarkup) {
    self.document = document
    super.init(frame: .zero)
    setAccessibilityLabel("截图标注画布")
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
  override var acceptsFirstResponder: Bool { true }
  override func resetCursorRects() { addCursorRect(imageRect, cursor: .crosshair) }
  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    window?.invalidateCursorRects(for: self)
    needsDisplay = true
  }
  override func draw(_ dirtyRect: NSRect) {
    NSColor.controlBackgroundColor.setFill()
    dirtyRect.fill()
    guard let context = NSGraphicsContext.current?.cgContext, !imageRect.isEmpty else { return }
    context.saveGState()
    context.translateBy(x: imageRect.minX, y: imageRect.minY)
    context.scaleBy(x: imageRect.width / document.size.width, y: imageRect.height / document.size.height)
    document.draw(preview: draft)
    context.restoreGState()
  }

  override func mouseDown(with event: NSEvent) {
    let p = convert(event.locationInWindow, from: nil)
    guard imageRect.contains(p) else { return }
    window?.makeFirstResponder(self)
    let point = document.imagePoint(p, in: imageRect)
    if tool == .text {
      document.append(.init(tool: tool, points: [point], color: color, text: textValue()))
      changed()
    } else {
      draft = .init(tool: tool, points: [point], color: color)
    }
    needsDisplay = true
  }
  override func mouseDragged(with event: NSEvent) {
    guard var next = draft else { return }
    let p = document.imagePoint(convert(event.locationInWindow, from: nil), in: imageRect)
    if next.tool == .pen || next.tool == .highlighter { next.points.append(p) }
    else { next.points = [next.points[0], p] }
    draft = next
    needsDisplay = true
  }
  override func mouseUp(with event: NSEvent) {
    guard draft != nil else { return }
    mouseDragged(with: event)
    if let draft { document.append(draft) }
    draft = nil
    changed()
    needsDisplay = true
  }
  func undoMark() {
    draft = nil
    document.undo()
    changed()
    needsDisplay = true
  }
}

@MainActor
final class ScreenshotMarkupEditor: NSObject, NSWindowDelegate {
  enum Destination { case shelf, pin, copy, save(URL) }
  struct Result { let data: Data; let destination: Destination }
  let document: ScreenshotMarkup
  let canvas: ScreenshotMarkupCanvas
  private let preferPin: Bool
  private let folder: URL
  private var panel: NSPanel?
  private var pending: CheckedContinuation<Result?, Never>?
  private var keyMonitor: Any?
  private var savePanel: NSSavePanel?
  private let toolPicker = NSSegmentedControl(labels: ScreenshotMarkup.Tool.allCases.map(\.title),
                                               trackingMode: .selectOne, target: nil, action: nil)
  private let colorPicker = NSColorWell()
  private let textField = NSTextField(string: "")
  private let undoButton = NSButton(title: "撤销", target: nil, action: nil)
  private let hint = NSTextField(labelWithString: "")
  init?(data: Data, preferPin: Bool, folder: URL) {
    guard let doc = ScreenshotMarkup(data: data) else { return nil }
    self.document = doc
    canvas = ScreenshotMarkupCanvas(document: doc)
    self.preferPin = preferPin
    self.folder = folder
  }

  func edit() async -> Result? {
    guard pending == nil, panel == nil, !Task.isCancelled else { return nil }
    return await withCheckedContinuation { continuation in
      pending = continuation
      show()
    }
  }

  private func show() {
    guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
      ?? NSScreen.main else { finish(nil); return }
    let width = min(max(580, document.logicalSize.width + 28), max(360, screen.visibleFrame.width - 32), 1300)
    let height = min(max(300, document.logicalSize.height + 113), max(240, screen.visibleFrame.height - 56), 950)
    let frame = CGRect(x: screen.visibleFrame.midX - width/2, y: screen.visibleFrame.midY - height/2,
                       width: width, height: height)
    let window = EditorPanel(contentRect: frame, styleMask: [.titled, .closable, .resizable, .utilityWindow],
                             backing: .buffered, defer: false)
    window.title = "截图标注 · \(Int(document.size.width)) × \(Int(document.size.height))"
    window.isReleasedWhenClosed = false
    window.level = .floating
    window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    window.hidesOnDeactivate = false
    window.delegate = self
    window.minSize = NSSize(width: min(width, 580), height: 250)
    panel = window

    toolPicker.selectedSegment = 0
    toolPicker.target = self; toolPicker.action = #selector(changeTool)
    toolPicker.setAccessibilityLabel("标注工具")
    colorPicker.color = .systemRed
    colorPicker.target = self; colorPicker.action = #selector(changeColor)
    colorPicker.setAccessibilityLabel("标注颜色")
    textField.placeholderString = "输入文字后点击图片"
    textField.setAccessibilityLabel("标注文字")
    textField.isHidden = true
    textField.setContentHuggingPriority(.defaultLow, for: .horizontal)
    textField.widthAnchor.constraint(greaterThanOrEqualToConstant: 105).isActive = true
    undoButton.target = self; undoButton.action = #selector(undo)
    undoButton.bezelStyle = .rounded
    undoButton.isEnabled = false
    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let toolbar = NSStackView(views: [toolPicker, colorPicker, undoButton, spacer])
    toolbar.spacing = 8
    toolbar.alignment = .centerY
    let textRow = NSStackView(views: [hint, textField])
    textRow.spacing = 8
    textRow.alignment = .centerY
    hint.textColor = .secondaryLabelColor
    hint.font = .systemFont(ofSize: 11)
    hint.lineBreakMode = .byTruncatingTail
    hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let footer = NSStackView(views: [
      button("取消", #selector(cancel)), NSView(),
      button("复制", #selector(copyResult)), button("保存", #selector(saveResult)),
      button(preferPin ? "上岛 / OCR" : "贴图", preferPin ? #selector(shelfResult) : #selector(pinResult)),
      button(preferPin ? "完成贴图" : "完成上岛", preferPin ? #selector(pinResult) : #selector(shelfResult), primary: true)
    ])
    footer.alignment = .centerY
    footer.spacing = 8
    let content = NSView()
    window.contentView = content
    let stack = NSStackView(views: [canvas, toolbar, textRow, footer])
    stack.orientation = .vertical
    stack.alignment = .width
    stack.spacing = 6
    stack.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
      stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
      stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 6),
      stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
      canvas.heightAnchor.constraint(greaterThanOrEqualToConstant: 100)
    ])
    canvas.setContentHuggingPriority(.defaultLow, for: .vertical)
    canvas.changed = { [weak self] in self?.updateUndo() }
    canvas.textValue = { [weak self] in self?.textField.stringValue ?? "" }
    updateHint()
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, event.window === self.panel, self.savePanel == nil else { return event }
      if event.keyCode == 53 { self.cancel(); return nil }
      if event.modifierFlags.contains(.command), !(self.panel?.firstResponder is NSTextView) {
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "z": self.undo(); return nil
        case "c": self.copyResult(); return nil
        default: break
        }
      }
      return event
    }
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(canvas)
    NSApp.activate(ignoringOtherApps: true)
  }

  private func button(_ title: String, _ action: Selector, primary: Bool = false) -> NSButton {
    let button = NSButton(title: title, target: self, action: action)
    button.bezelStyle = .rounded
    if primary { button.keyEquivalent = "\r" }
    return button
  }
  private func updateUndo() { undoButton.isEnabled = !document.marks.isEmpty }
  private func updateHint() {
    textField.isHidden = canvas.tool != .text
    hint.stringValue = canvas.tool == .text ? "点击图片添加文本" : "拖动标注 · ⌘Z 撤销 · Esc 取消"
    if canvas.tool == .text { panel?.makeFirstResponder(textField) }
    else { panel?.makeFirstResponder(canvas) }
  }
  @objc private func changeTool() {
    guard let tool = ScreenshotMarkup.Tool(rawValue: toolPicker.selectedSegment) else { return }
    canvas.tool = tool; updateHint()
  }
  @objc private func changeColor() { canvas.color = colorPicker.color }
  @objc private func undo() { canvas.undoMark() }
  @objc private func shelfResult() { complete(.shelf) }
  @objc private func pinResult() { complete(.pin) }
  @objc private func copyResult() { complete(.copy) }
  @objc private func saveResult() {
    guard let panel, savePanel == nil else { return }
    let save = NSSavePanel()
    save.allowedContentTypes = [.png]
    save.nameFieldStringValue = "截图-" + UUID().uuidString.prefix(8) + ".png"
    save.directoryURL = folder
    save.canCreateDirectories = true
    savePanel = save
    save.beginSheetModal(for: panel) { [weak self] response in
      guard let self else { return }
      self.savePanel = nil
      if response == .OK, let url = save.url { self.complete(.save(url)) }
    }
  }
  private func complete(_ destination: Destination) {
    guard let data = document.png() else { hint.stringValue = "无法生成截图，请撤销标注后重试。"; return }
    finish(Result(data: data, destination: destination))
  }
  @objc func cancel() {
    if let savePanel { savePanel.cancel(nil); return }
    finish(nil)
  }
  /// App termination must resume the capture task even if a save sheet was open.
  func abort() {
    if let savePanel {
      self.savePanel = nil
      savePanel.cancel(nil)
    }
    finish(nil)
  }
  func windowWillClose(_ notification: Notification) { finish(nil, close: false) }
  private func finish(_ result: Result?, close: Bool = true) {
    let continuation = pending
    pending = nil
    if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
    let old = panel
    panel = nil
    old?.delegate = nil
    if close { old?.close() }
    continuation?.resume(returning: result)
  }
  private final class EditorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
  }
}
