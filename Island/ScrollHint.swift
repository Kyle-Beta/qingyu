import SwiftUI

private struct ScrollHint: ViewModifier {
  @State private var position: CGFloat = 0
  @State private var fraction: CGFloat = 1
  @State private var scrolling = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content
      .scrollIndicators(.never)
      .onScrollGeometryChange(for: CGPoint.self) { geometry in
        let height = geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom
        let visible = geometry.containerSize.height
        let travel = height - visible
        guard travel > 1, visible > 0 else { return CGPoint(x: 0, y: 1) }
        return CGPoint(x: min(1, max(0, (geometry.contentOffset.y + geometry.contentInsets.top) / travel)),
                       y: visible / height)
      } action: { _, point in
        position = point.x
        fraction = point.y
      }
      .onScrollPhaseChange { _, phase in
        scrolling = phase != .idle
      }
      .overlay(alignment: .trailing) {
        if fraction < 1 {
          GeometryReader { proxy in
            let track = max(0, proxy.size.height - 12)
            let thumb = min(track, max(22, track * fraction))
            Capsule().fill(.primary.opacity(0.32))
              .frame(width: 3, height: thumb)
              .offset(y: 6 + position * (track - thumb))
          }
          .frame(width: 3).padding(.trailing, 3)
          .opacity(scrolling ? 1 : 0)
          .animation(reduceMotion ? nil : (scrolling ? .linear(duration: 0.06) :
            .easeOut(duration: 0.18).delay(0.42)), value: scrolling)
          .allowsHitTesting(false).accessibilityHidden(true)
        }
      }
  }
}

extension View {
  func scrollHint() -> some View { modifier(ScrollHint()) }
}
