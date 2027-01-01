import AppKit

/// One state per shortcut invocation, shared by all displays. Holding the
/// shortcut must not be interpreted as a fresh request for control inspection.
@MainActor
final class CaptureShortcut {
  let needsDismissal: Bool
  private var held: NSEvent.ModifierFlags

  init(_ shortcut: NSEvent.ModifierFlags, pressed: NSEvent.ModifierFlags, needsDismissal: Bool) {
    self.needsDismissal = needsDismissal
    held = shortcut.intersection(pressed).intersection([.control, .option])
  }

  func activeModifiers(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
    held.formIntersection(flags)
    return flags.subtracting(held)
  }
}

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
    for other in panels where other !== panel && other.isVisible { other.orderOut(nil) }
    // Selecting a region on the current screen doesn't need another focus change.
    if active === panel, panel.isVisible, panel.isKeyWindow { return }
    active = panel
    panel.animationBehavior = .none
    panel.becomesKeyOnlyIfNeeded = false
    panel.contentView?.layoutSubtreeIfNeeded()
    panel.displayIfNeeded()
    panel.makeKeyAndOrderFront(nil)
    // A nonactivating panel can take keyboard focus without switching apps.
    // Fall back synchronously if the window server didn't give it the keyboard:
    // Escape must still work before the first click.
    if !NSApp.isActive && (!panel.isKeyWindow || NSApp.keyWindow !== panel) {
      NSApp.activate(ignoringOtherApps: true)
      panel.makeKeyAndOrderFront(nil)
    }
    panel.makeFirstResponder(panel.contentView)
  }

  func start(panels: @escaping () -> [NSPanel], canSwitch: @escaping (NSPanel) -> Bool,
             prepare: @escaping (NSPanel, CGPoint) -> Void) {
    stop()
    let available = panels()
    let point = NSEvent.mouseLocation
    guard let initial = Self.choose(available, current: nil, at: point,
                                    canSwitch: true, pressed: 0) else { return }
    prepare(initial, point)
    show(initial, among: available)
    guard available.count > 1 else { return }
    // Poll only pointer position while the capture is awaiting a region.
    // Do not install a global click/keyboard monitor or intercept other screens.
    tracking = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(32))
        guard !Task.isCancelled, let self else { return }
        guard let current = self.active, canSwitch(current) else { continue }
        let available = panels()
        let point = NSEvent.mouseLocation
        if let next = Self.choose(available, current: current, at: point,
                                  canSwitch: true, pressed: NSEvent.pressedMouseButtons),
           next !== current {
          prepare(next, point)
          self.show(next, among: available)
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
