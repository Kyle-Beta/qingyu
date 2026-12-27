import AppKit

func checkDragRegression() {
  let left = CGRect(x: -1280, y: 0, width: 1280, height: 720)
  let right = CGRect(x: 0, y: 0, width: 1440, height: 900)
  let above = left.offsetBy(dx: 0, dy: left.height)
  let top = CGPoint(x: -900, y: left.maxY)
  precondition(WindowLayout.display(at: top, in: [right, left], frame: \.self) == left)
  precondition(WindowLayout.display(at: top, in: [left, above], frame: \.self) == above)
  precondition(WindowLayout.display(at: .init(x: 0, y: 250), in: [left, right], frame: \.self) == right)
  let adjacent = left.offsetBy(dx: left.width, dy: 0)
  for order in [[left, adjacent], [adjacent, left]] {
    for y in [left.maxY - 0.5, left.maxY, left.maxY + 0.5] {
      precondition(WindowLayout.display(at: .init(x: 0, y: y), in: order, frame: \.self) == adjacent)
      precondition(WindowLayout.display(at: .init(x: -0.25, y: y), in: order, frame: \.self) == left)
    }
  }
  let window = CGRect(x: -1200, y: 140, width: 1000, height: 800)
  let grab = CGPoint(x: -820, y: 927)
  var plain = SplitDragGesture(grab: grab, requiresShift: false)
  precondition(plain.hitsTitleBar(window))
  precondition(!plain.hitsTitleBar(window.offsetBy(dx: 0, dy: 100)))
  precondition(!plain.hitsTitleBar(window.offsetBy(dx: 1000, dy: 0)))
  precondition(plain.step(.flagsChanged, shift: true) == .wait)
  precondition(plain.step(.leftMouseUp, shift: false) == .cancel)

  var fast = SplitDragGesture(grab: grab, requiresShift: false)
  precondition(fast.step(.leftMouseDragged, shift: false) == .preview)
  precondition(fast.step(.leftMouseUp, shift: false) == .commit)

  var shifted = SplitDragGesture(grab: grab, requiresShift: true)
  precondition(shifted.step(.leftMouseDragged, shift: true) == .preview)
  precondition(shifted.step(.flagsChanged, shift: false) == .cancel)
  precondition(shifted.step(.leftMouseUp, shift: false) == .cancel)
  print("PASS · edge snap ignores clicks, preserves fast drags and cancels on Shift release")
}

@MainActor
func checkEdgeLayout(_ desktop: Desktop) async throws {
  let screen = NSScreen.main!
  let visible = screen.visibleFrame
  let corner = CGPoint(x: screen.frame.minX + 3, y: screen.frame.minY + 3)
  let frame = CGRect(x: visible.midX - 180, y: visible.midY - 120, width: 360, height: 240)
  let window = NSWindow(contentRect: frame, styleMask: [.resizable, .borderless],
                        backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  window.orderFrontRegardless()
  let split = desktop.split
  defer { split.dismiss(); window.orderOut(nil) }
  for trigger in [SplitController.Trigger.option, .shortcut] {
    window.setFrame(frame, display: true)
    split.show(holding: trigger, localWindow: window, at: corner)
    split.hover(.right, inside: true)
    precondition(split.selection == .right)
    split.release(option: trigger == .option)
    precondition(split.selection == .right && window.frame == frame)
    split.hover(.right, inside: false)
    precondition(split.selection == nil)
    split.dismiss()
    split.show(holding: trigger, localWindow: window, at: corner)
    guard let panel = NSApp.windows.first(where: { $0.title == "窗口分屏" && $0.isVisible }) else {
      fatalError("missing edge panel")
    }
    precondition(visible.contains(panel.frame) && !panel.ignoresMouseEvents)
    split.hover(.right, inside: true)
    let flags: NSEvent.ModifierFlags = trigger == .option ? .option : [.control, .option]
    for layout in [WindowLayout.right, .rightThird, .rightWide] {
      for kind in [NSEvent.EventType.keyDown, .keyUp] {
        let key = NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: flags, timestamp: 1,
          windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
          isARepeat: false, keyCode: 124)!
        precondition(split.key(key))
      }
      split.hover(.right, inside: false)
      split.hover(.left, inside: true)
      precondition(split.selection == layout && window.frame == frame)
    }
    split.release(option: trigger == .option)
    for _ in 0..<100 where window.frame == frame { try await Task.sleep(for: .milliseconds(10)) }
    let expected = WindowLayout.rightWide.frame(in: visible, current: frame, original: nil,
      gap: CGFloat(desktop.model.profile.splitGap))
    precondition(!panel.isVisible && window.frame == expected)
  }
  split.show(holding: .option, localWindow: window, at: corner)
  split.release(option: true)
  precondition(NSApp.windows.contains { $0.title == "窗口分屏" && $0.isVisible && !$0.ignoresMouseEvents })
  print("PASS · edge layout accepts held Option and shortcut cycling, release and click fallback")
}
