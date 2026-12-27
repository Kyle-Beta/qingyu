import SwiftUI

/// Keep the backdrop below the actual controls. Drag targets, text editors
/// and non-activating toolbars retain their original responder hierarchy.
@MainActor
final class IslandGlass: NSView {
  private let frost = NSVisualEffectView()
  private let radius: CGFloat
  private var glass: NSView?

  init(frame: NSRect, radius: CGFloat, behindWindow: Bool = true) {
    self.radius = radius
    super.init(frame: frame)
    autoresizingMask = [.width, .height]
    setAccessibilityElement(false)
    wantsLayer = true
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true

    // A borderless window has no underlying material. Provide a neutral
    // backing so labels stay legible over both light and dark desktops.
    frost.frame = bounds
    frost.blendingMode = behindWindow ? .behindWindow : .withinWindow
    frost.material = .sidebar
    frost.state = .active
    frost.autoresizingMask = [.width, .height]
    addSubview(frost)
    if #available(macOS 26.0, *) {
      let effect = NSGlassEffectView(frame: bounds)
      effect.style = .regular
      effect.autoresizingMask = [.width, .height]
      addSubview(effect)
      glass = effect
    }
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(updateContrast),
      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    updateContrast()
  }

  required init?(coder: NSCoder) { fatalError() }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    let corner = min(radius, bounds.height / 2)
    layer?.cornerRadius = corner
    if #available(macOS 26.0, *) { (glass as? NSGlassEffectView)?.cornerRadius = corner }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    updateContrast()
  }

  @objc private func updateContrast() {
    let workspace = NSWorkspace.shared
    let solid = workspace.accessibilityDisplayShouldReduceTransparency
      || workspace.accessibilityDisplayShouldIncreaseContrast
    glass?.isHidden = solid
    let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    frost.alphaValue = solid || glass == nil ? 1 : (dark ? 0.70 : 0.58)
    if #available(macOS 26.0, *) {
      // Keep secondary labels readable when dark glass sits over a white page.
      (glass as? NSGlassEffectView)?.tintColor = dark ? NSColor.black.withAlphaComponent(0.26) : nil
    }
  }

  // Canvas labels are painted in the captured coordinate system. They
  // must never sample the live desktop or become part of the exported image.
  static func drawSurface(_ rect: CGRect, shadowed: Bool = false) {
    let radius: CGFloat = rect.height < 30 ? 8 : 12
    let surface = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    let solid = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
      || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    NSGraphicsContext.saveGraphicsState()
    if shadowed {
      let shadow = NSShadow()
      shadow.shadowBlurRadius = 8
      shadow.shadowOffset = NSSize(width: 0, height: -2)
      shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
      shadow.set()
    }
    NSColor.windowBackgroundColor.withAlphaComponent(solid ? 1 : 0.84).setFill()
    surface.fill()
    NSGraphicsContext.restoreGraphicsState()
    if !solid {
      let rim = NSGradient(starting: .white.withAlphaComponent(0.55), ending: .white.withAlphaComponent(0.06))
      NSGraphicsContext.saveGraphicsState()
      let inner = NSBezierPath(roundedRect: rect.insetBy(dx: 0.8, dy: 0.8),
                               xRadius: radius - 0.8, yRadius: radius - 0.8)
      inner.append(surface)
      inner.windingRule = .evenOdd
      inner.addClip()
      rim?.draw(in: rect, angle: -90)
      NSGraphicsContext.restoreGraphicsState()
    }
    NSColor.separatorColor.setStroke()
    surface.lineWidth = 0.6
    surface.stroke()
  }
}

extension NSView {
  func addGlass(radius: CGFloat, behindWindow: Bool = true) {
    addSubview(IslandGlass(frame: bounds, radius: radius, behindWindow: behindWindow),
               positioned: .below, relativeTo: nil)
  }
}

struct GlassBackdrop: NSViewRepresentable {
  var radius: CGFloat
  func makeNSView(context: Context) -> IslandGlass { IslandGlass(frame: .zero, radius: radius) }
  func updateNSView(_ view: IslandGlass, context: Context) {}
}
