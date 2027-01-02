import AppKit

/// Inspect a rolling slice of one mouse press. A single correction, a long
/// straight drag, slow wandering and vertical scrolling must not fire.
struct HorizontalShake {
  enum Source { case event, poll }

  // An older mouse event may arrive after a live pointer poll. Combining
  // those coordinates can turn a straight drag into two apparent reversals.
  private var events = ShakePath()
  private var polls = ShakePath()
  private var pending: ShakeSample?

  mutating func begin(at point: CGPoint, now: TimeInterval) {
    self = Self()
    let start = ShakeSample(point: point, time: now)
    events.samples.append(start)
    polls.samples.append(start)
  }

  mutating func record(
    _ point: CGPoint, at time: TimeInterval, sensitivity: Int = 1, dragConfirmed: Bool = true,
    source: Source = .poll
  ) -> Bool {
    let detected: Bool
    switch source {
    case .event: detected = events.record(point, at: time, sensitivity: sensitivity)
    case .poll: detected = polls.record(point, at: time, sensitivity: sensitivity)
    }
    // Finder can publish the drag a few frames after the last turn.
    // Allow slight recoil, but never carry the gesture to another location.
    if detected {
      pending = ShakeSample(point: point, time: time)
    }
    guard let match = pending else { return false }
    guard (0...0.14).contains(time - match.time), abs(point.x - match.point.x) <= 32,
      abs(point.y - match.point.y) <= 24
    else {
      pending = nil
      return false
    }
    guard dragConfirmed else { return false }
    self = Self()
    return true
  }
}

private struct ShakeSample {
  let point: CGPoint
  let time: TimeInterval
}

private struct ShakePath {
  var samples: [ShakeSample] = []

  mutating func record(_ point: CGPoint, at time: TimeInterval, sensitivity: Int) -> Bool {
    let factor: CGFloat = sensitivity == 0 ? 0.7 : sensitivity == 2 ? 1.45 : 1
    if let last = samples.last, time - last.time > 0.22 || time < last.time {
      samples.removeAll(keepingCapacity: true)
    }
    samples.removeAll { time - $0.time > 0.72 }
    guard samples.last?.point != point else { return false }
    samples.append(ShakeSample(point: point, time: time))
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
    var verticalLimit: CGFloat = 52
    for sample in samples.dropLast().reversed() {
      let x = sample.point.x
      low = min(low, sample.point.y)
      high = max(high, sample.point.y)
      if direction == 0 {
        if abs(x - peak) < 10 * factor { continue }
        direction = x > peak ? 1 : -1
      }
      if direction * (x - peak) >= 0 {
        peak = x
        peakY = sample.point.y
      } else if abs(x - peak) >= 13 * factor {
        guard turns < 2 else { return false }
        let width = abs(peak - previous)
        guard width >= (turns == 0 ? 20 : 42) * factor else { return false }
        guard abs(peakY - previousY) <= width * 0.46 + 2 else { return false }
        // A wide, slightly tilted shake can span more than 52 vertical points.
        if turns == 1 { verticalLimit = max(verticalLimit, width * 0.46 + 2) }
        turns += 1
        direction = -direction
        previous = peak
        previousY = peakY
        peak = x
        peakY = sample.point.y
      }
      if turns == 2, abs(peak - previous) >= 30 * factor {
        guard high - low <= verticalLimit else { return false }
        // A curved turnaround can be steep near its tip. Look back along
        // this same stroke before ruling out a horizontal approach.
        if abs(peakY - previousY) <= abs(peak - previous) * 0.46 + 2 { return true }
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

// A motion near the strip can precede AppKit publishing its drag pasteboard.
// Preflight is invisible. Only a verified drag may open the shelf.
enum DropTracking {
  static func approaching(_ point: NSPoint, in screen: NSRect, size: NSSize) -> Bool {
    let strip = TopDropTarget.strip(in: screen, size: size)
    return TopDropTarget.contains(point, inReceiver: strip.insetBy(dx: -96, dy: -110))
      && TopDropTarget.contains(point, inReceiver: screen)
  }

  static func permitsCopy(_ mask: NSDragOperation, negotiated: Bool, buttonDown: Bool) -> Bool {
    mask.contains(.copy) || (mask.isEmpty && negotiated && !buttonDown)
  }

  static func waitForDrop(sinceRelease: TimeInterval, entered: Bool) -> Bool {
    sinceRelease < (entered ? 1 : 0.18)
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

  static func receiver(in screen: NSRect, size: NSSize, card: NSRect?) -> NSRect {
    let strip = strip(in: screen, size: size)
    // A pinned shelf starts below the menu bar. Never bridge the distance
    // to a menu popover or to a card on a different display.
    guard let card, card.minX == strip.minX, card.width == strip.width,
      card.intersects(strip) else { return strip }
    return strip.union(card)
  }

  // WindowServer can pass the outermost point of a transparent window
  // through to the window beneath it. Put the display edge inside the
  // receiver, without covering even one pixel on a display stacked above.
  static func windowFrame(for target: NSRect, in screen: NSRect, displays: [NSRect]) -> NSRect {
    guard target.maxY == screen.maxY else { return target }
    let extensionArea = NSRect(x: target.minX, y: target.maxY, width: target.width, height: 2)
    guard !displays.contains(where: { !$0.intersection(extensionArea).isEmpty }) else { return target }
    return target.union(extensionArea)
  }

  static func contains(_ point: NSPoint, in screen: NSRect, size: NSSize = PanelSize.standard.size) -> Bool {
    contains(point, inReceiver: strip(in: screen, size: size))
  }

  static func contains(_ point: NSPoint, inReceiver target: NSRect) -> Bool {
    // Opening and releasing must both include the exact top pixel, even
    // when another display begins at that edge.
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

enum ShakePrompt: Equatable {
  case waiting
  case targeted(group: String)
  case accepted(group: String, total: Int, duplicates: Int)

  var title: String {
    switch self {
    case .waiting: return "拖到这里"
    case .targeted: return "松手放入"
    case let .accepted(_, total, duplicates):
      return total == duplicates ? "\(total) 项已在组内" : "已放入 \(total - duplicates) 项"
    }
  }

  var detail: String? {
    switch self {
    case .waiting: return nil
    case .targeted(let group): return "「\(group)」"
    case let .accepted(group, total, duplicates):
      if duplicates > 0 && duplicates < total { return "另 \(duplicates) 项已在组内" }
      return "「\(group)」"
    }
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
