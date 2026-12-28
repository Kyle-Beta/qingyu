import SwiftUI

private struct SplitBackdrop: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.material = .hudWindow
    view.blendingMode = .behindWindow
    view.state = .active
    return view
  }

  func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Display only. The actual window always uses the computed layout, even if
/// the mouse is released while the preview is still between two frames.
final class SplitPreview: NSPanel {
  private(set) var destination: CGRect?

  init(in screen: CGRect) {
    let seed = CGRect(origin: CGPoint(x: screen.midX, y: screen.midY), size: .zero)
    super.init(contentRect: seed, styleMask: [.borderless, .nonactivatingPanel],
               backing: .buffered, defer: false)
    isOpaque = false
    animationBehavior = .none
    backgroundColor = .clear
    ignoresMouseEvents = true
    hasShadow = false
    hidesOnDeactivate = false
    level = .floating
    collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
    let tint = ButtonTheme.current.color
    let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
    let host = NSHostingView(rootView: SplitBackdrop()
      .overlay(tint.opacity(0.10)).clipShape(shape)
      .overlay(shape.stroke(tint, lineWidth: 4)).padding(12))
    host.sizingOptions = []
    contentView = host
    alphaValue = 0
  }

  func show(_ rect: CGRect, animated: Bool) {
    destination = rect
    if !isVisible { orderFrontRegardless() }
    transition(to: rect, opacity: 1, duration: animated ? 0.25 : 0)
  }

  // Returning to the centre is reversible. Keep this panel until key-up so
  // a new direction can interrupt the fade and continue from the live frame.
  func retract(animated: Bool) {
    guard destination != nil else { return }
    destination = nil
    let current = frame
    let smaller = current.insetBy(dx: current.width * 0.1, dy: current.height * 0.1)
    transition(to: smaller, opacity: 0, duration: animated ? 0.25 : 0)
  }

  func hide(animated: Bool) {
    guard animated, alphaValue > 0 else { orderOut(nil); return }
    transition(to: nil, opacity: 0, duration: 0.5) { self.orderOut(nil) }
  }

  private func transition(to rect: CGRect?, opacity: CGFloat, duration: TimeInterval,
                          completion: (@MainActor @Sendable () -> Void)? = nil) {
    guard duration > 0 else {
      if let rect { setFrame(rect, display: true) }
      alphaValue = opacity
      completion?()
      return
    }
    NSAnimationContext.runAnimationGroup { context in
      context.duration = duration
      context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.47, 1)
      if let rect { animator().setFrame(rect, display: true) }
      animator().alphaValue = opacity
    } completionHandler: {
      if let completion { Task { @MainActor in completion() } }
    }
  }
}
