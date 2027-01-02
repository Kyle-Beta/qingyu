import AppKit

@main
enum ShakeTests {
  static func main() {
    let desktop = NSRect(x: -1920, y: 200, width: 1920, height: 1080)
    let center = NSPoint(x: desktop.midX, y: desktop.maxY)
    let size = PanelSize.compact.size
    precondition(DropTracking.approaching(center, in: desktop, size: size))
    precondition(DropTracking.approaching(NSPoint(x: center.x, y: center.y - 200), in: desktop, size: size))
    precondition(!DropTracking.approaching(NSPoint(x: desktop.minX, y: center.y), in: desktop, size: size))
    precondition(!DropTracking.approaching(NSPoint(x: center.x, y: center.y + 1), in: desktop, size: size))
    precondition(!DropTracking.approaching(NSPoint(x: center.x, y: desktop.midY), in: desktop, size: size))
    for down in [false, true] {
      for ready in [false, true] {
        precondition(DropTracking.permitsCopy(.copy, negotiated: ready, buttonDown: down))
        precondition(!DropTracking.permitsCopy(.move, negotiated: ready, buttonDown: down))
        precondition(DropTracking.permitsCopy([], negotiated: ready, buttonDown: down) == (ready && !down))
      }
    }
    precondition(DropTracking.waitForDrop(sinceRelease: 0.15, entered: false))
    precondition(!DropTracking.waitForDrop(sinceRelease: 0.3, entered: false))
    precondition(DropTracking.waitForDrop(sinceRelease: 0.8, entered: true))
    precondition(!DropTracking.waitForDrop(sinceRelease: 1.1, entered: true))
    print("PASS · top approach bounds, final copy negotiation and late delivery limits")
    func detect(_ xs: [CGFloat], step: Double = 0.1, ys: [CGFloat]? = nil,
                sensitivity: Int = 1, confirmedAt: Int = 0) -> Bool {
      var shake = HorizontalShake()
      for (i, x) in xs.enumerated() {
        let fired = shake.record(CGPoint(x: x, y: ys?[i] ?? 0), at: Double(i) * step,
                                 sensitivity: sensitivity, dragConfirmed: i >= confirmedAt)
        precondition(!fired || i >= confirmedAt)
        if fired { return true }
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

    // Sample two cycles at 3 Hz with the same 90 Hz cadence as Desktop.
    let tick = 1.0 / 90
    let phases = (0...60).map { CGFloat($0) * 2 * .pi / 30 }
    let arcs = phases.map { (55 * sin($0)).rounded() }
    let heights = phases.map { (20 * cos($0)).rounded() }
    precondition(detect(arcs, step: tick, ys: heights, sensitivity: 0))
    precondition(detect(arcs, step: tick, ys: heights))
    precondition(!detect(arcs, step: tick, ys: heights, sensitivity: 0, confirmedAt: arcs.count))
    let wide = phases.map { (90 * sin($0)).rounded() }
    let tilted = phases.map { (27 * sin($0)).rounded() }
    precondition(detect(wide, step: tick, ys: tilted, sensitivity: 0))
    precondition(detect(wide, step: tick, ys: tilted))
    precondition(!detect(tilted, step: tick, ys: wide, sensitivity: 0))
    let small: [CGFloat] = [0, 15, -15, 15, -15, 15]
    precondition(detect(small, sensitivity: 0))
    precondition(!detect(small))

    // The drag pasteboard changes at the first turn, 33 ms after mouse-down.
    // Discarding the leading stroke would leave only one reversal.
    let fast: [CGFloat] = [0, 16, 32, 48, 26, 4, -18, 0, 18]
    precondition(detect(fast, step: tick, confirmedAt: 3))
    precondition(!detect(Array(fast.dropFirst(3)), step: tick))

    // A late confirmation can arrive while the pointer is stationary.
    var pending = HorizontalShake()
    for (i, x) in fast.enumerated() {
      precondition(!pending.record(CGPoint(x: x, y: 0), at: Double(i) * tick, dragConfirmed: false))
    }
    var stale = pending
    let end = CGPoint(x: fast.last!, y: 0)
    let confirmation = Double(fast.count) * tick
    precondition(pending.record(end, at: confirmation, dragConfirmed: true))
    precondition(!pending.record(end, at: confirmation + tick, dragConfirmed: true))
    precondition(!stale.record(end, at: confirmation + 0.3, dragConfirmed: true))
    print("PASS · curved and tilted shakes, sensitivity and delayed drag confirmation")

    var straight = HorizontalShake()
    straight.begin(at: .zero, now: 0)
    // The event at x=30 was queued before the x=100 poll.
    for (x, time, source) in [(100, 0.020, HorizontalShake.Source.poll),
                              (30, 0.021, .event), (150, 0.030, .poll), (150, 0.031, .event)] {
      precondition(!straight.record(CGPoint(x: CGFloat(x), y: 0), at: time, source: source))
    }
    for source in [HorizontalShake.Source.event, .poll] {
      var late = HorizontalShake()
      late.begin(at: .zero, now: 0)
      for (i, x) in [64, -30, 32].enumerated() {
        precondition(!late.record(CGPoint(x: CGFloat(x), y: 0), at: Double(i + 1) * tick,
                                  dragConfirmed: false, source: source))
      }
      let recoil = CGPoint(x: 16, y: 0)
      var expired = late, far = late, otherPress = late
      precondition(late.record(recoil, at: 4 * tick, source: source == .event ? .poll : .event))
      precondition(!late.record(recoil, at: 5 * tick, source: source))
      precondition(!expired.record(recoil, at: 0.19))
      precondition(!far.record(CGPoint(x: 16, y: 100), at: 4 * tick))
      otherPress.begin(at: recoil, now: 4 * tick)
      precondition(!otherPress.record(recoil, at: 5 * tick))
    }
    precondition(detect([0, 64, -30, 32, 16], step: tick, confirmedAt: 4))
    print("PASS · delayed events, post-shake recoil, cross-source confirmation and fresh mouse press")

    let name = "项目资料"
    precondition(ShakePrompt.waiting.title == "拖到这里" && ShakePrompt.waiting.detail == nil)
    let active = ShakePrompt.targeted(group: name)
    precondition(active.title == "松手放入" && active.detail == "「项目资料」")
    let received = ShakePrompt.accepted(group: name, total: 3, duplicates: 0)
    precondition(received.title == "已放入 3 项" && received.detail == active.detail)
    let partial = ShakePrompt.accepted(group: name, total: 3, duplicates: 2)
    precondition(partial.title == "已放入 1 项" && partial.detail == "另 2 项已在组内")
    let duplicate = ShakePrompt.accepted(group: name, total: 3, duplicates: 3)
    precondition(duplicate.title == "3 项已在组内" && duplicate.detail == active.detail)
    print("PASS · shake hints, destination, accepted and duplicate counts")

    let bounds = CGRect(x: -1280, y: 0, width: 1280, height: 800)
    for point in [CGPoint(x: -1279, y: 2), CGPoint(x: -2, y: 790), CGPoint(x: -622, y: 510)] {
      let frame = ShakeTarget.frame(at: point, in: bounds)
      precondition(bounds.contains(frame) && frame.contains(point))
    }
    let upper = CGRect(x: -1280, y: bounds.maxY, width: 1280, height: 1080)
    let seam = NSPoint(x: bounds.midX, y: bounds.maxY)
    let edge = TopDropTarget.strip(in: bounds)
    let padded = TopDropTarget.windowFrame(for: edge, in: bounds, displays: [bounds])
    precondition(padded.contains(seam) && padded.maxY == bounds.maxY + 2 && padded.minY == edge.minY)
    precondition(padded.width == edge.width && padded.minX == edge.minX)
    precondition(TopDropTarget.windowFrame(for: edge, in: bounds, displays: [bounds, upper]) == edge)
    let offsetUpper = upper.offsetBy(dx: bounds.width / 2, dy: 0)
    precondition(TopDropTarget.windowFrame(for: edge, in: bounds, displays: [offsetUpper]) == edge)
    let side = bounds.offsetBy(dx: bounds.width, dy: 0)
    precondition(TopDropTarget.windowFrame(for: edge, in: bounds, displays: [bounds, side]) == padded)
    let icon = CGRect(x: bounds.maxX - 90, y: bounds.maxY - 24, width: 28, height: 24)
    precondition(TopDropTarget.windowFrame(for: icon, in: bounds, displays: [bounds]).maxY == padded.maxY)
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
        let card = TopDropTarget.panel(in: screen, visible: visible, safeTop: 38, dragging: false, size: size)
        for visibleCard in [card, drag] {
          let receiver = TopDropTarget.receiver(in: screen, size: size, card: visibleCard)
          precondition(receiver == drag && receiver.contains(visibleCard))
          for y in [receiver.minY, receiver.midY, screen.maxY] {
            precondition(TopDropTarget.contains(NSPoint(x: receiver.midX, y: y), inReceiver: receiver))
          }
          precondition(!TopDropTarget.contains(NSPoint(x: receiver.maxX, y: screen.maxY), inReceiver: receiver))
          precondition(!TopDropTarget.contains(NSPoint(x: receiver.midX, y: receiver.minY - 1), inReceiver: receiver))
        }
        let strip = TopDropTarget.strip(in: screen, size: size)
        precondition(TopDropTarget.receiver(in: screen, size: size, card: nil) == strip)
        for offset in [card.offsetBy(dx: 125, dy: 0), card.offsetBy(dx: 0, dy: screen.height)] {
          precondition(TopDropTarget.receiver(in: screen, size: size, card: offset) == strip)
        }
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
