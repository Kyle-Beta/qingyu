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

  // Screenshot chrome must be opaque and rendered at the current device
  // scale. A frosted material over busy frozen pixels muddles small glyphs.
  // This path is only used by capture canvases, not the app's main surface.
  static func drawSurface(_ rect: CGRect, shadowed: Bool = false) {
    let radius: CGFloat = rect.height < 30 ? 8 : 12
    let surface = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    NSGraphicsContext.saveGraphicsState()
    if shadowed {
      let shadow = NSShadow()
      shadow.shadowBlurRadius = 8
      shadow.shadowOffset = NSSize(width: 0, height: -2)
      shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
      shadow.set()
    }
    NSColor.windowBackgroundColor.withAlphaComponent(1).setFill()
    surface.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSColor.separatorColor.setStroke()
    surface.lineWidth = 1
    surface.stroke()
  }

  // Snap glyph origins in device coordinates, including translated palettes
  // and different-scale external displays. Do not resample the screenshot.
  static func pixelAligned(_ point: CGPoint, context: CGContext? = NSGraphicsContext.current?.cgContext) -> CGPoint {
    guard let context else { return point }
    let pixel = context.convertToDeviceSpace(point)
    return context.convertToUserSpace(CGPoint(x: pixel.x.rounded(), y: pixel.y.rounded()))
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
