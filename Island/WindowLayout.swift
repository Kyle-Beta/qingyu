import AppKit
import ApplicationServices

/// All layout calculations use AppKit screen points (origin at the bottom left).
enum WindowLayout: String, CaseIterable {
  case left = "左半屏", right = "右半屏", top = "上半屏", bottom = "下半屏"
  case topLeft = "左上角", topRight = "右上角", bottomLeft = "左下角", bottomRight = "右下角"
  case maximize = "最大化", center = "居中", restore = "还原"
  case leftThird = "左侧三分之一", rightThird = "右侧三分之一"
  case topThird = "上方三分之一", bottomThird = "下方三分之一"
  case leftWide = "左侧三分之二", rightWide = "右侧三分之二"
  case topWide = "上方三分之二", bottomWide = "下方三分之二"

  static let ring: [Self] = [.right, .topRight, .top, .topLeft, .left, .bottomLeft, .bottom, .bottomRight]
  private static let cycles: [[Self]] = [
    [.left, .leftThird, .leftWide], [.right, .rightThird, .rightWide],
    [.top, .topThird, .topWide], [.bottom, .bottomThird, .bottomWide]
  ]

  var directionOnRing: Self {
    Self.cycles.first(where: { $0.contains(self) })?.first ?? self
  }

  // Keep angles continuous across the right-hand seam of the wheel.
  func ringAngle(near angle: Double) -> Double? {
    guard let index = Self.ring.firstIndex(of: directionOnRing) else { return nil }
    return angle + (-45 * Double(index) - angle).remainder(dividingBy: 360)
  }

  func cycling(after current: Self?, reverse: Bool) -> Self {
    guard let group = Self.cycles.first(where: { $0.contains(self) }),
          let current, let index = group.firstIndex(of: current) else { return self }
    return group[(index + (reverse ? group.count - 1 : 1)) % group.count]
  }

  static func arrow(_ code: UInt16, held: Set<UInt16>) -> Self? {
    let keys = held.union([code])
    if keys.count == 2 {
      if keys == [123, 126] { return .topLeft }
      if keys == [124, 126] { return .topRight }
      if keys == [123, 125] { return .bottomLeft }
      if keys == [124, 125] { return .bottomRight }
    }
    return [123: .left, 124: .right, 125: .bottom, 126: .top][code]
  }

  var symbol: String {
    switch self {
    case .left: "rectangle.lefthalf.filled"
    case .right: "rectangle.righthalf.filled"
    case .top: "rectangle.tophalf.filled"
    case .bottom: "rectangle.bottomhalf.filled"
    case .topLeft: "arrow.up.left"
    case .topRight: "arrow.up.right"
    case .bottomLeft: "arrow.down.left"
    case .bottomRight: "arrow.down.right"
    case .maximize: "arrow.up.left.and.arrow.down.right"
    case .center: "rectangle.center.inset.filled"
    case .restore: "arrow.uturn.backward"
    case .leftThird, .rightThird, .leftWide, .rightWide: "rectangle.split.3x1"
    case .topThird, .bottomThird, .topWide, .bottomWide: "rectangle.split.1x3"
    }
  }

  // The pointer can land exactly on maxY. At a shared edge prefer the
  // display that actually contains it before allowing a half-point tolerance.
  static func display<T>(at point: CGPoint, in screens: [T], frame: (T) -> CGRect) -> T? {
    screens.first { frame($0).contains(point) }
      // Keep the horizontal interval half open at a shared top corner.
      ?? screens.first {
        let rect = frame($0)
        return point.x >= rect.minX && point.x < rect.maxX
          && point.y >= rect.maxY && point.y <= rect.maxY + 0.5
      }
      ?? screens.first { frame($0).insetBy(dx: -0.5, dy: -0.5).contains(point) }
  }

  static func ringFits(at anchor: CGPoint, in visible: CGRect) -> Bool {
    visible.contains(CGRect(x: anchor.x - 50, y: anchor.y - 50, width: 100, height: 100))
  }

