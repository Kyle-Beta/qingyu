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

enum PanelSize: String, Codable, CaseIterable {
  case compact = "紧凑", standard = "标准", roomy = "宽松"
  var size: NSSize {
    switch self {
    case .compact: NSSize(width: 460, height: 374)
    case .standard: NSSize(width: 490, height: 398)
    case .roomy: NSSize(width: 570, height: 478)
    }
  }
}

enum TopDropTarget {
  static func popup(button: NSRect, visible: NSRect, size: NSSize) -> NSRect {
    let x = min(max(floor(button.midX - size.width / 2), visible.minX + 8),
                visible.maxX - size.width - 8)
    let top = min(button.minY, visible.maxY) - 3
    return NSRect(origin: NSPoint(x: x, y: top - size.height), size: size)
  }

  static func strip(in screen: NSRect, size: NSSize = PanelSize.standard.size) -> NSRect {
    NSRect(x: floor(screen.midX - size.width / 2), y: screen.maxY - 152, width: size.width, height: 152)
  }

  static func contains(_ point: NSPoint, in screen: NSRect, size: NSSize = PanelSize.standard.size) -> Bool {
    let target = strip(in: screen, size: size)
    // Include the exact top pixel, even when another display begins at that edge.
    return point.x >= target.minX && point.x < target.maxX
      && point.y >= target.minY && point.y <= target.maxY
  }

  static func panel(in screen: NSRect, visible: NSRect, safeTop: CGFloat, dragging: Bool, size: NSSize = PanelSize.standard.size) -> NSRect {
    let gap = max(safeTop, screen.maxY - visible.maxY) + 7
    return NSRect(
      x: strip(in: screen, size: size).minX, y: screen.maxY - gap - size.height, width: size.width,
      height: size.height + (dragging ? gap : 0))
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
