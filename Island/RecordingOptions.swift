import AppKit

/// Compact setup window shared by the island button and the menu bar entry.
/// A selection does not create a stream or prompt for permissions until Start.
@MainActor
final class RecordingOptionsPanel: NSObject, NSWindowDelegate {
  struct Choice: Equatable {
    let mode: ScreenRecorder.Mode
    let audio: Bool
  }

  private let panel: SetupPanel
  private let modes = RecordingModeControl(labels: ScreenRecorder.Mode.allCases.map(\.rawValue),
                                             trackingMode: .selectOne, target: nil, action: nil)
  private let audio = RecordingChoiceButton(title: "录制系统声音", target: nil, action: nil)
  private let detail = NSTextField(wrappingLabelWithString: "")
  private let start = RecordingActionButton(title: "开始录屏", target: nil, action: nil)
  private var completion: ((Choice?) -> Void)?

  init(screen: NSScreen, completion: @escaping (Choice?) -> Void) {
    self.completion = completion
    let size = CGSize(width: 350, height: 190)
    let center = CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY)
    panel = SetupPanel(contentRect: CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                                            width: size.width, height: size.height),
                       styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
    super.init()
    panel.title = "屏幕录制"
    panel.isReleasedWhenClosed = false
    panel.isFloatingPanel = true
    panel.becomesKeyOnlyIfNeeded = false
    panel.hidesOnDeactivate = false
    panel.level = .floating
    panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    panel.delegate = self
    panel.onEscape = { [weak self] in self?.cancel(nil) }

    let root = NSView(frame: CGRect(origin: .zero, size: size))
    let heading = NSTextField(labelWithString: "录制范围")
    heading.font = .systemFont(ofSize: 13, weight: .semibold)
    modes.segmentStyle = .rounded
    modes.focusRingType = .none
    modes.segmentDistribution = .fillEqually
    modes.selectedSegment = 0
    modes.target = self
    modes.action = #selector(modeChanged)
    modes.setAccessibilityLabel("录制范围")
    detail.textColor = .secondaryLabelColor
    detail.font = .systemFont(ofSize: 12)
    detail.maximumNumberOfLines = 2
    audio.setButtonType(.switch)
    audio.focusRingType = .none
    audio.state = .off
    audio.setAccessibilityLabel("录制系统声音")
    let note = NSTextField(labelWithString: "默认静音，不录制麦克风。")
    note.font = .systemFont(ofSize: 11)
    note.textColor = .secondaryLabelColor
    let divider = NSBox()
    divider.boxType = .separator
    let cancel = RecordingActionButton(title: "取消", target: self, action: #selector(cancel(_:)))
    cancel.focusRingType = .none
    cancel.bezelStyle = .rounded
    cancel.keyEquivalent = "\u{1b}"
    start.primary = true
    start.focusRingType = .none
    start.target = self
    start.action = #selector(confirm(_:))
    start.bezelStyle = .rounded
    start.keyEquivalent = "\r"
    panel.defaultButtonCell = start.cell as? NSButtonCell

    let controls: [(NSView, CGRect)] = [
      (heading, CGRect(x: 18, y: 156, width: 314, height: 19)),
      (modes, CGRect(x: 18, y: 125, width: 314, height: 28)),
      (detail, CGRect(x: 18, y: 92, width: 314, height: 26)),
      (audio, CGRect(x: 18, y: 70, width: 312, height: 22)),
      (note, CGRect(x: 36, y: 51, width: 296, height: 16)),
      (divider, CGRect(x: 18, y: 44, width: 314, height: 1)),
      (cancel, CGRect(x: 168, y: 11, width: 76, height: 28)),
      (start, CGRect(x: 248, y: 11, width: 84, height: 28)),
    ]
    for (view, frame) in controls { view.frame = frame; root.addSubview(view) }
    panel.contentView = root
    modeChanged()
  }

  func front() {
    // An accessory app must receive keyboard events without activating itself
    // or taking focus from the window to be recorded.
    panel.orderFrontRegardless()
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(modes)
  }