  static func buttonFrame(at anchor: CGPoint, in visible: CGRect) -> CGRect {
    let size = CGSize(width: 248, height: 294)
    let origin = CGPoint(x: min(max(anchor.x - size.width/2, visible.minX + 6), visible.maxX - size.width - 6),
                         y: min(max(anchor.y - 154, visible.minY + 6), visible.maxY - size.height - 6))
    return CGRect(origin: origin, size: size).integral
  }

  static func direction(_ delta: CGPoint) -> Self? {
    let distance = hypot(delta.x, delta.y)
    guard distance > 10 else { return nil }
    if distance <= 28 { return .maximize }
    let sector = Int((atan2(delta.y, delta.x) * 4 / .pi).rounded())
    return ring[(sector + 8) % 8]
  }

  // A key pressed at the centre has already chosen an action. Crossing the
  // inner maximize band while releasing that key must not replace it.
  static func pointerTakesOver(from keyPoint: CGPoint, at point: CGPoint, anchor: CGPoint) -> Bool {
    guard hypot(point.x - keyPoint.x, point.y - keyPoint.y) > 3 else { return false }
    let wasInside = hypot(keyPoint.x - anchor.x, keyPoint.y - anchor.y) <= 28
    return !wasInside || hypot(point.x - anchor.x, point.y - anchor.y) > 28
  }

  // A quick tap opens the clickable wheel. A completed gesture that comes
  // back to the origin, or a long hold with no direction, cancels it.
  static func isTap(elapsed: TimeInterval, moved: Bool) -> Bool {
    !moved && elapsed < 0.32
  }

  // macOS can restore a tiled window's previous size as its title bar moves.
  // A resize from the window border must never be treated as that gesture.
  static func isWindowMove(from start: CGRect, to current: CGRect,
                           grab: CGPoint, pointer: CGPoint) -> Bool {
    guard current.origin != start.origin else { return false }
    if current.size == start.size { return true }
    guard start.insetBy(dx: 6, dy: 6).contains(grab), start.maxY - grab.y <= 60,
          (current.minX...current.maxX).contains(pointer.x),
          (0...60).contains(current.maxY - pointer.y) else { return false }
    // A side or corner resize leaves at least one edge fixed on each axis.
    return (start.minX != current.minX && start.maxX != current.maxX)
      || (start.minY != current.minY && start.maxY != current.maxY)
  }

  static func edge(at point: CGPoint, in screen: CGRect, threshold: CGFloat = 2,
                   topThreshold: CGFloat = 2, previous: Self? = nil) -> Self? {
    guard screen.insetBy(dx: -1, dy: -1).contains(point) else { return nil }
    let x = min(point.x - screen.minX, screen.maxX - point.x)
    if x < threshold {
      let left = point.x < screen.midX
      if screen.maxY - point.y < screen.height / 8 { return left ? .topLeft : .topRight }
      if point.y - screen.minY < screen.height / 8 { return left ? .bottomLeft : .bottomRight }
      return left ? .left : .right
    }
    if screen.maxY - point.y < max(topThreshold, threshold) {
      return x < screen.width / 5 ? .top : .maximize
    }
    guard point.y - screen.minY < threshold else { return nil }
    if x < screen.width / 3 { return point.x < screen.midX ? .leftThird : .rightThird }
    switch previous {
    case .leftThird, .leftWide: return .leftWide
    case .rightThird, .rightWide: return .rightWide
    default: return .bottom
    }
  }

