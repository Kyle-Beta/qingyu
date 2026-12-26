import AppKit
import NaturalLanguage
import Vision

struct CaptureLine: Sendable {
  let text: String
  let box: CGRect
  static func read(
    _ image: CGImage, excluding redactions: CaptureRedactions = .empty,
    request: VNRecognizeTextRequest = VNRecognizeTextRequest()
  ) throws -> [CaptureLine] {
    try Task.checkCancellation()
    request.recognitionLanguages = ["en-US", "zh-Hans"]
    request.automaticallyDetectsLanguage = true
    request.recognitionLevel = .accurate
    try VNImageRequestHandler(cgImage: image).perform([request])
    try Task.checkCancellation()
    return try (request.results ?? []).compactMap { obs in
      try Task.checkCancellation()
      guard !redactions.overlaps(obs.boundingBox),
        let text = obs.topCandidates(1).first?.string else { return nil }
      return CaptureLine(text: text, box: obs.boundingBox)
    }
  }
}

@MainActor
final class CaptureOCRView: NSView {
  struct TranslationProvider {
    let name: String
    let translate: @MainActor ([String], String) async throws -> [String]
  }
  static var translationProvider: () -> TranslationProvider? = { nil }
  typealias ApplyTranslation = ([CaptureLine], [String]) -> Void

  static func current(in host: NSView) -> CaptureOCRView? {
    host.subviews.first(where: { $0 is CaptureOCRView }) as? CaptureOCRView
  }

  static func present(
    in host: NSView, selection: CGRect, pixels: CGImage, excluding redactions: CaptureRedactions,
    copyBoard: NSPasteboard = .general, translate: Bool = false, apply: ApplyTranslation? = nil
  ) {
    current(in: host)?.dismiss()
    let overlay = CaptureOCRView(frame: host.bounds)
    overlay.selection = selection
    overlay.copyBoard = copyBoard
    overlay.apply = apply
    overlay.autoresizingMask = [.width, .height]
    host.addSubview(overlay)
    host.window?.makeFirstResponder(overlay)
    overlay.read(pixels, excluding: redactions, translate: translate)
  }

  private var selection = CGRect.zero
  private var card = CGRect.zero
  private let original = Pane(title: "识别文字", symbol: "text.viewfinder")
  private let translation = Pane(title: "译文", symbol: "character.bubble")
  private let close = NSButton()
  private let status = NSTextField(labelWithString: "正在识别…")
  private let spinner = NSProgressIndicator()
  private let note = NSTextField(labelWithString: "")
  private let translateButton = NSButton()
  private let applyButton = NSButton()
  private var copyBoard: NSPasteboard = .general
  private var apply: ApplyTranslation?
  private var lines: [CaptureLine] = []
  private var translatedSource: String?
  private var service = CaptureOCRView.translationProvider()
  private var job: Task<Void, Never>?
  private(set) var isReading = false
  private(set) var isTranslating = false
  var recognizedText: String { original.editor.string }
  var translatedText: String { translation.editor.string }

