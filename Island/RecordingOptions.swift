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
  private let modes = NSSegmentedControl(labels: ScreenRecorder.Mode.allCases.map(\.rawValue),
                                         trackingMode: .selectOne, target: nil, action: nil)
  private let audio = NSButton(checkboxWithTitle: "录制系统声音", target: nil, action: nil)
  private let detail = NSTextField(wrappingLabelWithString: "")
  private let start = NSButton(title: "开始录屏", target: nil, action: nil)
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
    modes.segmentDistribution = .fillEqually
    modes.selectedSegment = 0
    modes.target = self
    modes.action = #selector(modeChanged)
    modes.setAccessibilityLabel("录制范围")
    detail.textColor = .secondaryLabelColor
    detail.font = .systemFont(ofSize: 12)
    detail.maximumNumberOfLines = 2
    audio.state = .off
    audio.setAccessibilityLabel("录制系统声音")
    let note = NSTextField(labelWithString: "默认静音，不录制麦克风。")
    note.font = .systemFont(ofSize: 11)
    note.textColor = .secondaryLabelColor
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
