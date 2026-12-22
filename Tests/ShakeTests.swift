import AppKit

@main
enum ShakeTests {
  static func main() {
    func detect(_ xs: [CGFloat], step: Double = 0.1, ys: [CGFloat]? = nil) -> Bool {
      var shake = HorizontalShake()
      for (i, x) in xs.enumerated() {
        if shake.record(CGPoint(x: x, y: ys?[i] ?? 0), at: Double(i) * step) { return true }
      }
      return false
    }
    precondition(detect([0, 51, -18, 18]))
    precondition(detect([0, -38, 23, -21], ys: [2, 12, 18, 10]))
    precondition(detect([0, 300, 460, 350, 400], ys: [100, 18, 15, 10, 2]))
    precondition(detect([0, 43, 41, 5, -10, -8, 10, 27], step: 0.06))
    precondition(!detect([0, 240, 500, 840, 1150]))
    precondition(!detect([0, 65, 140, 80, 30]))
    precondition(!detect([0, 35, -45, 55], step: 0.32))
    precondition(!detect([0, 60, -40, 60], ys: [0, 50, 85, 132]))
    precondition(!detect([0, 15, -15, 14, -12, 8, -16]))
    precondition(!detect([0, 100, 85, 103, 90, 105, 90]))
    precondition(!detect([70, 104, 142, 88, 142], ys: [56, 84, 114, 114, 120]))
    precondition(detect([70, 104, 142, 88, 196, 88], ys: [56, 84, 114, 114, 120, 114]))
    let bounds = CGRect(x: -1280, y: 0, width: 1280, height: 800)
    for point in [CGPoint(x: -1279, y: 2), CGPoint(x: -2, y: 790), CGPoint(x: -622, y: 510)] {
      let frame = ShakeTarget.frame(at: point, in: bounds)
      precondition(bounds.contains(frame) && frame.contains(point))
    }
    let upper = CGRect(x: -1280, y: bounds.maxY, width: 1280, height: 1080)
    let seam = NSPoint(x: bounds.midX, y: bounds.maxY)
    let matched = [upper, bounds].first { TopDropTarget.contains(seam, in: $0) }
    precondition(matched == bounds)
    for screen in [bounds, upper, CGRect(x: 0, y: -1080, width: 1920, height: 1080)] {
      let visible = CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: screen.height - 24)
      for layout in PanelSize.allCases {
        let size = layout.size
        for x in [screen.minX + 12, screen.midX, screen.maxX - 12] {
          let button = NSRect(x: x - 12, y: visible.maxY, width: 24, height: 24)
          let popup = TopDropTarget.popup(button: button, visible: visible, size: size)
          precondition(visible.contains(popup) && popup.size == size)
          precondition(popup.maxY == visible.maxY - 3 && abs(popup.midX - x) <= size.width / 2)
        }
        let drag = TopDropTarget.panel(in: screen, visible: visible, safeTop: 38, dragging: true, size: size)
        precondition(drag.contains(TopDropTarget.strip(in: screen, size: size)))
      }
      let strip = TopDropTarget.strip(in: screen)
      for safeTop: CGFloat in [0, 38] {
        let card = TopDropTarget.panel(in: screen, visible: visible, safeTop: safeTop, dragging: false)
        let drag = TopDropTarget.panel(in: screen, visible: visible, safeTop: safeTop, dragging: true)
        precondition(visible.contains(card) && screen.contains(drag) && drag.contains(strip))
        precondition(card.minY == drag.minY && card.midX == screen.midX && drag.maxY == screen.maxY)
        precondition(card.maxY == screen.maxY - max(safeTop, 24) - 7)
        precondition(!TopDropTarget.contains(NSPoint(x: strip.maxX, y: strip.midY), in: screen))
      }
    }
    print("Shake gestures, edge hits, stacked displays and safe area geometry passed")
  }
}