  func frame(in area: CGRect, current: CGRect, original: CGRect?, gap: CGFloat) -> CGRect? {
    if self == .restore { return original }
    if self == .center {
      let w = min(current.width, area.width), h = min(current.height, area.height)
      return CGRect(x: floor(area.midX - w/2), y: floor(area.midY - h/2), width: w, height: h)
    }
    let outer = area.insetBy(dx: gap, dy: gap)
    // Shared, integral cut positions keep opposite thirds complementary on odd-sized displays.
    func third(_ length: CGFloat, trailing: Bool, wide: Bool) -> (CGFloat, CGFloat) {
      let cut = floor((length + gap) * (trailing == wide ? 1 : 2) / 3)
      return trailing ? (cut, length - cut) : (0, cut - gap)
    }
    var rect = outer
    if [.leftThird, .rightThird, .leftWide, .rightWide].contains(self) {
      let (offset, width) = third(outer.width, trailing: self == .rightThird || self == .rightWide,
                                  wide: self == .leftWide || self == .rightWide)
      rect.origin.x += offset
      rect.size.width = width
    } else if [.topThird, .bottomThird, .topWide, .bottomWide].contains(self) {
      let (offset, height) = third(outer.height, trailing: self == .topThird || self == .topWide,
                                   wide: self == .topWide || self == .bottomWide)
      rect.origin.y += offset
      rect.size.height = height
    } else if [.left, .topLeft, .bottomLeft].contains(self) {
      rect.size.width = floor((outer.width - gap) / 2)
    } else if [.right, .topRight, .bottomRight].contains(self) {
      rect.origin.x += floor((outer.width - gap) / 2) + gap
      rect.size.width = outer.maxX - rect.minX
    }
    if [.bottom, .bottomLeft, .bottomRight].contains(self) {
      rect.size.height = floor((outer.height - gap) / 2)
    } else if [.top, .topLeft, .topRight].contains(self) {
      rect.origin.y += floor((outer.height - gap) / 2) + gap
      rect.size.height = outer.maxY - rect.minY
    }
    return rect
  }

  // AX uses the top of the primary screen, including for displays placed above it.
  static func flip(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
    CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
  }
}

@MainActor
enum LayoutTarget {
  case local(NSWindow)
  case external(AXUIElement, NSRunningApplication)

