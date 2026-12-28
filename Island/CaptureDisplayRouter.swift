import AppKit

/// All eligible displays can have a frozen snapshot ready, but only the
/// current display may have an ordered screenshot overlay. Non-target
/// displays remain live and receive their ordinary input.
@MainActor
final class CaptureDisplayRouter {
  private(set) weak var active: NSPanel?
  private var tracking: Task<Void, Never>?

  static func choose(_ panels: [NSPanel], current: NSPanel?, at point: CGPoint,
                     canSwitch: Bool, pressed: Int) -> NSPanel? {
    guard !panels.isEmpty else { return nil }
    if let current, panels.contains(where: { $0 === current }) {
      // A drag, committed region or editor is always bound to its original screen.
      if !canSwitch || pressed != 0 || current.frame.contains(point) { return current }
      return panels.first { $0.frame.contains(point) } ?? current
    }
    return panels.first { $0.frame.contains(point) } ?? panels.first
  }

  func show(_ panel: NSPanel, among panels: [NSPanel]) {
    guard panels.contains(where: { $0 === panel }) else { return }
    for other in panels where other !== panel { other.orderOut(nil) }
    active = panel
    // A nonactivating panel may remain visually frontmost while another
    // app owns keyboard focus. A user-initiated screenshot needs a key
    // window immediately, including before its first click.
    panel.becomesKeyOnlyIfNeeded = false
    if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(panel.contentView)
  }

  func start(panels: @escaping () -> [NSPanel], canSwitch: @escaping (NSPanel) -> Bool,
             onShow: @escaping (NSPanel) -> Void = { _ in }) {
    stop()
    let available = panels()
    guard let initial = Self.choose(available, current: nil, at: NSEvent.mouseLocation,
                                    canSwitch: true, pressed: 0) else { return }
    show(initial, among: available)
    onShow(initial)
    guard available.count > 1 else { return }
    // Poll only pointer position while the capture is awaiting a region.
    // Do not install a global click/keyboard monitor or intercept other screens.
    tracking = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(32))
        guard !Task.isCancelled, let self else { return }
        guard let current = self.active, canSwitch(current) else { continue }
        let available = panels()
        if let next = Self.choose(available, current: current, at: NSEvent.mouseLocation,
                                  canSwitch: true, pressed: NSEvent.pressedMouseButtons),
           next !== current {
          self.show(next, among: available)
          onShow(next)
        }
      }
    }
  }

  func stop() {
    tracking?.cancel()
    tracking = nil
    active = nil
  }
}