  override init(frame: CGRect) {
    super.init(frame: frame)
    original.owner = self
    translation.owner = self
    close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "关闭")
    close.isBordered = false
    close.contentTintColor = .secondaryLabelColor
    close.toolTip = "返回截图编辑 (Esc)"
    close.target = self
    close.action = #selector(dismiss)
    status.textColor = .secondaryLabelColor
    status.alignment = .center
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isDisplayedWhenStopped = false
    note.font = .systemFont(ofSize: 12)
    note.textColor = .secondaryLabelColor
    note.lineBreakMode = .byTruncatingTail
    translateButton.target = self
    translateButton.action = #selector(translateResult)
    translateButton.bezelStyle = .rounded
    applyButton.title = "应用到截图"
    applyButton.bezelStyle = .rounded
    applyButton.bezelColor = ButtonTheme.current.nsColor
    applyButton.target = self
    applyButton.action = #selector(applyResult)
    for view in [original, translation, close, status, spinner, note, translateButton, applyButton] {
      addSubview(view)
    }
  }

  required init?(coder: NSCoder) { fatalError() }
  deinit { job?.cancel() }

  private func read(_ pixels: CGImage, excluding redactions: CaptureRedactions, translate: Bool) {
    isReading = true
    refresh()
    let request = VNRecognizeTextRequest()
    let worker = Task.detached(priority: .userInitiated) {
      try CaptureLine.read(pixels, excluding: redactions, request: request)
    }
    job = Task { [weak self] in
      let result = await withTaskCancellationHandler {
        await worker.result
      } onCancel: {
        worker.cancel()
        request.cancel()
      }
      guard !Task.isCancelled, let self, self.superview != nil else { return }
      self.isReading = false
      self.job = nil
      switch result {
      case .success(let lines):
        self.lines = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if self.lines.isEmpty {
          self.status.stringValue = "未识别到文字，请调整选区"
        } else {
          self.original.load(self.lines.map(\.text).joined(separator: "\n"))
        }
      case .failure:
        self.status.stringValue = "识别失败，请重试"
      }
      self.refresh()
      if !self.lines.isEmpty {
        self.original.focus()
        if translate { self.translateResult() }
      }
    }
  }

  private static func rows(_ value: String) -> [String] {
    value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
  }

  @objc private func translateResult() {
    guard !isReading, !isTranslating, !lines.isEmpty, !original.editor.hasMarkedText(),
      !translation.editor.hasMarkedText(), let service else { return }
    let source = recognizedText
    var rows = Self.rows(source)
    // Keep user-inserted paragraph breaks locally. The service expects nonempty lines.
    let indices = rows.indices.filter { !rows[$0].trimmingCharacters(in: .whitespaces).isEmpty }
    guard !indices.isEmpty else { return }
    let language = NLLanguageRecognizer.dominantLanguage(for: source)
    let target = language?.rawValue.hasPrefix("zh") == true ? "英文" : "简体中文"
    if window?.firstResponder === translation.editor { window?.makeFirstResponder(original.editor) }
    isTranslating = true
    status.stringValue = "正在翻译为" + target + "…"
    refresh()
    job = Task { [weak self] in
      do {
        try Task.checkCancellation()
        let values = try await service.translate(indices.map { rows[$0] }, target)
        guard !Task.isCancelled, let self, self.superview != nil else { return }
        self.isTranslating = false
        self.job = nil
        // An IME can start composing before didChangeText delivers the edit.
        guard self.recognizedText == source, !self.original.editor.hasMarkedText() else {
          self.refresh("原文已修改，请重新翻译")
          return
        }
        guard values.count == indices.count else {
          self.refresh("翻译行数不匹配，请重试")
          return
        }
        for (index, value) in zip(indices, values) { rows[index] = value }
        self.translatedSource = source
        self.translation.title.stringValue = "译文 · " + target
        self.translation.load(rows.joined(separator: "\n"))
        self.refresh()
        self.translation.focus()
      } catch {
        guard !Task.isCancelled, let self, self.superview != nil else { return }
        self.job = nil
        self.isTranslating = false
        self.service = Self.translationProvider()
        self.refresh(error.localizedDescription)
      }
    }
  }

  private var applicableRows: [String]? {
    guard apply != nil, !isTranslating, translatedSource == recognizedText else { return nil }
    let rows = Self.rows(translatedText)
    guard rows.count == lines.count,
      rows.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
    return rows
  }

  @objc private func applyResult() {
    guard let apply, let rows = applicableRows, !translation.editor.hasMarkedText() else { return }
    apply(lines, rows)
    dismiss()
  }

  private func edited(_ pane: Pane) {
    if pane === original && isTranslating {
      // An in-flight answer belongs to the old text, even if the service ignores cancellation.
      job?.cancel()
      job = nil
      isTranslating = false
    }
    refresh()
  }

  private func refresh(_ message: String? = nil) {
    let hasTranslation = translatedSource != nil
    let stale = hasTranslation && translatedSource != recognizedText
    let busy = isReading || isTranslating
    original.scroll.isHidden = lines.isEmpty
    translation.isHidden = !hasTranslation && !isTranslating
    translation.scroll.isHidden = isTranslating
    for pane in [original, translation] {
      pane.copyButton.isEnabled = !pane.scroll.isHidden && !pane.editor.string.isEmpty
    }
    status.isHidden = !lines.isEmpty && !isTranslating
    if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    translateButton.title = hasTranslation ? "重新翻译" : "AI 翻译"
    translateButton.isEnabled = !busy && service != nil
      && !recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    translateButton.toolTip = service.map { "仅将当前原文发送给 " + $0.name + "，不发送截图" }
      ?? "请在设置中测试 AI 连接"
    applyButton.isHidden = !hasTranslation || apply == nil
    applyButton.isEnabled = applicableRows != nil
    applyButton.toolTip = "按原文位置逐行覆盖，需保留 \(lines.count) 行非空译文。可用 ⌘Z 撤销"
    translateButton.bezelColor = applyButton.isHidden || !applyButton.isEnabled ? ButtonTheme.current.nsColor : nil
    let hint: String
    if let message { hint = message }
    else if isTranslating { hint = "仅发送文字" }
    else if stale { hint = "原文已修改，请重新翻译" }
    else if !applyButton.isHidden && !applyButton.isEnabled { hint = "应用需保留 \(lines.count) 行译文" }
    else if service == nil { hint = "AI 未连接" }
    else { hint = hasTranslation ? "原文和译文均可编辑" : "本机识别 · 可编辑" }
    note.stringValue = hint
    note.toolTip = hint
    needsLayout = true
  }

  private func clearResult() {
    job?.cancel()
    job = nil
    isReading = false
    isTranslating = false
    spinner.stopAnimation(nil)
    apply = nil
    lines = []
    translatedSource = nil
    original.load("")
    translation.load("")
  }

  override func viewWillMove(toSuperview newSuperview: NSView?) {
    if newSuperview == nil { clearResult() }
    super.viewWillMove(toSuperview: newSuperview)
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil, window != nil { clearResult() }
    super.viewWillMove(toWindow: newWindow)
  }

  @objc func dismiss() {
    guard let host = superview else { return }
    window?.makeFirstResponder(host)
    removeFromSuperview()
  }

  private final class Pane: NSView {
    weak var owner: CaptureOCRView?
    let title: NSTextField
    let copyButton = NSButton()
    private let icon = NSImageView()
    let scroll = ResultTextView.scrollableTextView()
    var editor: ResultTextView { scroll.documentView as! ResultTextView }

    init(title: String, symbol: String) {
      self.title = NSTextField(labelWithString: title)
      super.init(frame: .zero)
      self.title.font = .systemFont(ofSize: 14, weight: .semibold)
      icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      icon.contentTintColor = ButtonTheme.current.nsColor
      copyButton.title = "复制"
      copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
      copyButton.imagePosition = .imageLeading
      copyButton.bezelStyle = .rounded
      copyButton.controlSize = .small
      copyButton.toolTip = "复制所选文字，未选择时复制本栏全文 (⌘C)"
      copyButton.setAccessibilityLabel("复制" + title)
      copyButton.target = self
      copyButton.action = #selector(copyResult)
      scroll.borderType = .noBorder
      scroll.drawsBackground = false
      scroll.autohidesScrollers = true
      editor.pane = self
      editor.drawsBackground = false
      editor.isEditable = true
      editor.isSelectable = true
      editor.isRichText = false
      editor.allowsUndo = true
      editor.isContinuousSpellCheckingEnabled = false
      editor.isGrammarCheckingEnabled = false
      editor.isAutomaticDataDetectionEnabled = false
      editor.isAutomaticLinkDetectionEnabled = false
      editor.isAutomaticTextReplacementEnabled = false
      editor.isAutomaticSpellingCorrectionEnabled = false
      editor.isAutomaticQuoteSubstitutionEnabled = false
      editor.isAutomaticDashSubstitutionEnabled = false
      editor.textContainerInset = NSSize(width: 6, height: 9)
      editor.font = .systemFont(ofSize: 14)
      editor.textColor = .labelColor
      editor.setAccessibilityLabel(title)
      for view in [icon, self.title, copyButton, scroll] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError() }

    func load(_ value: String) {
      editor.string = value
      editor.undoManager?.removeAllActions()
      editor.setSelectedRange(NSRange(location: 0, length: 0))
      editor.scrollRangeToVisible(editor.selectedRange())
    }

    func focus() {
      window?.makeFirstResponder(editor)
      editor.setSelectedRange(NSRange(location: 0, length: 0))
    }

    @objc @discardableResult func copyResult() -> Bool {
      guard let owner, owner.superview != nil, copyButton.isEnabled else { return false }
      let range = editor.selectedRange()
      let value = range.length > 0 ? (editor.string as NSString).substring(with: range) : editor.string
      let item = NSPasteboardItem()
      // Also mark cuts and edited translations as transient, just like local OCR.
      guard !value.isEmpty, item.setString(value, forType: .string),
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType")) else { return false }
      owner.copyBoard.clearContents()
      let copied = owner.copyBoard.writeObjects([item])
      owner.refresh(copied ? "已复制" : "复制失败，请重试")
      return copied
    }

    override func layout() {
      super.layout()
      let w = bounds.width, h = bounds.height
      let reserved = owner?.original === self ? 30.0 : 0.0
      icon.frame = NSRect(x: 2, y: h - 30, width: 19, height: 19)
      copyButton.frame = NSRect(x: w - 75 - reserved, y: h - 34, width: 76, height: 28)
      title.frame = NSRect(x: 27, y: h - 31, width: max(0, copyButton.frame.minX - 31), height: 20)
      scroll.frame = NSRect(x: 0, y: 0, width: w, height: max(0, h - 40))
    }

    override func draw(_ dirtyRect: NSRect) {
      let field = NSBezierPath(roundedRect: scroll.frame.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
      NSColor.textBackgroundColor.setFill()
      field.fill()
      NSColor.separatorColor.setStroke()
      field.stroke()
    }
  }

  private final class ResultTextView: NSTextView {
    weak var pane: Pane?
    private let localUndo = UndoManager()
    override var undoManager: UndoManager? { localUndo }
    override var needsPanelToBecomeKey: Bool { true }
    override func didChangeText() {
      super.didChangeText()
      if let pane { pane.owner?.edited(pane) }
    }
    override func cancelOperation(_ sender: Any?) {
      if hasMarkedText() { super.cancelOperation(sender) } else { pane?.owner?.dismiss() }
    }
    override func copy(_ sender: Any?) { pane?.copyResult() }
    override func cut(_ sender: Any?) {
      guard selectedRange().length > 0, pane?.copyResult() == true else { return }
      insertText("", replacementRange: selectedRange())
    }
    override func paste(_ sender: Any?) {
      guard let value = pane?.owner?.copyBoard.string(forType: .string) else { return }
      insertText(value, replacementRange: selectedRange())
    }
    // Native text menus and dragging can export text without the transient flag.
    override func dragSelection(with event: NSEvent, offset: NSSize, slideBack: Bool) -> Bool { false }
    override func menu(for event: NSEvent) -> NSMenu? {
      let menu = NSMenu()
      menu.autoenablesItems = false
      let selected = selectedRange().length > 0
      func item(_ name: String, _ action: Selector, _ key: String, enabled: Bool = true) {
        let item = menu.addItem(withTitle: name, action: action, keyEquivalent: key)
        item.target = self
        item.isEnabled = enabled
      }
      item("剪切", #selector(cut(_:)), "x", enabled: selected)
      item(selected ? "复制所选文字" : "复制全文", #selector(copy(_:)), "c", enabled: !string.isEmpty)
      item("粘贴", #selector(paste(_:)), "v")
      menu.addItem(.separator())
      item("全选", #selector(selectAll(_:)), "a")
      return menu
    }
    override func keyDown(with event: NSEvent) {
      if pane?.owner?.handleKey(event) != true { super.keyDown(with: event) }
    }
  }

  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
  override func cancelOperation(_ sender: Any?) { dismiss() }
  override func mouseDown(with event: NSEvent) {
    if !card.contains(convert(event.locationInWindow, from: nil)) { dismiss() }
  }
  override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
  override func otherMouseDown(with event: NSEvent) { mouseDown(with: event) }
  override func keyDown(with event: NSEvent) { handleKey(event) }
  override func performKeyEquivalent(with event: NSEvent) -> Bool { handleKey(event) }

  @discardableResult func handleKey(_ event: NSEvent) -> Bool {
    let editor = window?.firstResponder as? ResultTextView
    if editor?.hasMarkedText() == true { return false }
    if event.keyCode == 53 { dismiss(); return true }
    guard let editor, editor.pane?.owner === self else { return true }
    let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
    let key = event.charactersIgnoringModifiers?.lowercased()
    if key == "z" && (flags == .command || flags == [.command, .shift]) {
      editor.breakUndoCoalescing()
      if flags.contains(.shift) { editor.undoManager?.redo() } else { editor.undoManager?.undo() }
      return true
    }
    if flags == .command {
      switch key {
      case "a": editor.selectAll(nil)
      case "c": editor.copy(nil)
      case "x": editor.cut(nil)
      case "v": editor.paste(nil)
      default: return !(123...126).contains(event.keyCode)
      }
      return true
    }
    // Let AppKit handle typing, IME, selection and line breaks in either editor.
    return flags.contains(.command) && !(123...126).contains(event.keyCode)
  }

  static func cardFrame(selection: CGRect, in bounds: CGRect, expanded: Bool = false) -> CGRect {
    let area = bounds.insetBy(dx: min(12, bounds.width / 12), dy: min(12, bounds.height / 12))
    var frame = CGRect(origin: area.origin, size: NSSize(
      width: min(396, area.width), height: min(expanded ? 428 : 252, area.height)))
    let selection = selection.intersection(bounds)
    guard !selection.isEmpty else { return frame }
    frame.origin.y = min(area.maxY, max(area.minY + frame.height, selection.maxY)) - frame.height
    if selection.maxX + 12 + frame.width <= area.maxX {
      frame.origin.x = selection.maxX + 12
    } else if selection.minX - 12 - frame.width >= area.minX {
      frame.origin.x = selection.minX - 12 - frame.width
    } else {
      frame.origin.x = min(area.maxX - frame.width, max(area.minX, selection.maxX - frame.width))
      if selection.maxY + 12 + frame.height <= area.maxY {
        frame.origin.y = selection.maxY + 12
      } else if selection.minY - 56 - frame.height >= area.minY {
        frame.origin.y = selection.minY - 56 - frame.height
      } else if max(area.maxX - selection.maxX, selection.minX - area.minX) >= 272 {
        // Prefer a narrower card to covering the selected text.
        let onRight = area.maxX - selection.maxX >= selection.minX - area.minX
        frame.origin.x = onRight ? selection.maxX + 12 : area.minX
        frame.size.width = (onRight ? area.maxX : selection.minX - 12) - frame.minX
      }
    }
    return frame
  }

  override func layout() {
    super.layout()
    card = Self.cardFrame(selection: selection, in: bounds, expanded: !translation.isHidden)
    let x = card.minX, y = card.minY, top = card.maxY, right = card.maxX
    let separateNote = !applyButton.isHidden && card.width < 374
    let bodyHeight = max(4, card.height - (separateNote ? 74 : 52))
    let h = translation.isHidden ? bodyHeight : floor((bodyHeight - 4) / 2)
    original.frame = NSRect(x: x + 12, y: top - 4 - h, width: max(0, card.width - 24), height: h)
    translation.frame = original.frame.offsetBy(dx: 0, dy: -h - 4)
    close.frame = NSRect(x: right - 36, y: top - 37, width: 26, height: 26)
    let center = (isTranslating ? translation : original).frame.midY - 20
    status.frame = NSRect(x: x + 14, y: center - 10, width: max(0, card.width - 28), height: 20)
    spinner.isHidden = h < 110
    spinner.frame = NSRect(x: card.midX - 8, y: center + 14, width: 16, height: 16)
    applyButton.frame = NSRect(x: right - 120, y: y + 8, width: 111, height: 32)
    let end = applyButton.isHidden ? right - 9 : applyButton.frame.minX - 2
    translateButton.frame = NSRect(x: end - 99, y: y + 8, width: 99, height: 32)
    let noteWidth = separateNote ? card.width - 30 : translateButton.frame.minX - x - 20
    note.frame = NSRect(x: x + 15, y: y + (separateNote ? 44 : 15), width: max(0, noteWidth), height: 18)
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    let surface = NSBezierPath(roundedRect: card, xRadius: 16, yRadius: 16)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
    shadow.shadowOffset = NSSize(width: 0, height: -4)
    shadow.shadowBlurRadius = 16
    shadow.set()
    NSColor.windowBackgroundColor.setFill()
    surface.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSColor.separatorColor.setStroke()
    surface.stroke()
  }
}
