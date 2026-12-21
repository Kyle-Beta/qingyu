import AppKit

/// Inspect a rolling slice of one system drag. A single correction, a long
/// straight drag, slow wandering and vertical scrolling must not fire.
struct HorizontalShake {
  private struct Sample {
    let point: CGPoint
    let time: TimeInterval
  }
  private var samples: [Sample] = []

  mutating func record(_ point: CGPoint, at time: TimeInterval, sensitivity: Int = 1) -> Bool {
    let factor: CGFloat = sensitivity == 0 ? 0.72 : sensitivity == 2 ? 1.45 : 1
    if let last = samples.last, time - last.time > 0.22 || time < last.time {
      samples.removeAll(keepingCapacity: true)
    }
    samples.removeAll { time - $0.time > 0.72 }
    if let last = samples.last, last.point == point { return false }
    samples.append(Sample(point: point, time: time))
    guard samples.count >= 4 else { return false }

    // Walk backwards from the current position to the two latest turns.
    // Measure from extrema, so small trackpad tremors do not split a stroke.
    var peak = point.x
    var peakY = point.y
    var previousY = point.y
    var direction: CGFloat = 0
    var previous = point.x
    var turns = 0
    var low = point.y
    var high = point.y
    for sample in samples.dropLast().reversed() {
      let x = sample.point.x
      low = min(low, sample.point.y)
      high = max(high, sample.point.y)
      if high - low > 52 { return false }
      if direction == 0 {
        if abs(x - peak) < 10 * factor { continue }
        direction = x > peak ? 1 : -1
      }
      if direction * (x - peak) >= 0 {
        peak = x
        peakY = sample.point.y
      } else if abs(x - peak) >= 13 * factor {
        let width = abs(peak - previous)
        guard width >= (turns == 0 ? 20 : 42) * factor else { return false }
        guard abs(peakY - previousY) <= width * 0.46 + 2 else { return false }
        turns += 1
        direction = -direction
        previous = peak
        previousY = peakY
        peak = x
        peakY = sample.point.y
      }
      if turns == 2, abs(peak - previous) >= 30 * factor {
        // The approach into a folder can end in a small back-and-forth
        // correction. A diagonal approach is not the first shake stroke.
        return abs(peakY - previousY) <= abs(peak - previous) * 0.46 + 2
      }
    }
    return false
  }
}

enum TopDropTarget {
  static func strip(in screen: NSRect) -> NSRect {
    NSRect(x: floor(screen.midX - 245), y: screen.maxY - 152, width: 490, height: 152)
  }

  static func contains(_ point: NSPoint, in screen: NSRect) -> Bool {
    let target = strip(in: screen)
    // Include the exact top pixel, even when another display begins at that edge.
    return point.x >= target.minX && point.x < target.maxX
      && point.y >= target.minY && point.y <= target.maxY
  }

  static func panel(in screen: NSRect, visible: NSRect, safeTop: CGFloat, dragging: Bool) -> NSRect {
    let gap = max(safeTop, screen.maxY - visible.maxY) + 7
    return NSRect(
      x: strip(in: screen).minX, y: screen.maxY - gap - 398, width: 490,
      height: 398 + (dragging ? gap : 0))
  }
}

struct ShakeTarget {
  static func frame(at point: NSPoint, in bounds: NSRect) -> NSRect {
    let width = min(416, bounds.width)
    let height = min(144, bounds.height)
    let x = min(max(point.x - width / 2, bounds.minX), bounds.maxX - width)
    let y = min(max(point.y - 54, bounds.minY), bounds.maxY - height)
    return NSRect(x: floor(x), y: floor(y), width: width, height: height)
  }

}
