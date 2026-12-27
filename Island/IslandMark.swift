import AppKit

enum IslandMark {
  // Keep the landscape and sun proportional in both the menu-bar capsule
  // and the slightly taller badge used for the application icon.
  static func draw(_ c: CGContext, in rect: CGRect, color: CGColor, appIcon: Bool = false) {
    c.saveGState()
    defer { c.restoreGState() }
    c.translateBy(x: rect.minX, y: rect.minY)
    c.scaleBy(x: rect.width / 180, y: rect.height / 96)
    c.setFillColor(color)
    let background = CGRect(x: 0, y: 0, width: 180, height: 96)
      .insetBy(dx: 0, dy: appIcon ? -13 : 0)
    let radius: CGFloat = appIcon ? 31 : 48
    c.addPath(CGPath(roundedRect: background, cornerWidth: radius, cornerHeight: radius, transform: nil))
    c.fillPath()
    c.setBlendMode(.clear)
    c.fillEllipse(in: CGRect(x: 114, y: 52, width: 21, height: 21))
    c.move(to: CGPoint(x: 27, y: 30))
    c.addLine(to: CGPoint(x: 64, y: 67))
    c.addCurve(
      to: CGPoint(x: 79, y: 67), control1: CGPoint(x: 68, y: 71), control2: CGPoint(x: 75, y: 71))
    c.addLine(to: CGPoint(x: 107, y: 39))
    c.addCurve(
      to: CGPoint(x: 144, y: 26), control1: CGPoint(x: 119, y: 27), control2: CGPoint(x: 132, y: 26)
    )
    c.addLine(to: CGPoint(x: 46, y: 26))
    c.addQuadCurve(to: CGPoint(x: 27, y: 30), control: CGPoint(x: 35, y: 26))
    c.fillPath()
  }

  static let template: NSImage = {
    let image = NSImage(size: NSSize(width: 20, height: 16), flipped: false) { _ in
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      context.beginTransparencyLayer(auxiliaryInfo: nil)
      draw(
        context, in: CGRect(x: 0, y: 2.5, width: 20, height: 11), color: CGColor(gray: 0, alpha: 1))
      context.endTransparencyLayer()
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "Islet"
    return image
  }()
}