  nonisolated private static func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
  }

  static func focused(_ app: NSRunningApplication) -> Self? {
    guard app != .current, !app.isTerminated, !app.isHidden,
          let element = focusedWindow(app.processIdentifier) else { return nil }
    return .external(element, app)
  }

  nonisolated private static func focusedWindow(_ pid: pid_t) -> AXUIElement? {
    guard AXIsProcessTrusted() else { return nil }
    let root = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(root, 0.18)
    guard let value = read(root, kAXFocusedWindowAttribute) ?? read(root, kAXMainWindowAttribute),
          CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    let element = value as! AXUIElement
    AXUIElementSetMessagingTimeout(element, 0.18)
    guard read(element, kAXRoleAttribute) as? String == kAXWindowRole,
          read(element, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole else { return nil }
    return element
  }

  func matches(_ other: Self) -> Bool {
    switch (self, other) {
    case let (.local(a), .local(b)): a === b
    case let (.external(a, x), .external(b, y)): x == y && CFEqual(a, b)
    default: false
    }
  }

  var appName: String {
    switch self {
    case .local: "轻屿"
    case .external(_, let app): app.localizedName ?? "当前窗口"
    }
  }

  var frame: CGRect? {
    switch self {
    case .local(let w):
      guard w.isVisible, !w.isMiniaturized, !w.styleMask.contains(.fullScreen) else { return nil }
      return w.frame
    case let .external(window, app):
      guard !app.isTerminated, !app.isHidden, let primary = NSScreen.screens.first else { return nil }
      return Self.windowFrame(window, primaryHeight: primary.frame.maxY)
    }
  }

  nonisolated private static func windowFrame(_ window: AXUIElement, primaryHeight: CGFloat) -> CGRect? {
    var p = CGPoint.zero, s = CGSize.zero
    guard read(window, kAXMinimizedAttribute) as? Bool != true,
      read(window, "AXFullScreen") as? Bool != true,
      let pos = read(window, kAXPositionAttribute), CFGetTypeID(pos) == AXValueGetTypeID(),
      let size = read(window, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID(),
      AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s),
      s.width > 0, s.height > 0 else { return nil }
    return WindowLayout.flip(CGRect(origin: p, size: s), primaryHeight: primaryHeight)
  }

  var resizable: Bool {
    switch self {
    case .local(let w): return w.styleMask.contains(.resizable)
    case .external(let window, _): return Self.canResize(window)
    }
  }

  nonisolated private static func canResize(_ window: AXUIElement) -> Bool {
    var flag = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &flag) == .success
      && flag.boolValue
  }

  // A window-server snapshot costs no synchronous round trips to the owner.
  nonisolated static func bounds(of id: CGWindowID, pid: pid_t, primaryHeight: CGFloat) -> CGRect? {
    guard let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
          let window = list.first, window[kCGWindowOwnerPID as String] as? pid_t == pid,
          window[kCGWindowLayer as String] as? Int == 0,
          let bounds = window[kCGWindowBounds as String] as? [String: Any],
          let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
    return WindowLayout.flip(frame, primaryHeight: primaryHeight)
  }

  // An edge gesture can outlive a focus change within the same application.
  // Match the focused AX window to the original window number before acting.
  nonisolated static func dragWindow(_ id: CGWindowID, pid: pid_t, primaryHeight: CGFloat) async
    -> (AXUIElement, CGRect)? {
    guard !Task.isCancelled, let window = focusedWindow(pid), !Task.isCancelled, canResize(window),
          let frame = windowFrame(window, primaryHeight: primaryHeight), !Task.isCancelled,
          frame == bounds(of: id, pid: pid, primaryHeight: primaryHeight) else { return nil }
    return (window, frame)
  }

  func apply(_ rect: CGRect, from old: CGRect) async -> CGRect? {
    switch self {
    case .local(let w):
      w.setFrame(rect, display: true)
      return w.frame
    case let .external(window, app):
      guard let primary = NSScreen.screens.first else { return nil }
      var movable = DarwinBoolean(false)
      guard AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &movable) == .success,
            movable.boolValue else { return nil }
      func flip(_ rect: CGRect) -> CGRect {
        WindowLayout.flip(rect, primaryHeight: primary.frame.maxY)
      }
      // AppKit can report the requested AX frame while the window server is
      // still animating the previous frame. Do not start the second write yet.
      func visible(_ ax: CGRect) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                 kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { item in
          guard item[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier,
                item[kCGWindowLayer as String] as? Int == 0,
                let bounds = item[kCGWindowBounds as String] as? [String: Any],
                let shown = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
          return shown == ax
        }
      }
      func write(_ key: String, _ goal: CGRect) async -> CGRect? {
        var goal = goal
        let move = key == kAXPositionAttribute
        let value = move ? AXValueCreate(.cgPoint, &goal.origin) : AXValueCreate(.cgSize, &goal.size)
        guard let value, AXUIElementSetAttributeValue(window, key as CFString, value) == .success
        else { return nil }
        // Give the compositor a frame to start the transition.
        try? await Task.sleep(for: .milliseconds(42))
        for _ in 0..<10 {
          guard !Task.isCancelled, let actual = frame else { return nil }
          let now = flip(actual)
          let reached = move ? now.origin == goal.origin : now.size == goal.size
          if reached && visible(now) { return now }
          try? await Task.sleep(for: .milliseconds(36))
        }
        return frame.map(flip)
      }
      let goal = flip(rect)
      var now = flip(old)
      if !app.isActive { app.activate(options: []) }
      // Make room before moving down or to the right. Grow only after moving,
      // otherwise the old position can cause macOS to clip the requested size.
      if now.width > goal.width || now.height > goal.height {
        let smaller = CGRect(origin: now.origin, size: CGSize(width: min(now.width, goal.width),
                                                             height: min(now.height, goal.height)))
        guard let resized = await write(kAXSizeAttribute, smaller) else { return nil }
        now = resized
      }
      if now.origin != goal.origin {
        guard let moved = await write(kAXPositionAttribute, goal) else { return frame }
        now = moved
      }
      if now.size != goal.size {
        guard let resized = await write(kAXSizeAttribute, goal) else { return frame }
        now = resized
      }
      if now.origin != goal.origin, let moved = await write(kAXPositionAttribute, goal) {
        now = moved
      }
      if now.size != goal.size, now.origin == goal.origin,
         let resized = await write(kAXSizeAttribute, goal) {
        now = resized
      }
      return flip(now)
    }
  }
}
