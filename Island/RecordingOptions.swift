import SwiftUI

// NSSwitch has no per-control tint. Use the same macOS switch and tint
// environment as the settings form, without touching system preferences.
@Observable final class RecordingAudio {
  var enabled = false
}

struct RecordingAudioSwitch: View {
  @Bindable var audio: RecordingAudio
  var body: some View {
    Toggle("录制系统声音", isOn: $audio.enabled)
      .labelsHidden().toggleStyle(CompactSwitchStyle()).isletButtonTheme()
  }
}

/// Compact setup window shared by the island button and the menu bar entry.
/// A selection does not create a stream or prompt for permissions until Start.
@MainActor
final class RecordingOptionsPanel: NSObject, NSWindowDelegate {
  struct Choice: Equatable {
    let mode: ScreenRecorder.Mode
    let audio: Bool
    let displayID: CGDirectDisplayID?
  }

  // Return can confirm the panel while the pointer is on another display.
  // Bind full-screen capture to the display named when the panel opened.
  private let displayID: CGDirectDisplayID?
  private static func target(_ id: CGDirectDisplayID?) -> (number: Int, screen: NSScreen)? {
    guard let id, id != kCGNullDirectDisplay,
      let (index, screen) = NSScreen.screens.enumerated().first(where: { $0.element.displayID == id })
    else { return nil }
    return (index + 1, screen)
  }

  static func isAvailable(_ displayID: CGDirectDisplayID?, matching size: CGSize? = nil) -> Bool {
    guard let target = target(displayID) else { return false }
    return size == nil || target.screen.frame.size == size
  }

  static func displayDescription(number: Int, name: String, size: CGSize) -> String {
    let title = "将录制显示器 \(number)"
    let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if !label.isEmpty { return "\(title)「\(label)」" }
    // Virtual displays may have no localized name. NSScreen frames are
    // in points, which can differ from the encoded recording resolution.
    return "\(title)（\(Int(size.width.rounded())) × \(Int(size.height.rounded())) 点）"
  }

  private let panel: SetupPanel
  private let modes = NSSegmentedControl(labels: ScreenRecorder.Mode.allCases.map(\.rawValue),
                                             trackingMode: .selectOne, target: nil, action: nil)
  private let audio = RecordingAudio()
  private let detail = NSTextField(wrappingLabelWithString: "")
  private let start = NSButton(title: "开始录屏", target: nil, action: nil)
  private var completion: ((Choice?) -> Void)?