  private var selectedMode: ScreenRecorder.Mode {
    let all = ScreenRecorder.Mode.allCases
    return all.indices.contains(modes.selectedSegment) ? all[modes.selectedSegment] : .display
  }
  @objc private func modeChanged() {
    switch selectedMode {
    case .display:
      detail.stringValue = "录制当前显示器；点击开始后立即录制。"
      start.title = "开始录屏"
    case .region:
      detail.stringValue = "下一步在屏幕上拖动选择范围，然后开始录制。"
      start.title = "选择区域"
    case .window:
      detail.stringValue = "下一步选择需要录制的应用窗口，然后开始录制。"
      start.title = "选择窗口"
    }
  }

  @objc private func confirm(_ sender: Any?) {
    finish(Choice(mode: selectedMode, audio: audio.state == .on))
  }
  @objc func cancel(_ sender: Any?) { finish(nil) }
  func windowWillClose(_ notification: Notification) { finish(nil, close: false) }
  func windowDidBecomeKey(_ notification: Notification) { refreshControlFocus() }
  func windowDidResignKey(_ notification: Notification) { refreshControlFocus() }

  private func refreshControlFocus() {
    panel.contentView?.subviews.forEach { $0.needsDisplay = true }
  }

  private func finish(_ choice: Choice?, close: Bool = true) {
    guard let callback = completion else { return }
    completion = nil
    panel.orderOut(nil)
    if close { panel.close() }
    callback(choice)
  }

  private final class SetupPanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
  }
}

// AppKit counterparts of Mono / ChipStyle in Views.swift. Only draw the control
// appearance; AppKit still handles action dispatch, tracking, keyboard navigation,
// default button/escape shortcuts and accessibility roles/states.
private struct RecordingControlPalette {
  let ink: NSColor
  let inverse: NSColor
  let muted: NSColor
  init(_ appearance: NSAppearance) {
    let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    ink = NSColor(white: dark ? 0.95 : 0.08, alpha: 1)
    inverse = NSColor(white: dark ? 0.06 : 1, alpha: 1)
    muted = NSColor(white: dark ? 0.72 : 0.36, alpha: 1)
  }

  func chip(_ rect: CGRect, selected: Bool, pressed: Bool, enabled: Bool = true) {
    let box = pressed ? rect.insetBy(dx: 1, dy: 0.5) : rect
    let color = selected ? ink : ink.withAlphaComponent(0.075)
    color.withAlphaComponent(color.alphaComponent * (enabled ? (pressed ? 0.68 : 1) : 0.45)).setFill()
    NSBezierPath(roundedRect: box, xRadius: box.height / 2, yRadius: box.height / 2).fill()
  }

  func title(_ value: String, in rect: CGRect, selected: Bool, enabled: Bool = true,
             centered: Bool = true) {
    let color = selected ? inverse : ink
    let attrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 13, weight: .medium),
      .foregroundColor: color.withAlphaComponent(enabled ? 1 : 0.45),
    ]
    let text = NSAttributedString(string: value, attributes: attrs)
    let size = text.size()
    let x = centered ? rect.midX - size.width / 2 : rect.minX
    text.draw(at: CGPoint(x: x, y: rect.midY - size.height / 2))
  }

  func focus(_ rect: CGRect) {
    muted.setStroke()
    let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
                            xRadius: rect.height / 2, yRadius: rect.height / 2)
    path.lineWidth = 1
    path.stroke()
  }
}

private extension NSControl {
  var recordingHasFocus: Bool { window?.isKeyWindow == true && window?.firstResponder === self }
}

