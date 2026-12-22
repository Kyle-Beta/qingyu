import AppKit

/// Draw into the status item's original template bounds so macOS keeps applying
/// the correct foreground color, including when the menu bar changes screens.
@MainActor
final class MenuIconTransition: NSObject {
  private weak var button: NSStatusBarButton?
  private var link: CADisplayLink?
  private var started: CFTimeInterval = 0
  private var duration: CFTimeInterval = 0
  private var from: CGFloat = 0
  private var target: CGFloat = 0
  private var progress: CGFloat = 0

  func update(_ button: NSStatusBarButton, expanded: Bool, motion: Bool, speed: Double) {
    let next: CGFloat = expanded ? 1 : 0
    button.highlight(expanded)
    let animated = motion && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    if self.button === button && next == target && animated { return }
    self.button = button
    target = next
    from = progress
    stop()
    guard animated, from != next else { draw(next); return }
    started = CACurrentMediaTime()
    duration = (expanded ? 0.32 : 0.22) * sqrt(abs(next - from)) / speed
    let display = button.displayLink(target: self, selector: #selector(step(_:)))
    link = display
    display.add(to: .main, forMode: .common)
  }

  func stop() {
    link?.invalidate()
    link = nil
  }

  @objc private func step(_ sender: CADisplayLink) {
    guard sender === link, button != nil else { sender.invalidate(); return }
    let t = min(1, max(0, (sender.targetTimestamp - started) / duration))
    if t >= 1 {
      draw(target)
      stop()
      return
    }
    let eased = t * t * (3 - 2 * t)
    draw(from + (target - from) * eased)
  }

  private func draw(_ value: CGFloat) {
    progress = value
    guard let button else { return }
    if value == 0 {
      button.image = IslandMark.template
      return
    }
    let icon = NSImage(size: IslandMark.template.size, flipped: false) { bounds in
      guard let c = NSGraphicsContext.current?.cgContext else { return false }
      let ink = CGColor(gray: 0, alpha: 1)
      let center = CGPoint(x: bounds.midX, y: bounds.midY)
      // The mark dips toward the opening card as the chevron rises into place.
      let outgoing = min(1, value / 0.72)
      if outgoing < 1 {
        let scale = 1 - 0.46 * outgoing
        c.saveGState()
        c.setAlpha(1 - outgoing)
        c.beginTransparencyLayer(auxiliaryInfo: nil)
        IslandMark.draw(c, in: CGRect(x: center.x - 10 * scale,
          y: center.y - 5.5 * scale - 6 * outgoing, width: 20 * scale, height: 11 * scale), color: ink)
        c.endTransparencyLayer()
        c.restoreGState()
      }
      let incoming = max(0, (value - 0.22) / 0.78)
      if incoming > 0 {
        let width = 3 + 2.2 * incoming
        let y = center.y - 4 * (1 - incoming)
        c.setAlpha(incoming)
        c.setStrokeColor(ink)
        c.setLineWidth(1.7)
        c.setLineCap(.round)
        c.setLineJoin(.round)
        c.move(to: CGPoint(x: center.x - width, y: y - 2 * incoming))
        c.addLine(to: CGPoint(x: center.x, y: y + 2.5 * incoming))
        c.addLine(to: CGPoint(x: center.x + width, y: y - 2 * incoming))
        c.strokePath()
      }
      return true
    }
    icon.isTemplate = true
    icon.accessibilityDescription = target == 1 ? "收起 Islet" : "Islet"
    button.image = icon
  }
}