  init(screen: NSScreen, completion: @escaping (Choice?) -> Void) {
    self.completion = completion
    displayID = screen.displayID
    let size = CGSize(width: 404, height: 234)
    let center = CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY)
    panel = SetupPanel(contentRect: CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                                            width: size.width, height: size.height),
                       styleMask: [.titled, .closable, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
    super.init()
    panel.title = "屏幕录制"
    panel.titlebarAppearsTransparent = true
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.isReleasedWhenClosed = false
    panel.isFloatingPanel = true
    panel.becomesKeyOnlyIfNeeded = false
    panel.hidesOnDeactivate = false
    panel.level = .floating
    panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    panel.delegate = self
    panel.onEscape = { [weak self] in self?.cancel(nil) }

    let root = NSView(frame: CGRect(origin: .zero, size: size))
    root.addGlass(radius: 14)
    let heading = NSTextField(labelWithString: "录制范围")
    heading.font = .systemFont(ofSize: 13, weight: .semibold)
    modes.segmentStyle = .rounded
    modes.segmentDistribution = .fillEqually
    modes.selectedSegment = 0
    modes.target = self
    modes.action = #selector(modeChanged)
    modes.setAccessibilityLabel("录制范围")
    for (index, mode) in ScreenRecorder.Mode.allCases.enumerated() {
      let symbol: String
      switch mode {
      case .display: symbol = "display"
      case .region: symbol = "rectangle.dashed"
      case .window: symbol = "macwindow"
      }
      modes.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), forSegment: index)
      modes.setImageScaling(.scaleProportionallyDown, forSegment: index)
    }
    detail.textColor = .secondaryLabelColor
    detail.font = .systemFont(ofSize: 12)
    detail.maximumNumberOfLines = 1
    detail.lineBreakMode = .byTruncatingTail

    let sound = NSTextField(labelWithString: "录制系统声音")
    sound.font = .systemFont(ofSize: 13, weight: .medium)
    let note = NSTextField(labelWithString: "仅包含 Mac 播放的声音，不录制麦克风。")
    note.font = .systemFont(ofSize: 12)
    note.textColor = .secondaryLabelColor
    let audioSwitch = NSHostingView(rootView: RecordingAudioSwitch(audio: audio))
    audioSwitch.setAccessibilityLabel(sound.stringValue)
    let switchSize = audioSwitch.fittingSize
    let divider = NSBox()
    divider.boxType = .separator
    let cancel = NSButton(title: "取消", target: self, action: #selector(cancel(_:)))
    cancel.bezelStyle = .rounded
    cancel.keyEquivalent = "\u{1b}"
    start.target = self
    start.action = #selector(confirm(_:))
    start.bezelStyle = .rounded
    start.keyEquivalent = "\r"
    panel.defaultButtonCell = start.cell as? NSButtonCell

    let controls: [(NSView, CGRect)] = [
      (heading, CGRect(x: 18, y: 174, width: 368, height: 19)),
      (modes, CGRect(x: 18, y: 139, width: 368, height: 29)),
      (detail, CGRect(x: 18, y: 113, width: 368, height: 20)),
      (sound, CGRect(x: 18, y: 87, width: 280, height: 18)),
      (note, CGRect(x: 18, y: 66, width: 292, height: 18)),
      (audioSwitch, CGRect(origin: CGPoint(x: 386 - switchSize.width, y: 85 - switchSize.height / 2),
                           size: switchSize)),
      (divider, CGRect(x: 18, y: 54, width: 368, height: 1)),
      (cancel, CGRect(x: 203, y: 11, width: 84, height: 32)),
      (start, CGRect(x: 291, y: 11, width: 99, height: 32)),
    ]
    for (view, frame) in controls { view.frame = frame; root.addSubview(view) }
    panel.contentView = root
    applyTheme()
    NotificationCenter.default.addObserver(self, selector: #selector(screensChanged(_:)),
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    modeChanged()
  }

  private func applyTheme() {
    withObservationTracking {
      let theme = ButtonTheme.current
      let accent = theme == .system ? nil : theme.nsColor
      modes.selectedSegmentBezelColor = accent
      start.bezelColor = accent
    } onChange: { [weak self] in
      Task { @MainActor in self?.applyTheme() }
    }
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
  @objc private func screensChanged(_ notification: Notification) {
    // Refresh numbering and size without switching to the panel's new screen.
    if selectedMode == .display { modeChanged() }
  }

  @objc private func modeChanged() {
    start.isEnabled = true
    switch selectedMode {
    case .display:
      if let target = Self.target(displayID) {
        detail.stringValue = Self.displayDescription(number: target.number,
          name: target.screen.localizedName, size: target.screen.frame.size)
      } else {
        detail.stringValue = "显示器已断开，请重新选择录屏范围。"
        start.isEnabled = false
      }
      start.title = "开始录屏"
    case .region:
      detail.stringValue = "拖动框选范围，松开鼠标开始录制。"
      start.title = "选择区域"
    case .window:
      detail.stringValue = "在系统选择器中选取要录制的窗口。"
      start.title = "选择窗口"
    }
    detail.toolTip = detail.stringValue
  }

  @objc private func confirm(_ sender: Any?) {
    let mode = selectedMode
    guard mode != .display || Self.isAvailable(displayID) else {
      modeChanged()
      return
    }
    finish(Choice(mode: mode, audio: audio.enabled, displayID: mode == .display ? displayID : nil))
  }
  @objc func cancel(_ sender: Any?) { finish(nil) }
  func windowWillClose(_ notification: Notification) { finish(nil, close: false) }

  private func finish(_ choice: Choice?, close: Bool = true) {
    guard let callback = completion else { return }
    completion = nil
    NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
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

private extension NSScreen {
  var displayID: CGDirectDisplayID? {
    deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
  }
}