private final class RecordingActionButton: NSButton {
  var primary = false { didSet { needsDisplay = true } }
  override func draw(_ dirtyRect: NSRect) {
    let palette = RecordingControlPalette(effectiveAppearance)
    let rect = bounds.insetBy(dx: 2, dy: 2)
    palette.chip(rect, selected: primary, pressed: cell?.isHighlighted ?? false, enabled: isEnabled)
    palette.title(title, in: rect, selected: primary, enabled: isEnabled)
    if recordingHasFocus { palette.focus(bounds.insetBy(dx: 0.5, dy: 0.5)) }
  }
  override func becomeFirstResponder() -> Bool { defer { needsDisplay = true }; return super.becomeFirstResponder() }
  override func resignFirstResponder() -> Bool { defer { needsDisplay = true }; return super.resignFirstResponder() }
  override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

private final class RecordingModeControl: NSSegmentedControl {
  private var pressedSegment: Int? = nil
  override func draw(_ dirtyRect: NSRect) {
    guard segmentCount > 0 else { return }
    let palette = RecordingControlPalette(effectiveAppearance)
    palette.chip(bounds.insetBy(dx: 0, dy: 1), selected: false, pressed: false, enabled: isEnabled)
    let width = bounds.width / CGFloat(segmentCount)
    for index in 0..<segmentCount {
      let rect = CGRect(x: bounds.minX + CGFloat(index) * width, y: bounds.minY, width: width, height: bounds.height)
        .insetBy(dx: 2.5, dy: 3)
      let selected = selectedSegment == index
      let pressed = pressedSegment == index
      let enabled = isEnabled && isEnabled(forSegment: index)
      if selected || pressed { palette.chip(rect, selected: selected, pressed: pressed, enabled: enabled) }
      palette.title(label(forSegment: index) ?? "", in: rect, selected: selected, enabled: enabled)
    }
    if recordingHasFocus { palette.focus(bounds) }
  }
  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    if bounds.width > 0, segmentCount > 0 {
      pressedSegment = min(segmentCount - 1, max(0, Int((point.x - bounds.minX) / bounds.width * CGFloat(segmentCount))))
    }
    needsDisplay = true
    displayIfNeeded()
    super.mouseDown(with: event)
    pressedSegment = nil
    needsDisplay = true
  }
  override func becomeFirstResponder() -> Bool { defer { needsDisplay = true }; return super.becomeFirstResponder() }
  override func resignFirstResponder() -> Bool { defer { needsDisplay = true }; return super.resignFirstResponder() }
  override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

private final class RecordingChoiceButton: NSButton {
  override func draw(_ dirtyRect: NSRect) {
    let palette = RecordingControlPalette(effectiveAppearance)
    let checked = state == .on
    let pressed = cell?.isHighlighted ?? false
    let box = CGRect(x: bounds.minX + 2, y: bounds.midY - 7.5, width: 15, height: 15)
    let path = NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4)
    let alpha: CGFloat = isEnabled ? (pressed ? 0.68 : 1) : 0.45
    if checked {
      palette.ink.withAlphaComponent(alpha).setFill()
      path.fill()
      palette.inverse.withAlphaComponent(alpha).setStroke()
      let check = NSBezierPath()
      check.move(to: CGPoint(x: box.minX + 3.3, y: box.midY))
      check.line(to: CGPoint(x: box.minX + 6.2, y: box.minY + 4.2))
      check.line(to: CGPoint(x: box.maxX - 3.2, y: box.maxY - 4.0))
      check.lineCapStyle = .round
      check.lineJoinStyle = .round
      check.lineWidth = 1.6
      check.stroke()
    } else {
      palette.ink.withAlphaComponent(pressed ? 0.13 : 0.075).setFill()
      path.fill()
      palette.muted.withAlphaComponent(alpha * 0.70).setStroke()
      path.lineWidth = 1
      path.stroke()
    }
    let label = CGRect(x: box.maxX + 6, y: bounds.minY,
                       width: max(0, bounds.maxX - box.maxX - 6), height: bounds.height)
    palette.title(title, in: label, selected: false, enabled: isEnabled, centered: false)
    if recordingHasFocus {
      palette.muted.setStroke()
      NSBezierPath(roundedRect: box.insetBy(dx: -2, dy: -2), xRadius: 6, yRadius: 6).stroke()
    }
  }
  override func becomeFirstResponder() -> Bool { defer { needsDisplay = true }; return super.becomeFirstResponder() }
  override func resignFirstResponder() -> Bool { defer { needsDisplay = true }; return super.resignFirstResponder() }
  override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
