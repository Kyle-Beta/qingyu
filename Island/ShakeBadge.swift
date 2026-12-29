import SwiftUI

@MainActor @Observable
final class ShakeAnimation {
  let duration: Double
  private let speed: Double
  let enabled: Bool
  private(set) var targeted = false
  private(set) var acceptedAt: TimeInterval?
  private var origin = ProcessInfo.processInfo.systemUptime
  private var offset = 0.0

  init(enabled: Bool, speed: Double = 1) {
    self.enabled = enabled
    self.speed = speed
    duration = 0.26 / speed
  }

  func phase(at time: TimeInterval) -> Double {
    enabled ? offset + (time - origin) * speed * (targeted ? 3.8 : 1.45) : 0
  }

  func target(_ active: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    guard active != targeted, acceptedAt == nil else { return }
    // Preserve the position of each orbit as its angular speed changes.
    offset = phase(at: now)
    origin = now
    targeted = active
  }

  func accept(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    if enabled { acceptedAt = now }
  }

  func collapse(at time: TimeInterval) -> Double {
    guard let acceptedAt else { return 0 }
    return min(1, max(0, (time - acceptedAt) / duration))
  }
}

struct ShakeBadge: View {
  let animation: ShakeAnimation

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animation.enabled)) { _ in
      let now = ProcessInfo.processInfo.systemUptime
      ShakeBadgeFrame(phase: animation.phase(at: now), collapse: animation.collapse(at: now))
    }
    .allowsHitTesting(false)
  }
}

struct ShakeBadgeFrame: View {
  let phase: Double
  let collapse: Double

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 30, style: .continuous)
    GeometryReader { geo in
      let center = CGPoint(x: geo.size.width * 0.27, y: geo.size.height / 2)
      ZStack {
        Canvas { context, size in
          context.fill(Path(CGRect(origin: .zero, size: size)), with: .radialGradient(
            Gradient(colors: [Color(red: 0.24, green: 0.16, blue: 0.40),
                              Color(red: 0.09, green: 0.08, blue: 0.19),
                              Color(red: 0.035, green: 0.04, blue: 0.09)]),
            center: center, startRadius: 0, endRadius: size.width * 0.49))
          // Stable stars, so only the disk moves during a drag.
          for i in 1...92 {
            let x = (Double(i) * 0.618034).truncatingRemainder(dividingBy: 1)
            let y = (Double(i * i) * 0.414214).truncatingRemainder(dividingBy: 1)
            let d = 0.55 + Double(i % 6) * 0.22
            let rect = CGRect(x: x * size.width, y: y * size.height, width: d, height: d)
            context.fill(Path(ellipseIn: rect), with: .color(.white.opacity(x < 0.52 ? 0.5 : 0.22)))
          }
        }
        ZStack {
          BlackHole()
          Canvas { context, _ in BlackHole.dust(in: &context, phase: phase + collapse * collapse * 2) }
        }
        .frame(width: 220, height: 144)
        .rotationEffect(.radians(-0.19))
        .scaleEffect(1 - collapse * collapse)
        .position(center)
        Text("松手放入轻屿")
          .font(.system(size: 19, weight: .semibold))
          .foregroundStyle(.white)
          .position(x: geo.size.width * 0.705, y: geo.size.height * 0.45)
          .opacity(1 - min(1, collapse * 2))
      }
    }
    .clipShape(shape)
    .overlay(shape.strokeBorder(.white.opacity(0.23), lineWidth: 1))
    .opacity(1 - pow(collapse, 3))
  }
}

private struct BlackHole: View {
  // Keep the glow and the lensed disk independent of the animation clock.
  var body: some View {
    Canvas { context, _ in Self.draw(in: &context) }
  }

  static let warm = Color(red: 1, green: 0.54, blue: 0.24)
  static let violet = Color(red: 0.48, green: 0.36, blue: 1)

  // Light from the far side bends over the shadow. The near side runs across it.
  static func point(_ r: Double, at angle: Double) -> CGPoint {
    let x = r * cos(angle)
    let bend = sin(angle) < 0 ? 25 * exp(-pow(x / (r * 0.41 + 14), 2)) : 4
    return CGPoint(x: x, y: sin(angle) * (r * 0.15 + bend))
  }

  static func orbit(_ r: Double, from start: Double, length: Double, steps: Int) -> Path {
    var path = Path()
    for i in 0...steps {
      let a = start + length * Double(i) / Double(steps)
      let p = point(r, at: a)
      if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
    }
    return path
  }

  static func draw(in context: inout GraphicsContext) {
    context.translateBy(x: 110, y: 72)
    let halo = CGRect(x: -70, y: -70, width: 140, height: 140)
    context.fill(Path(ellipseIn: halo), with: .radialGradient(
      Gradient(colors: [warm, warm.opacity(0.42), violet.opacity(0.22), .clear]),
      center: .zero, startRadius: 22, endRadius: 70))
    let shadow = Path(ellipseIn: CGRect(x: -26, y: -26, width: 52, height: 52))
    context.fill(shadow, with: .color(Color.black))
    context.stroke(shadow, with: .color(.white.opacity(0.88)), lineWidth: 1.2)
    context.blendMode = .plusLighter
    for i in 0..<34 {
      let f = Double(i) / 33
      let path = orbit(32 + f * 64, from: 0, length: 2 * .pi, steps: 128)
      let tint = f < 0.47 ? warm : violet
      context.stroke(path, with: .color(tint.opacity(0.046 * (1 - f))), lineWidth: 9)
      let intensity = (1 - f * 0.77) * (i.isMultiple(of: 4) ? 0.84 : 0.36)
      context.stroke(path, with: .color(tint.opacity(intensity)), lineWidth: 0.85)
    }
  }

  static func dust(in context: inout GraphicsContext, phase: Double) {
    context.translateBy(x: 110, y: 72)
    for i in 0..<32 {
      let f = Double((i * 13) % 32) / 32
      let angle = Double(i) * 2.4 - phase * (1.55 - f)
      let r = 35 + f * 61
      let trail = orbit(r, from: angle, length: 0.09 + f * 0.32, steps: 10)
      let tint = f < 0.45 ? warm : violet
      if i.isMultiple(of: 6) {
        let head = point(r, at: angle)
        let glow = CGRect(x: head.x - 10, y: head.y - 10, width: 20, height: 20)
        context.fill(Path(ellipseIn: glow), with: .radialGradient(
          Gradient(stops: [.init(color: .white, location: 0.05),
                           .init(color: tint.opacity(0.65), location: 0.3),
                           .init(color: .clear, location: 1)]),
          center: head, startRadius: 0, endRadius: 10))
      }
      context.stroke(trail, with: .color(tint.opacity(0.36)), lineWidth: 3)
      context.stroke(trail, with: .color(.white.opacity(0.9 - f * 0.4)), lineWidth: 1)
    }
  }
}
