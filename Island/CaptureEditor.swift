import AppKit
import Combine
import CoreImage
import ScreenCaptureKit
import Synchronization

// AX ancestors arrive from the hit outwards. Prefer the outermost enabled
// scroller; a hit on a nested grid must not turn into a grid-only capture.
struct ScrollHit: Sendable {
  let frame: CGRect
  var nested: [CGRect] = []
  var verifiedPoint: CGPoint? = nil

  // Try exposed portions of the outer pane, never arbitrary points in the
  // nested child. If it completely covers the outer viewport, manual scroll
  // is safer than posting a wheel event into the child.
  func candidates(in rect: CGRect, preferred: CGPoint) -> [CGPoint] {
    guard rect.width >= 12, rect.height >= 12 else { return [] }
    let safe = rect.insetBy(dx: 6, dy: 6)
    let xs = [safe.minX, safe.midX, safe.maxX]
    let ys = [safe.minY, safe.midY, safe.maxY]
    let points = [ScrollSession.targetPoint(preferred, in: rect)] + xs.flatMap { x in
      ys.map { y in CGPoint(x: x, y: y) }
    }
    return points.filter { p in rect.contains(p) && !nested.contains { $0.insetBy(dx: -3, dy: -3).contains(p) } }
      .sorted { hypot($0.x - preferred.x, $0.y - preferred.y) < hypot($1.x - preferred.x, $1.y - preferred.y) }
  }
  func target(in rect: CGRect, preferred: CGPoint) -> CGPoint? {
    if nested.isEmpty { return ScrollSession.targetPoint(preferred, in: rect) }
    guard let verifiedPoint, rect.contains(verifiedPoint),
          !nested.contains(where: { $0.insetBy(dx: -3, dy: -3).contains(verifiedPoint) }) else { return nil }
    return verifiedPoint
  }
}


struct ScrollViewport {
  let point: CGPoint
  private var area: CGRect?
  private var confirmed = false
  private(set) var nested: [CGRect] = []
  var scrollArea: CGRect? { confirmed ? area : nil }
  var web: CGRect?
  var pane: CGRect?
  var header: CGRect?
  var footer: CGRect?
  var sidebars: [CGRect] = []

  init(at point: CGPoint) { self.point = point }

  func usable(_ rect: CGRect) -> Bool {
    rect.contains(point) && rect.width >= 48 && rect.height >= 80
  }

  mutating func include(_ frame: CGRect, scrollable: Bool) {
    guard usable(frame) else { return }
    if scrollable {
      if let previous = area, confirmed {
        // AX web nodes may expose full content bounds far beyond the viewport.
        // Compare the visible intersection, not the unbounded content area.
        let visibleChild = previous.intersection(frame)
        if usable(visibleChild), visibleChild != frame { nested.append(visibleChild) }
      }
      // A non-scrollable outer view can clip the detected pane; another
      // enabled outer scroll view takes precedence instead.
      area = frame
      confirmed = true
    } else if let area {
      let clipped = area.intersection(frame)
      if usable(clipped) { self.area = clipped }
    } else { area = frame }
  }

  var frame: CGRect? {
    guard let web else { return area }
    var visible = area?.intersection(web) ?? web
    guard usable(visible) else { return area }
    // A nested HTML scroller may expose only a landmark and no AXScrollArea.
    // Ignore short in-flow navigation groups and never jump to a sibling pane.
    if nested.isEmpty, let pane {
      let part = visible.intersection(pane)
      if usable(part), part.height >= visible.height / 2 { visible = part }
    }
    // The document origin moves with the page. Fixed bars stay at the edges
    // of the outer viewport even when their background matches the document.
    if let header, abs(header.maxY - visible.maxY) <= 2, header.minY > point.y,
      header.height <= visible.height / 3, header.intersection(visible).width >= visible.width * 0.8
    {
      visible.size.height = header.minY - visible.minY
    }
    if let footer, abs(footer.minY - visible.minY) <= 2, footer.maxY <= point.y,
      footer.height <= visible.height / 3, footer.intersection(visible).width >= visible.width * 0.8
    {
      visible.size.height = visible.maxY - footer.maxY
      visible.origin.y = footer.maxY
    }
    // WebKit may flatten a generic scrolling div. Its full-height neighbours
    // still bound the pane, including when no divider is painted.
    for sidebar in sidebars {
      let side = visible.intersection(sidebar)
      guard side.height >= visible.height * 0.8, side.width >= 24 else { continue }
      if side.minX == visible.minX, side.maxX <= point.x {
        visible.size.width = visible.maxX - side.maxX
        visible.origin.x = side.maxX
      } else if side.maxX == visible.maxX, side.minX > point.x {
        visible.size.width = side.minX - visible.minX
      }
    }
    return usable(visible) ? visible : area
  }
}

@MainActor
final class CaptureEditor: NSObject {
  enum Result {
    case cancel
    case finish(NSImage, Destination)
  }
  enum Destination { case copy, save, quickSave, pin, shelf }
  enum Action: Int, CaseIterable {
    case shape, arrow, pen, marker, mosaic, text, eraser, undo, redo, cancel, pin, save, copy,
      tools, ocr, translate, scroll, shelf
    var title: String {
      [
        "形状（矩形 / 椭圆）", "箭头 / 直线 (Tab) · 单击绘制折线", "画笔", "荧光笔", "马赛克", "文字", "橡皮擦",
        "撤销", "重做", "取消 (Esc)", "置顶贴图 (⌘T)", "另存为 (⌘S) · 快速保存 (⇧⌘S)", "复制 (⌘C)",
        "更多截图工具 · 识别文字、翻译、画笔、荧光笔、橡皮擦、重做、截长屏", "识别文字 (⇧⌘O) · 仅在本机识别",
        "AI 翻译 · 识别的文字将发送给 AI 服务", "截长屏 (L) · ⌥ 点击保留原框", "放入暂存并识别文字 (⌘↩)",
      ][rawValue]
    }
    var symbol: String {
      [
        "square.on.circle", "arrow.up.right", "pencil", "highlighter", "square.grid.3x3.fill",
        "textformat", "eraser.fill", "arrowshape.turn.up.left.fill",
        "arrowshape.turn.up.right.fill",
        "xmark", "pin.fill", "square.and.arrow.down", "doc.on.doc", "ellipsis",
        "text.viewfinder", "character.bubble",
        "rectangle.expand.vertical", "tray.and.arrow.down",
      ][rawValue]
    }
  }
  // Keep only successful crops in memory, never the original desktop.
  static let recentLimit = 5
  private(set) var recent: [NSImage] = []
  private(set) var copyGeneration: Int?
  private var options: CaptureCanvas.Options?
  func remember(_ image: NSImage) {
    recent.insert(image, at: 0)
    recent = Array(recent.prefix(Self.recentLimit))
  }
  // Query the underlying application, since the capture overlay covers the display.
  nonisolated private static func controlFrame(_ pid: pid_t, _ point: CGPoint, _ display: CGRect)
    -> CGRect?
  {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.05)
    var hit: AXUIElement?
    guard
      AXUIElementCopyElementAtPosition(
        app, Float(display.minX + point.x), Float(display.maxY - point.y), &hit) == .success,
      let hit
    else { return nil }
    AXUIElementSetMessagingTimeout(hit, 0.05)
    var element = hit
    func attribute(_ key: String) -> CFTypeRef? {
      var value: CFTypeRef?
      guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else {
        return nil
      }
      return value
    }
    // A label or icon may be nested inside the actual button or list cell.
    let supported: Set<String> = [
      "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXTextField", "AXSlider",
      "AXSwitch", "AXComboBox", "AXLink", "AXImage", "AXTextArea", "AXList", "AXTable", "AXCell",
      "AXRow", "AXOutline", "AXToolbar", "AXScrollArea", "AXTabGroup", "AXMenuButton",
    ]
    for depth in 0...3 {
      guard let role = attribute(kAXRoleAttribute) as? String else { return nil }
      if supported.contains(role) { break }
      guard depth < 3, role != "AXWindow", role != "AXApplication",
        let parent = attribute(kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID()
      else { return nil }
      element = parent as! AXUIElement
      AXUIElementSetMessagingTimeout(element, 0.05)
    }
    guard
      let position = attribute(kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
      let size = attribute(kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID()
    else { return nil }
    var origin = CGPoint.zero
    var dimensions = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
      AXValueGetValue(size as! AXValue, .cgSize, &dimensions)
    else { return nil }
    return CGRect(
      x: origin.x - display.minX, y: display.maxY - origin.y - dimensions.height,
      width: dimensions.width, height: dimensions.height)
  }
  // A hit may be a label several levels under a cell or an entire HTML document.
  // Walk outwards to find the nearest viewport, clipping it to outer scroll views.
  nonisolated static func scrollFrame(
    _ pid: pid_t, _ point: CGPoint, _ display: CGRect, preferOuter: Bool = true,
    onPosition: ((Double) -> Void)? = nil, onViewport: ((ScrollViewport) -> Void)? = nil,
    onElements: ((AXUIElement, AXUIElement) -> Void)? = nil
  ) -> CGRect?
  {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.08)
    var hit: AXUIElement?
    let x = Float(display.minX + point.x)
    let y = Float(display.maxY - point.y)
    var status = AXUIElementCopyElementAtPosition(app, x, y, &hit)
    // WebKit can answer "not implemented" while building its accessibility tree.
    // Give it two display frames on this background lookup before a single retry.
    if status == .notImplemented || status == .cannotComplete {
      guard !Task.isCancelled else { return nil }
      Thread.sleep(forTimeInterval: 0.035)
      guard !Task.isCancelled else { return nil }
      status = AXUIElementCopyElementAtPosition(app, x, y, &hit)
    }
    guard status == .success, var node = hit else { return nil }
    func attr(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
      var value: CFTypeRef?
      guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else {
        return nil
      }
      return value
    }
    func child(_ key: String) -> AXUIElement? {
      guard let value = attr(node, key), CFGetTypeID(value) == AXUIElementGetTypeID() else {
        return nil
      }
      return (value as! AXUIElement)
    }
    func rect(_ element: AXUIElement) -> CGRect? {
      var origin = CGPoint.zero
      var size = CGSize.zero
      guard let p = attr(element, kAXPositionAttribute), let d = attr(element, kAXSizeAttribute),
        CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(d) == AXValueGetTypeID(),
        AXValueGetValue(p as! AXValue, .cgPoint, &origin),
        AXValueGetValue(d as! AXValue, .cgSize, &size),
        size.width > 0, size.height > 0
      else { return nil }
      return CGRect(
        x: origin.x - display.minX, y: display.maxY - origin.y - size.height, width: size.width,
        height: size.height)
    }
    var viewport = ScrollViewport(at: point)
    var webRoot: AXUIElement?
    var selectedPosition: Double?
    var nearestElement: AXUIElement?
    var outerElement: AXUIElement?
    let deadline = ProcessInfo.processInfo.systemUptime + 0.45
    for _ in 0..<40 {
      if Task.isCancelled || ProcessInfo.processInfo.systemUptime > deadline { break }
      AXUIElementSetMessagingTimeout(node, 0.06)
      guard let role = attr(node, kAXRoleAttribute) as? String, role != "AXApplication",
        role != "AXWindow"
      else { break }
      if role == "AXGroup", viewport.pane == nil, webRoot == nil,
        let subrole = attr(node, kAXSubroleAttribute) as? String,
        ["AXLandmarkMain", "AXLandmarkNavigation", "AXLandmarkComplementary"].contains(subrole),
        let frame = rect(node), viewport.usable(frame)
      {
        viewport.pane = frame
      }
      if role == "AXScrollArea" || role == "AXWebArea" || role == "AXBrowser" || role == "AXGroup"
        || role == "AXTable" || role == "AXOutline" || role == "AXList"
      {
        let vertical = child(kAXVerticalScrollBarAttribute)
        if role == "AXScrollArea" || role == "AXWebArea" || vertical != nil,
          var frame = rect(node), viewport.usable(frame)
        {
          var content = CGSize.zero
          if role == "AXScrollArea", let size = attr(node, "AXContentSize"),
            CFGetTypeID(size) == AXValueGetTypeID()
          {
            _ = AXValueGetValue(size as! AXValue, .cgSize, &content)
          }
          let scrollable = vertical.map { attr($0, kAXEnabledAttribute) as? Bool != false }
            ?? (content.height > frame.height)
          if scrollable {
            // Web and native accessibility wrappers can describe the same
            // scrollbar; prefer its identity over the wrapper identity.
            let identity = vertical ?? node
            if nearestElement == nil { nearestElement = identity }
            outerElement = identity
            selectedPosition = vertical.flatMap { attr($0, kAXValueAttribute) as? NSNumber }?.doubleValue
            if !preferOuter {
              viewport.include(frame, scrollable: true)
              if let selectedPosition { onPosition?(selectedPosition) }
              onViewport?(viewport)
              onElements?(identity, identity)
              return frame
            }
          }
          // Overlay scrollers still have AX geometry while hidden.
          if let vertical, attr(vertical, "AXHidden") as? Bool != true,
            let bar = rect(vertical), bar.width <= 26, bar.height > bar.width
          {
            if abs(frame.maxX - bar.maxX) <= 2 {
              frame.size.width = bar.minX - frame.minX
            } else if abs(frame.minX - bar.minX) <= 2 {
              frame.size.width = frame.maxX - bar.maxX
              frame.origin.x = bar.maxX
            }
          }
          let horizontal = child(kAXHorizontalScrollBarAttribute)
          if let horizontal, attr(horizontal, "AXHidden") as? Bool != true,
            let bar = rect(horizontal), bar.height <= 26, abs(frame.minY - bar.minY) <= 2
          {
            frame.size.height = frame.maxY - bar.maxY
            frame.origin.y = bar.maxY
          }
          if role == "AXWebArea" {
            // A nested web area (e.g. iframe) must not clip its outer page.
            webRoot = node
            viewport.web = frame
            if scrollable { viewport.include(frame, scrollable: true) }
          } else if scrollable || horizontal == nil {
            viewport.include(frame, scrollable: scrollable)
          }
        }
      }
      guard let parent = child(kAXParentAttribute), !CFEqual(parent, node) else { break }
      node = parent
    }
    // Read a bounded number of top-level landmarks, never the entire DOM.
    if let webRoot, onPosition == nil, !Task.isCancelled,
      ProcessInfo.processInfo.systemUptime < deadline
    {
      var children: CFArray?
      if AXUIElementCopyAttributeValues(webRoot, kAXChildrenAttribute as CFString, 0, 16, &children)
        == .success, let elements = children as? [AXUIElement]
      {
        for element in elements {
          if Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline { break }
          AXUIElementSetMessagingTimeout(element, 0.04)
          switch attr(element, kAXSubroleAttribute) as? String {
          case "AXLandmarkBanner": viewport.header = rect(element)
          case "AXLandmarkContentInfo": viewport.footer = rect(element)
          case "AXLandmarkNavigation", "AXLandmarkComplementary":
            if let side = rect(element) { viewport.sidebars.append(side) }
          default: break
          }
        }
      }
    }
    if let selectedPosition { onPosition?(selectedPosition) }
    onViewport?(viewport)
    if let nearestElement, let outerElement { onElements?(nearestElement, outerElement) }
    return viewport.frame
  }

  nonisolated static func scrollHit(_ pid: pid_t, _ point: CGPoint, _ display: CGRect) -> ScrollHit? {
    var viewport: ScrollViewport?
    var selectedElement: AXUIElement?
    guard let frame = scrollFrame(pid, point, display, onViewport: { viewport = $0 },
                                  onElements: { _, outer in selectedElement = outer }),
          let viewport else { return nil }
    var hit = ScrollHit(frame: frame, nested: viewport.nested)
    guard !hit.nested.isEmpty, let selectedElement else { return hit }
    // Probe exposed points. Some pages have several sibling scrollable lists:
    // only send wheel events where the nearest enabled scroller is our chosen
    // outer area. Bound the extra AX work to two probes.
    for p in hit.candidates(in: frame.intersection(CGRect(origin: .zero, size: display.size)),
                            preferred: point).prefix(2) {
      guard !Task.isCancelled else { return nil }
      var nearest: AXUIElement?
      _ = scrollFrame(pid, p, display, preferOuter: false, onElements: { first, _ in nearest = first })
      if let nearest, CFEqual(nearest, selectedElement) {
        hit.verifiedPoint = p
        break
      }
    }
    return hit
  }
  nonisolated static func isOuterScrollPoint(_ pid: pid_t, _ point: CGPoint, _ display: CGRect) -> Bool {
    var valid = false
    _ = scrollFrame(pid, point, display, onElements: { nearest, outer in
      valid = CFEqual(nearest, outer)
    })
    return valid
  }
  private var panels: [EditorPanel] = []
  private let displayRouter = CaptureDisplayRouter()
  private var pending: CheckedContinuation<Result, Never>?

  private var scrolling: ScrollSession?
  func select(pin: Bool, shortcut: CaptureShortcut? = nil) async throws -> Result {
    let previousApp = NSWorkspace.shared.frontmostApplication
    let content = try await SCShareableContent.excludingDesktopWindows(
      false, onScreenWindowsOnly: true)
    let screens = NSScreen.screens
    let cursorPosition = NSEvent.mouseLocation
    let cursor = NSCursor.currentSystem ?? .arrow
    defer {
      displayRouter.stop()
      NotificationCenter.default.removeObserver(self)
      panels.forEach {
        if let host = $0.contentView { CaptureOCRView.current(in: host)?.dismiss() }
        ($0.contentView as? CaptureCanvas)?.closeColorPanel()
        $0.orderOut(nil)
      }
      panels.removeAll()
      if let previousApp, previousApp.processIdentifier != getpid(),
        NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
        previousApp.activate(options: [])
      }
    }
    let trusted = AXIsProcessTrusted()
    for screen in screens {
      guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32,
        let display = content.displays.first(where: { $0.displayID == id })
      else { continue }
      let config = SCStreamConfiguration()
      config.width = Int(screen.frame.width * screen.backingScaleFactor)
      config.height = Int(screen.frame.height * screen.backingScaleFactor)
      config.showsCursor = false
      let displayBounds = CGDisplayBounds(id)
      let visible = try CapturePrivacy.visibleWindows()
      let raw = try await SCScreenshotManager.captureImage(
        contentFilter: SCContentFilter(display: display, excludingWindows: []),
        configuration: config)
      try Task.checkCancellation()
      guard CGDisplayBounds(id) == displayBounds else { throw CapturePrivacy.Unavailable() }
      let blocks = try CapturePrivacy.captureBlocks(before: visible, after: CapturePrivacy.visibleWindows(),
                                                    display: displayBounds)
      let image = try CapturePrivacy.masked(raw, size: screen.frame.size, blocks: blocks)
      let panel = EditorPanel(
        contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered, defer: false)
      panel.level = .screenSaver
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
      panel.hasShadow = false
      panel.hidesOnDeactivate = false
      panel.isFloatingPanel = true
      panel.becomesKeyOnlyIfNeeded = false
      panel.worksWhenModal = true
      panel.isOpaque = true
      panel.backgroundColor = .black
      let canvas = CaptureCanvas(frame: CGRect(origin: .zero, size: screen.frame.size))
      canvas.shortcut = shortcut
      canvas.blockedAreas = blocks
      if screen.frame.contains(cursorPosition) {
        canvas.cursorSnapshot = (
          cursor,
          CGPoint(x: cursorPosition.x - screen.frame.minX, y: cursorPosition.y - screen.frame.minY)
        )
      }
      canvas.source = NSImage(cgImage: image, size: screen.frame.size)
      panel.acceptsMouseMovedEvents = true
      var order: [CGWindowID: Int] = [:]
      for (index, item) in visible.enumerated() {
        if let id = item[kCGWindowNumber as String] as? CGWindowID { order[id] = index }
      }
      let ordered = content.windows.sorted {
        (order[$0.windowID] ?? Int.max) < (order[$1.windowID] ?? Int.max)
      }
      var sources: [ScrollSource] = []
      canvas.windows = ordered.compactMap { window in
        guard window.windowLayer == 0, window.isOnScreen else { return nil }
        let hit = displayBounds.intersection(window.frame)
        guard !hit.isNull, hit.width >= 16, hit.height >= 16 else { return nil }
        sources.append(ScrollSource(id: window.windowID, owner: window.owningApplication?.processID,
                                    frame: window.frame))
        return CGRect(
          x: hit.minX - displayBounds.minX, y: displayBounds.maxY - hit.maxY,
          width: hit.width, height: hit.height)
      }
      canvas.windows.append(canvas.bounds)
      if trusted {
        let processes = sources.map(\.owner)
        canvas.scrollAt = { point, index in
          guard index < processes.count, let pid = processes[index] else { return nil }
          return CaptureEditor.scrollHit(pid, point, displayBounds)
        }
        canvas.controlAt = { point, index in
          guard index < processes.count, let pid = processes[index] else { return nil }
          return CaptureEditor.controlFrame(pid, point, displayBounds)
        }
      }
      canvas.pixels = NSBitmapImageRep(cgImage: image)
      canvas.recent = recent
      if let options { canvas.apply(options) }
      canvas.pinOnReturn = pin
      canvas.startScroll = { [weak self, weak canvas] rect in
        guard let self, let canvas, self.pending != nil, self.scrolling == nil else { return }
        self.panels.forEach { $0.orderOut(nil) }
        let session = ScrollSession()
        self.scrolling = session
        session.detected = canvas.detectedScroll
        session.refineEdges = canvas.refineScroll
        session.scrollPoint = canvas.scrollPoint
        session.lockOuterViewport = canvas.outerScrollLocked
        session.autoTargetAvailable = canvas.autoScrollTargetAvailable
        if let index = canvas.scrollSourceWindowIndex, sources.indices.contains(index) {
          session.sourceWindow = sources[index]
          if trusted, let pid = sources[index].owner {
            let origin = screen.frame.origin
            let preferOuter = canvas.refineScroll
            if canvas.outerScrollLocked {
              session.validateTarget = { target in
                let anchor = CGPoint(x: target.x - origin.x, y: target.y - origin.y)
                return CaptureEditor.isOuterScrollPoint(pid, anchor, displayBounds)
              }
            }
            session.readPosition = { target in
              let anchor = CGPoint(x: target.x - origin.x, y: target.y - origin.y)
              var position: Double?
              _ = CaptureEditor.scrollFrame(pid, anchor, displayBounds, preferOuter: preferOuter, onPosition: { position = $0 })
              return position
            }
          }
        }
        session.onEscape = { [weak self] in
          self?.scrolling = nil
          self?.finish(.cancel)
        }
        session.done = { [weak self, weak canvas] image in
          self?.scrolling = nil
          guard let self, let canvas, let panel = canvas.window as? EditorPanel,
                self.pending != nil else { return }
          if let image { canvas.installLong(image, inspect: true) }
          self.displayRouter.show(panel, among: self.panels)
        }
        session.startLive(screen: screen, display: display, rect: rect)
      }
      canvas.complete = { [weak self, weak canvas] result in
        self?.options = canvas?.options
        self?.copyGeneration = canvas?.copyGeneration
        self?.finish(result)
      }
      canvas.begin = { [weak self, weak canvas] in
        guard let self, let canvas, let panel = canvas.window as? EditorPanel else { return }
        // Defensive: only the chosen screen is ordered even when a selection
        // is triggered by keyboard rather than a click.
        self.displayRouter.show(panel, among: self.panels)
        for other in self.panels where other !== panel {
          (other.contentView as? CaptureCanvas)?.clearSelection()
        }
      }
      panel.contentView = canvas
      panel.setFrame(screen.frame, display: false)
      panels.append(panel)
    }
    guard !panels.isEmpty, screens == NSScreen.screens else { return .cancel }
    NotificationCenter.default.addObserver(
      self, selector: #selector(cancel),
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    return await withCheckedContinuation {
      pending = $0
      displayRouter.start(panels: { [weak self] in self?.panels ?? [] }, canSwitch: { [weak self] panel in
        guard let self, self.pending != nil, self.scrolling == nil,
              let canvas = panel.contentView as? CaptureCanvas else { return false }
        return canvas.canSwitchDisplays
      }, prepare: { panel, point in
        (panel.contentView as? CaptureCanvas)?.trackCurrentPosition(at: point)
      })
    }
  }

  @objc func cancel() {
    displayRouter.stop()
    panels.forEach { ($0.contentView as? CaptureCanvas)?.closeColorPanel() }
    finish(.cancel)
  }
  private func finish(_ result: Result) {
    displayRouter.stop()
    let continuation = pending
    pending = nil
    scrolling?.cancel()
    continuation?.resume(returning: result)
  }
}

final class EditorPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, event.keyCode == 53,
      let canvas = contentView as? CaptureCanvas,
      canvas.cancelScreenshotFromEscape(event) { return }
    super.sendEvent(event)
  }
}

final class CaptureCanvas: NSView, NSTextViewDelegate {
  typealias Action = CaptureEditor.Action
  var shortcut: CaptureShortcut?
  var recent: [NSImage] = []
  private var replayIndex = -1
  private var replayImage: NSImage? { replayIndex >= 0 ? recent[replayIndex] : nil }
  // The same in-memory raster can return via history or a pin, without the
  // original long-capture UI. Never infer its provenance from size or a file.
  private static let longRasters = NSHashTable<NSImage>(options: [.weakMemory, .objectPointerPersonality])
  private(set) var editingPin = false
  func editPin(_ image: NSImage, in rect: CGRect) {
    clearSelection()
    editingPin = true
    recent = [image]
    replayIndex = 0
    region = rect
    preparePreview(image, size: rect.size)
    refreshTips()
    needsDisplay = true
  }
  var startScroll: ((CGRect) -> Void)?
  var scrollAt: (@Sendable (CGPoint, Int) -> ScrollHit?)?
  private var scrollLookup: Task<Void, Never>?
  private var windowPick: (point: CGPoint, rect: CGRect)?
  private(set) var detectedScroll = false
  private(set) var refineScroll = false
  private(set) var scrollPoint: CGPoint?
  private(set) var outerScrollLocked = false
  private(set) var autoScrollTargetAvailable = true
  private(set) var scrollSourceWindowIndex: Int?
  private func cancelScrollLookup() {
    scrollLookup?.cancel()
    scrollLookup = nil
  }
  private func beginScroll(exact: Bool, atPointer: Bool = false) {
    guard !editingPin, replayImage == nil, drag == nil else { return }
    guard marks.isEmpty else {
      message = "请在添加标注前开始长截图"
      needsDisplay = true
      return
    }
    cancelScrollLookup()
    let original = region
    let pick = windowPick.flatMap { $0.rect == original ? $0.point : nil }
    // L follows the pointer. A click on the tools menu must instead remember
    // where the user selected the window, even if the menu covers another pane.
    let usePointer = atPointer && original.insetBy(dx: 4, dy: 4).contains(pointer)
      && !bar.contains(pointer) && !palette.contains(pointer)
    let point = original.isEmpty || usePointer
      ? pointer : (pick ?? CGPoint(x: original.midX, y: original.midY))
    let index = windows.firstIndex { $0.contains(point) }
    let windowRect = index.map { windows[$0] } ?? bounds
    let permitted = original.isEmpty ? windowRect : original.intersection(windowRect)
    let center = CGPoint(x: permitted.midX, y: permitted.midY)
    let probeCenter =
      (pick != nil || original.isEmpty) && permitted.contains(center)
      && windows.firstIndex { $0.contains(center) } == index && point != center
    let provider = scrollAt
    let request = !exact && provider != nil && index != nil
    tool = nil
    detectedScroll = false
    message = request ? "正在识别滚动区域…" : ""
    needsDisplay = true
    scrollLookup = Task { [weak self] in
      var match: ScrollHit?
      if request, let index, let provider {
        let work = Task.detached(priority: .userInitiated) { () -> ScrollHit? in
          if let hit = provider(point, index), hit.frame.contains(point) { return hit }
          // A second hit can recover a missed label but must stay in the same pane.
          if probeCenter && !Task.isCancelled, let hit = provider(center, index), hit.frame.contains(point) {
            return hit
          }
          return nil
        }
        match = await withTaskCancellationHandler(
          operation: { await work.value }, onCancel: { work.cancel() })
      }
      guard !Task.isCancelled, let self, self.region == original else { return }
      self.scrollLookup = nil
      self.refineScroll = !exact
      self.scrollPoint = nil
      self.outerScrollLocked = false
      self.autoScrollTargetAvailable = true
      self.scrollSourceWindowIndex = index
      // Automatic nested mode deliberately takes the outer viewport. Option
      // + long capture still bypasses AX and preserves the hand-drawn box.
      let candidate = match.map { hit in
        (hit.nested.isEmpty ? permitted : windowRect).intersection(hit.frame)
      } ?? .null
      let valid =
        !candidate.isNull
        && candidate.contains(point)
        && candidate.width >= 48
        && candidate.height >= 80
      if valid {
        self.detectedScroll = true
        self.region = candidate
        self.refreshTips()
      } else if original.isEmpty, provider != nil, let index, index < self.windows.count - 1 {
        self.region = windowRect
        self.refreshTips()
      } else if original.isEmpty {
        self.message = provider == nil ? "请开启辅助功能，或手动框选后点长截图" : "未识别到滚动区，请手动框选后点长截图"
        self.needsDisplay = true
        return
      }
      guard self.region.width >= 48, self.region.height >= 80 else {
        self.message = "请扩大滚动选区"
        self.needsDisplay = true
        return
      }
      self.message = ""
      self.needsDisplay = true
      if !exact && self.region.contains(point) {
        if valid, let match, !match.nested.isEmpty {
          self.outerScrollLocked = true
          self.scrollPoint = match.target(in: self.region, preferred: point)
          self.autoScrollTargetAvailable = self.scrollPoint.map { safe in
            self.windows.firstIndex(where: { $0.contains(safe) }) == index
          } ?? false
          if !self.autoScrollTargetAvailable { self.scrollPoint = nil }
        } else {
          self.scrollPoint = ScrollSession.targetPoint(point, in: self.region)
        }
      }
      guard !self.rejectBlocked(self.region, anyOverlap: true) else { return }
      self.startScroll?(self.region)
    }
  }
  private var message = ""
  private(set) var translationAvailable = false
  private var availabilityObserver: AnyCancellable?
  private func clearMessage() {
    guard !message.isEmpty else { return }
    message = ""
    needsDisplay = true
  }
  private var longCapture = false
  // A CGImage-backed NSImage can report representation dimensions at the
  // current screen scale. Record the backing dimensions once per replay.
  private(set) var longPixelSize: (width: Int, height: Int)?
  private(set) var longPreview: NSImage?
  private struct TranslationLayer {
    let image: CGImage
    let frame: CGRect
    let labels: [Mark]
  }
  private var translationLayer: TranslationLayer?
  var translationPreview: CGImage? { translationLayer?.image }
  private(set) var blurPreviews: [Int: NSImage] = [:]
  private var blurTasks: [Int: Task<Void, Never>] = [:]
  private var failedBlurs = Set<Int>()
  private var previewTask: Task<Void, Never>?
  private var inspector: NSScrollView?
  private var inspectButton: NSButton?
  private var inspectionActions: NSStackView?
  @objc private func toggleInspection() {
    guard let image = replayImage, let inspectButton else { return }
    if toolsOpen { toolsOpen = false }
    if let inspector {
      inspector.removeFromSuperview()
      self.inspector = nil
      inspectionActions?.removeFromSuperview()
      inspectionActions = nil
      inspectButton.title = "查看原图"
    } else {
      commitText()
      let size = CGSize(
        width: min(bounds.width - 48, image.size.width),
        height: min(bounds.height - 120, image.size.height))
      let scroll = NSScrollView(
        frame: CGRect(
          x: floor(bounds.midX - size.width / 2), y: floor(bounds.midY - size.height / 2),
          width: size.width, height: size.height))
      scroll.backgroundColor = .underPageBackgroundColor
      scroll.hasVerticalScroller = true
      scroll.hasHorizontalScroller = true
      scroll.autohidesScrollers = true
      scroll.scrollerStyle = .overlay
      let view = NSImageView(frame: CGRect(origin: .zero, size: image.size))
      view.image = image
      view.imageScaling = .scaleNone
      scroll.documentView = view
      addSubview(scroll)
      view.scroll(CGPoint(x: 0, y: max(0, image.size.height - scroll.contentSize.height)))
      inspector = scroll
      inspectButton.title = "返回标注"
      let actions = NSStackView(views: [
        NSButton(title: "复制", target: self, action: #selector(copyInspection)),
        NSButton(title: "保存 PNG", target: self, action: #selector(saveInspection)),
        NSButton(title: "贴图", target: self, action: #selector(pinInspection)),
      ])
      actions.orientation = .horizontal
      actions.spacing = 8
      let natural = actions.fittingSize
      actions.frame = CGRect(x: min(bounds.maxX - natural.width - 12, bounds.midX + 65),
        y: bounds.maxY - 44, width: natural.width, height: 32)
      // On unusually narrow displays, keep the controls separate from the edit button.
      if actions.frame.minX >= inspectButton.frame.maxX + 4 {
        addSubview(actions)
        inspectionActions = actions
      }
    }
    window?.makeFirstResponder(self)
    needsDisplay = true
  }
  @objc private func copyInspection() { export(.copy) }
  @objc private func saveInspection() { export(.save) }
  @objc private func pinInspection() { export(.pin) }
  private func endInspection() {
    inspectionActions?.removeFromSuperview()
    inspectionActions = nil
    inspector?.removeFromSuperview()
    inspector = nil
    inspectButton?.removeFromSuperview()
    inspectButton = nil
    longCapture = false
    previewTask?.cancel()
    previewTask = nil
    longPixelSize = nil
    longPreview = nil
    blurTasks.values.forEach { $0.cancel() }
    blurTasks.removeAll()
    blurPreviews.removeAll()
    failedBlurs.removeAll()
  }
  func installLong(_ image: NSImage, inspect: Bool = true) {
    clearSelection()
    Self.longRasters.add(image)
    recent.insert(image, at: 0)
    if recent.count > CaptureEditor.recentLimit { recent.removeLast(recent.count - CaptureEditor.recentLimit) }
    replayIndex = 0
    longCapture = true
    let button = NSButton(title: "查看原图", target: self, action: #selector(toggleInspection))
    button.frame = CGRect(x: bounds.midX - 55, y: bounds.maxY - 45, width: 110, height: 34)
    button.bezelColor = ButtonTheme.current.nsColor
    button.toolTip = "以原始尺寸查看未标注长图，按 Esc 返回"
    addSubview(button)
    inspectButton = button
    let factor = min(
      1, (bounds.width - 60) / image.size.width, (bounds.height - 180) / image.size.height)
    // Leave a hittable coordinate on both axes even on a 1× display.
    let w = max(1, image.size.width * factor)
    let h = max(1, image.size.height * factor)
    region = CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    preparePreview(image, size: region.size)
    refreshTips()
    if inspect { toggleInspection() }
  }

  // Resample once in a bitmap context. Repeatedly drawing a very tall source
  // into the layer can block the main thread on color conversion and scaling.
  // Inspection, OCR, redactions and export always use the original replayImage.
  private func preparePreview(_ image: NSImage, size: CGSize) {
    guard Self.longRasters.contains(image), image.representations.count == 1,
      size.width.isFinite, size.height.isFinite,
      let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
    longPixelSize = (source.width, source.height)
    let scale = window?.backingScaleFactor ?? 2
    let width = Int(ceil(size.width * scale))
    let height = Int(ceil(size.height * scale))
    guard width > 0, height > 0, source.height >= height * 2, source.colorSpace?.model == .rgb else { return }
    previewTask = Task { [weak self, weak image] in
      let preview = await Self.scaledPreview(source, width: width, height: height)
      guard !Task.isCancelled, let self, let image, self.replayImage === image else { return }
      self.longPreview = preview.map { NSImage(cgImage: $0, size: size) }
      self.previewTask = nil
      self.needsDisplay = true
    }
  }

  nonisolated private static func scaledPreview(_ source: CGImage, width: Int, height: Int) async -> CGImage? {
    guard !Task.isCancelled, let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: source.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.interpolationQuality = .high
    context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
  }

  // One small preview per strength, independent of stroke position. Hide
  // the clipped area until its preview is ready. Never sample this for OCR.
  private func previewBlur(_ preview: NSImage, blockSize: Int) -> NSImage? {
    if let image = blurPreviews[blockSize] { return image }
    guard blurTasks[blockSize] == nil, !failedBlurs.contains(blockSize) else { return nil }
    guard let pixels = preview.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
      failedBlurs.insert(blockSize)
      return nil
    }
    let frame = region
    blurTasks[blockSize] = Task { [weak self, weak preview] in
      let image = await LongBitmap.shared.preview(pixels, frame: frame, blockSize: blockSize)
      guard !Task.isCancelled, let self, let preview, self.longPreview === preview else { return }
      self.blurTasks.removeValue(forKey: blockSize)
      if let image {
        self.blurPreviews[blockSize] = NSImage(cgImage: image, size: frame.size)
      } else {
        self.failedBlurs.insert(blockSize)
      }
      self.needsDisplay = true
    }
    return nil
  }

  // Immutable snapshot of the AppKit path, recorded on the main actor.
  private struct Clip: @unchecked Sendable {
    let path: CGPath
    let flatness: CGFloat
  }

  // Keep the bitmap exclusive between the serial Core Image worker and
  // main-actor AppKit batches. No graphics state or lock spans a suspension.
  private actor LongBitmap {
    static let shared = LongBitmap()

    func preview(_ pixels: CGImage, frame: CGRect, blockSize: Int) -> CGImage? {
      guard !Task.isCancelled,
        let image = CaptureCanvas.blur(pixels, in: frame, rect: frame, blockSize: blockSize),
        let buffer = CGContext(data: nil, width: pixels.width, height: pixels.height,
          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return nil }
      buffer.draw(image, in: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
      return buffer.makeImage()
    }

    func drawClipped(
      _ source: CGImage, size: CGSize, in frame: CGRect,
      mosaic: (rect: CGRect, blockSize: Int, smooth: Bool)?,
      clip: Clip, onto surface: borrowing Mutex<CGContext>
    ) throws {
      try Task.checkCancellation()
      let image: CGImage, destination: CGRect
      var interpolation = CGInterpolationQuality.default
      if let mosaic {
        destination = mosaic.rect
        if mosaic.smooth,
          let filtered = CaptureCanvas.blur(source, in: frame, rect: destination, blockSize: mosaic.blockSize) {
          image = filtered
        } else {
          // Downsampling the original and enlarging the tiles can each
          // stall a frame. Keep both off-main, including the CI fallback.
          // Only immutable pixels cross actors. All AppKit objects used
          // here are private to this synchronous offscreen operation.
          image = try autoreleasepool {
            let raster = NSImage(cgImage: source, size: size)
            let tiny = CaptureCanvas.pixelated(raster, in: frame, rect: destination, blockSize: mosaic.blockSize)
            guard let pixels = tiny.cgImage(forProposedRect: nil, context: nil, hints: nil)
            else { throw CocoaError(.fileReadUnknown) }
            return pixels
          }
          interpolation = mosaic.smooth ? .high : .none
        }
      } else {
        // Erase by painting the unmodified capture under the path, with
        // source-over even for translucent pixels, exactly as in export.
        image = source
        destination = frame
      }
      try Task.checkCancellation()
      // Materialize the potentially lazy CI result here, under the exact
      // same clip and source-over blend as the exported AppKit image.
      surface.withLock { bitmap in
        bitmap.saveGState()
        bitmap.clip(to: frame)
        // AppKit's default curve tolerance differs from Core Graphics'.
        // Match freehand edges exactly, including semitransparent coverage.
        bitmap.setFlatness(clip.flatness)
        bitmap.addPath(clip.path)
        bitmap.clip()
        bitmap.interpolationQuality = interpolation
        bitmap.draw(image, in: destination)
        bitmap.restoreGState()
      }
      try Task.checkCancellation()
    }

    func copy(_ source: CGImage) throws -> sending CGContext {
      try Task.checkCancellation()
      let width = source.width, height = source.height
      guard let bitmap = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { throw CocoaError(.fileReadUnknown) }
      // Crop coordinates start at the top, bitmap coordinates at the bottom.
      // Copy at 1:1 into the same format as renderedSelection, never the preview.
      for top in stride(from: 0, to: height, by: 512) {
        try Task.checkCancellation()
        let rows = min(512, height - top)
        guard let strip = source.cropping(to: CGRect(x: 0, y: top, width: width, height: rows))
        else { throw CocoaError(.fileReadCorruptFile) }
        bitmap.draw(strip, in: CGRect(x: 0, y: height - top - rows, width: width, height: rows))
      }
      try Task.checkCancellation()
      return bitmap
    }
  }

  func ocrSelection() -> (pixels: CGImage, redactions: CaptureRedactions, prepare: CaptureOCRView.PreparePixels?)? {
    guard !region.isEmpty, drag == nil, field == nil else { return nil }
    // Only replay a known single capture. Keep AppKit's normal rendering
    // for arbitrary imports, live screen crops and cursor overlays.
    guard !marks.isEmpty, draft == nil, editingIndex == nil,
      let image = replayImage, Self.longRasters.contains(image), image.representations.count == 1,
      let longPixelSize, let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
      pixels.width == longPixelSize.width, pixels.height == longPixelSize.height
    else {
      guard let crop = renderedSelection(),
        let pixels = crop.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
      return (pixels, .of(crop), nil)
    }
    let selection = region, snapshot = marks, revision = markRevision, size = image.size
    let inherited = CaptureRedactions.of(image)
    let masks = CaptureRedactions(paths: snapshot.compactMap(\.redactionPath), in: selection,
                                  inheriting: inherited)
    return (pixels, masks, { [weak self] in
      @MainActor func validate() throws {
        try Task.checkCancellation()
        guard self?.markRevision == revision, self?.region == selection, self?.replayImage === image,
          CaptureRedactions.of(image) === inherited else { throw CancellationError() }
      }
      try validate()
      let surface = Mutex(try await LongBitmap.shared.copy(pixels))
      try validate()
      guard let self else { throw CancellationError() }
      surface.withLock { bitmap in
        bitmap.scaleBy(x: CGFloat(pixels.width) / selection.width, y: CGFloat(pixels.height) / selection.height)
        bitmap.translateBy(x: -selection.minX, y: -selection.minY)
      }
      var start = 0
      while start < snapshot.count {
        if start != 0 {
          await Task.yield()
          try validate()
        }
        // Start a new batch at each image filter and every 16 labels.
        let batch = snapshot[start...].prefix(16)
        let end = batch.dropFirst().firstIndex { $0.kind == .mosaic || $0.kind == .eraser } ?? batch.endIndex
        let mark = snapshot[start]
        var regular = start
        if mark.kind == .eraser || mark.kind == .mosaic {
          let clip = mark.filterClip
          let rect = clip.bounds.intersection(selection)
          if !rect.isEmpty, !rect.isNull {
            try await LongBitmap.shared.drawClipped(
              pixels, size: size, in: selection,
              mosaic: mark.kind == .eraser ? nil : (rect, mark.blockSize, mark.smooth),
              clip: Clip(path: clip.cgPath, flatness: clip.flatness), onto: surface)
            try validate()
          }
          regular += 1
        }
        if regular < end {
          surface.withLock { bitmap in
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
            self.drawMarks(snapshot[regular..<end])
            NSGraphicsContext.restoreGraphicsState()
          }
        }
        start = end
      }
      try validate()
      guard let result = surface.withLock({ $0.makeImage() }) else { throw CocoaError(.fileReadUnknown) }
      return result
    })
  }

  private func recognizeSelection(translate: Bool) {
    guard !region.isEmpty, drag == nil, field == nil else { return }
    cancelScrollLookup()
    clearMessage()
    let selection = region
    guard let crop = ocrSelection() else { return }
    // The same frozen crop supplies both the OCR exclusions and the fill behind each line.
    let palette = TranslationPalette()
    CaptureOCRView.present(in: self, selection: selection, pixels: crop.pixels, excluding: crop.redactions,
                           copyBoard: copyBoard, translate: translate, prepare: {
      let pixels = try await crop.prepare?() ?? crop.pixels
      palette.image = pixels
      return pixels
    }) { [weak self] lines, values in
      guard let self, self.region == selection, let pixels = palette.image else { return }
      self.vertex = nil
      self.selected = nil
      self.tool = nil
      self.applyTranslations(lines, values, image: pixels, backgrounds: palette.colors)
      self.refreshTips()
    }
    let size = CGSize(width: crop.pixels.width, height: crop.pixels.height)
    CaptureOCRView.current(in: self)?.prepareApply = { lines in
      if let pixels = palette.image { palette.prepare(pixels, lines: lines) }
    }
    CaptureOCRView.current(in: self)?.firstOverflow = { lines, values in
      Self.firstOverflow(lines, values, pixels: size)
    }
  }
  // Measure at a fixed scale. A long capture may only be a few points wide
  // in the preview. Readability depends on exported pixels, not that zoom.
  // A different system-font size can use different glyph widths. Scale the
  // measured run as one unit so preview and export keep the same bounds.
  private static let translationFont = NSFont.systemFont(ofSize: 16)
  private static func translationLayout(_ measured: CGSize, in size: CGSize)
    -> (font: NSFont, height: CGFloat, scale: CGFloat)
  {
    let font = translationFont
    let scale = min(size.height * 0.8 / font.pointSize, size.width / max(1, measured.width),
                    size.height / max(1, measured.height))
    return (font, measured.height, scale)
  }

  static func translationsFit(_ lines: [CaptureLine], _ values: [String], pixels: CGSize) -> Bool {
    lines.count == values.count && firstOverflow(lines, values, pixels: pixels) == nil
  }

  private static func firstOverflow(_ lines: [CaptureLine], _ values: [String], pixels: CGSize) -> Int? {
    // Repeated labels share glyph metrics, but each box has its own zoom.
    // Keep these strings only for the duration of this validation.
    var metrics: [NSString: CGSize] = [:]
    for (index, pair) in zip(lines, values).enumerated() {
      let (line, value) = pair
      let size = CGSize(width: line.box.width * pixels.width, height: line.box.height * pixels.height)
      // Tiny originals can keep their size, but never shrink any further.
      guard size.width > 0, size.height > 0, value.utf8.count <= 100_000,
        CaptureOCRView.hasVisibleText(value) else { return index }
      let text = value as NSString
      let measured = metrics[text] ?? text.size(withAttributes: [.font: translationFont])
      metrics[text] = measured
      let layout = translationLayout(measured, in: size)
      if layout.scale * layout.font.pointSize < min(10, size.height * 0.8) { return index }
    }
    return nil
  }
  // Both callbacks belong to one OCR dialog and its immutable crop. Closing
  // the dialog releases the palette and cancels any remaining sampling.
  @MainActor private final class TranslationPalette {
    var image: CGImage?
    var colors: [NSColor]?
    private var task: Task<Void, Never>?

    func prepare(_ image: CGImage, lines: [CaptureLine]) {
      guard task == nil else { return }
      task = Task { [weak self] in
        let colors = await Self.sample(image, lines: lines)
        guard !Task.isCancelled else { return }
        self?.colors = colors
      }
    }

    deinit { task?.cancel() }

    nonisolated private static func sample(_ image: CGImage, lines: [CaptureLine]) async -> [NSColor]? {
      let sampler = BackgroundSampler()
      var result = [NSColor]()
      result.reserveCapacity(lines.count)
      for line in lines {
        guard !Task.isCancelled else { return nil }
        result.append(sampler.color(image, box: line.box))
      }
      return result
    }
  }

  // Reuse a single bitmap per request. The median resists foreground glyphs;
  // a histogram gives the same 140th sample without sorting every channel.
  private struct BackgroundSampler {
    let context = CGContext(
      data: nil, width: 31, height: 9, bitsPerComponent: 8, bytesPerRow: 124,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)

    func color(_ image: CGImage, box: CGRect) -> NSColor {
      let width = CGFloat(image.width), height = CGFloat(image.height)
      let area = CGRect(
        x: box.minX * width, y: (1 - box.maxY) * height, width: box.width * width,
        height: box.height * height
      ).integral
      guard let sample = image.cropping(to: area), let context,
        let buffer = context.data?.assumingMemoryBound(to: UInt8.self)
      else { return NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1) }
      context.interpolationQuality = .none
      context.setBlendMode(.copy)
      context.draw(sample, in: CGRect(x: 0, y: 0, width: 31, height: 9))
      func median(_ channel: Int) -> CGFloat {
        var counts = [Int](repeating: 0, count: 256)
        for i in 0..<279 { counts[Int(buffer[i * 4 + channel])] += 1 }
        var cumulative = 0
        for (value, count) in counts.enumerated() {
          cumulative += count
          if cumulative >= 140 { return CGFloat(value) / 255 }
        }
        return 1
      }
      return NSColor(srgbRed: median(0), green: median(1), blue: median(2), alpha: 1)
    }
  }

  static func translationBackground(_ image: CGImage, box: CGRect) -> NSColor {
    BackgroundSampler().color(image, box: box)
  }
  private func lineRect(_ line: CaptureLine) -> CGRect {
    let b = line.box
    return CGRect(
      x: region.minX + b.minX * region.width, y: region.minY + b.minY * region.height,
      width: b.width * region.width, height: b.height * region.height)
  }
  func applyTranslations(_ lines: [CaptureLine], _ values: [String], image: CGImage? = nil,
                         backgrounds: [NSColor]? = nil) {
    checkpoint()
    translationLayer = nil
    let backgrounds = backgrounds?.count == lines.count ? backgrounds : nil
    let sampler = backgrounds == nil && image != nil ? BackgroundSampler() : nil
    for (index, pair) in zip(lines, values).enumerated() {
      let (line, value) = pair
      let rect = lineRect(line)
      let background =
        backgrounds?[index] ?? image.flatMap { sampler?.color($0, box: line.box) }
        ?? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
      let brightness =
        0.299 * background.redComponent + 0.587 * background.greenComponent + 0.114
        * background.blueComponent
      marks.append(
        Mark(
          kind: .translate, points: [rect.origin, CGPoint(x: rect.maxX, y: rect.maxY)],
          ink: brightness > 0.5 ? .black : .white,
          text: value, translationFill: background))
    }
    needsDisplay = true
  }
  private static let commonButtons: [Action] = [.tools, .shape, .arrow, .mosaic, .text, .undo]
  private static let captureButtons = commonButtons + [.cancel, .shelf, .pin, .save, .copy]
  private static let pinButtons = commonButtons + [.save, .copy, .pin]
  private var buttons: [Action] { editingPin ? Self.pinButtons : Self.captureButtons }
  // Preserve keyboard entry: Down opens OCR first, Up goes straight to long capture.
  private let tools: [Action] = [.ocr, .translate, .pen, .marker, .eraser, .redo, .scroll]
  private(set) var toolsOpen = false {
    didSet {
      hover = nil
      focusedTool = nil
      // Keep the menu current without consulting AI settings on every pointer move.
      if toolsOpen {
        translationAvailable = CaptureOCRView.translationProvider() != nil
        availabilityObserver = CaptureOCRView.observeTranslationAvailability { [weak self] in
          guard let self, self.toolsOpen else { return }
          let available = CaptureOCRView.translationProvider() != nil
          guard self.translationAvailable != available else { return }
          self.translationAvailable = available
          if self.focusedTool == .translate { self.focusedTool = nil }
          if self.hover == .translate { self.hover = nil }
          self.needsDisplay = true
        }
      } else {
        availabilityObserver = nil
      }
      refreshTips()
      needsDisplay = true
    }
  }
  private var focusedTool: Action? {
    didSet { if oldValue != focusedTool { needsDisplay = true } }
  }
  private let toolsWidth: CGFloat = 52
  private var vertex: CGPoint?
  var cursorSnapshot: (NSCursor, CGPoint)?
  private var includeCursor = false
  private func drawCapturedPointer() {
    guard includeCursor, replayImage == nil, let (cursor, p) = cursorSnapshot else { return }
    let origin = CGPoint(
      x: p.x - cursor.hotSpot.x, y: p.y + cursor.hotSpot.y - cursor.image.size.height)
    cursor.image.draw(in: CGRect(origin: origin, size: cursor.image.size))
  }
  var source = NSImage()
  var pinOnReturn = false
  var complete: ((CaptureEditor.Result) -> Void)?
  var begin: (() -> Void)?
  private var accent: NSColor { ButtonTheme.current.nsColor }
  var windows: [CGRect] = []
  var blockedAreas: [CGRect] = []
  private func rejectBlocked(_ rect: CGRect, anyOverlap: Bool = false) -> Bool {
    guard replayImage == nil, !editingPin,
      blockedAreas.contains(where: { anyOverlap ? $0.intersects(rect) : $0.contains(rect) })
    else { return false }
    message = "此窗口不允许截取，请重新选择区域"
    needsDisplay = true
    return true
  }
  var controlAt: (@Sendable (CGPoint, Int) -> CGRect?)?
  private var lookup: Task<Void, Never>?
  private var control = CGRect.zero
  private var inspectControls = false
  var pixels: NSBitmapImageRep?
  private var pointer = CGPoint(x: -1, y: -1)
  private var hoveredWindow = CGRect.zero
  private var magnify = false
  private var hexColor = true
  private let colors: [NSColor] = [
    0x000000, 0x828282, 0x850012, 0xed1c24, 0xff7f27, 0xfff200, 0x22b14c, 0x00a2e8, 0x3f48cc,
    0xa349a4,
    0xffffff, 0xc3c3c3, 0xb97a57, 0xffaec9, 0xffc90e, 0xefe4b0, 0xb5e61d, 0x99d9ea, 0x7092be,
    0xc8bfe7,
  ].map { value in
    NSColor(
      srgbRed: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255,
      blue: CGFloat(value & 255) / 255, alpha: 1)
  }
  private var ink = NSColor(srgbRed: 0.93, green: 0.11, blue: 0.14, alpha: 1)
  private var widths: [Action: CGFloat] = [
    .shape: 1, .arrow: 2.5, .pen: 12, .marker: 14, .mosaic: 14, .eraser: 14,
  ]
  private var thickness: CGFloat {
    get { widths[tool ?? .pen] ?? 3 }
    set { if let tool { widths[tool] = newValue } }
  }
  private var rectangleMode: Set<Action> = [.mosaic, .eraser]
  private var mosaicSize = 3
  private var blurSize = 6
  private var blockSize: Int {
    get { smooth ? blurSize : mosaicSize }
    set { if smooth { blurSize = newValue } else { mosaicSize = newValue } }
  }
  nonisolated private static func pixelated(
    _ image: NSImage, in frame: CGRect?, rect: CGRect, blockSize: Int
  ) -> NSImage {
    let unit = CGFloat(blockSize) * 2
    let tiny = NSImage(size: NSSize(width: ceil(rect.width / unit), height: ceil(rect.height / unit)))
    var from = rect
    if let frame {
      let sx = image.size.width / frame.width, sy = image.size.height / frame.height
      from = CGRect(
        x: (rect.minX - frame.minX) * sx, y: (rect.minY - frame.minY) * sy,
        width: rect.width * sx, height: rect.height * sy)
    }
    tiny.lockFocus()
    image.draw(in: CGRect(origin: .zero, size: tiny.size), from: from, operation: .copy, fraction: 1)
    tiny.unlockFocus()
    return tiny
  }
  nonisolated private static let ciContext = CIContext(options: [.cacheIntermediates: false])
  nonisolated private static func blur(
    _ image: CGImage, in frame: CGRect, rect: CGRect, blockSize: Int
  ) -> CGImage? {
    let sx = CGFloat(image.width) / frame.width, sy = CGFloat(image.height) / frame.height
    let target = CGRect(
      x: (rect.minX - frame.minX) * sx, y: (rect.minY - frame.minY) * sy,
      width: rect.width * sx, height: rect.height * sy)
    let input = CIImage(cgImage: image).clampedToExtent()
    let output = input.applyingFilter(
      "CIGaussianBlur", parameters: [kCIInputRadiusKey: CGFloat(blockSize) * sx])
    return ciContext.createCGImage(output, from: target)
  }

  private func intensity(_ x: CGFloat) -> Int {
    min(24, max(3, 3 + Int(((x - 109) * 21 / 50).rounded())))
  }
  private var smooth = false
  private var bold = true
  private var italic = false
  private var outlined = false
  enum LineStyle: Int, CaseIterable {
    case line, arrow, solid, hollow
    var name: String { ["直线", "箭头", "实心粗箭头", "空心箭头"][rawValue] }
    func draw(from a: CGPoint, to b: CGPoint, width: CGFloat) {
      let length = hypot(b.x - a.x, b.y - a.y)
      guard length > 0 else { return }
      NSGraphicsContext.saveGraphicsState()
      defer { NSGraphicsContext.restoreGraphicsState() }
      let t = NSAffineTransform()
      t.translateX(by: a.x, yBy: a.y)
      t.rotate(byRadians: atan2(b.y - a.y, b.x - a.x))
      t.concat()
      let path = NSBezierPath()
      path.lineJoinStyle = .round
      let head = min(length * 0.6, max(5, width * 4))
      if self == .line || self == .arrow {
        path.lineCapStyle = .round
        path.lineWidth = width
        path.move(to: .zero)
        path.line(to: CGPoint(x: self == .line ? length : length - head * 0.65, y: 0))
        path.stroke()
        if self == .line { return }
        path.removeAllPoints()
        path.move(to: CGPoint(x: length - head * 0.7, y: 0))
      } else {
        path.move(to: .zero)
        path.line(to: CGPoint(x: length - head * 0.82, y: head * 0.26))
      }
      let h = head * (self == .arrow ? 0.38 : 0.54)
      path.line(to: CGPoint(x: length - head, y: h))
      path.line(to: CGPoint(x: length, y: 0))
      path.line(to: CGPoint(x: length - head, y: -h))
      if self != .arrow { path.line(to: CGPoint(x: length - head * 0.82, y: -head * 0.26)) }
      path.close()
      path.lineWidth = max(0.85, width * 0.45)
      if self == .hollow { path.stroke() } else { path.fill() }
    }
  }
  private var lineStyle: LineStyle = .arrow
  private var lastArrow: LineStyle = .arrow
  private var textLevel: CGFloat = 4
  private var fontIndex = 0
  private lazy var fontNames = ["系统字体"] + NSFontManager.shared.availableFontFamilies
  private var textFont: NSFont {
    let size = textLevel * 3.5
    var font =
      fontIndex == 0
      ? NSFont.systemFont(ofSize: size)
      : NSFont(name: fontNames[fontIndex], size: size) ?? .systemFont(ofSize: size)
    if bold { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
    if italic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
    return font
  }
  // Only tool settings survive a new capture. No screen or mark data is kept here.
  struct Options {
    var ink: NSColor
    var widths: [Action: CGFloat]
    var area: Set<Action>
    var ellipse: Bool
    var style: LineStyle
    var lastArrow: LineStyle
    var mosaicSize: Int
    var blurSize: Int
    var smooth: Bool
    var textLevel: CGFloat
    var fontIndex: Int
    var bold: Bool
    var italic: Bool
    var outlined: Bool
  }
  var options: Options {
    Options(
      ink: ink, widths: widths, area: rectangleMode, ellipse: ellipse, style: lineStyle,
      lastArrow: lastArrow,
      mosaicSize: mosaicSize, blurSize: blurSize, smooth: smooth, textLevel: textLevel,
      fontIndex: fontIndex,
      bold: bold, italic: italic, outlined: outlined)
  }
  func apply(_ value: Options) {
    ink = value.ink
    widths = value.widths
    rectangleMode = value.area
    ellipse = value.ellipse
    lineStyle = value.style
    lastArrow = value.lastArrow
    mosaicSize = value.mosaicSize
    blurSize = value.blurSize
    smooth = value.smooth
    textLevel = value.textLevel
    fontIndex = value.fontIndex
    bold = value.bold
    italic = value.italic
    outlined = value.outlined
  }
  private var choice: Int?
  private weak var colorPanel: NSColorPanel?
  func closeColorPanel() {
    if let panel = colorPanel {
      if NSApp.modalWindow === panel { NSApp.abortModal() }
      panel.orderOut(nil)
    }
  }

  private var region = CGRect.zero
  private var tool: Action?
  private var ellipse = false
  private var field: TextInput?
  private var textAnchor = CGPoint.zero
  private var editingIndex: Int?
  private var drag: Drag?
  private enum Drag {
    case select(CGPoint)
    case move(CGPoint, CGRect)
    case resize(Int, CGRect)
    case draw, slider
    case moveInput(CGRect, CGPoint)
    case scaleInput(CGRect, CGPoint, CGFloat)
    case edit(Int, Mark, CGPoint, Int)
  }
  private struct Mark {
    let kind: Action
    var points: [CGPoint]
    var ink = NSColor.systemRed
    var width: CGFloat = 3
    var style: LineStyle = .arrow
    var oval = false
    var area = false

    var blockSize = 3
    var smooth = false
    var font = NSFont.systemFont(ofSize: 14)
    var outlined = false
    var text = ""
    var translationFill = NSColor.white
    var angle: CGFloat = 0
    var wrapWidth: CGFloat = .greatestFiniteMagnitude
    var editingBox: CGRect?
    var box: CGRect {
      if kind == .text {
        if let editingBox { return editingBox }
        let measured = ((text.hasSuffix("\n") ? text + "\u{200B}" : text) as NSString).boundingRect(
          with: CGSize(width: wrapWidth, height: CGFloat.greatestFiniteMagnitude),
          options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes)
        return CGRect(
          origin: points[0],
          size: CGSize(
            width: min(wrapWidth, ceil(measured.width) + 2), height: ceil(measured.height)))
      }
      return rect
    }
    var rotation: NSAffineTransform {
      let r = box
      let t = NSAffineTransform()
      t.translateX(by: r.midX, yBy: r.midY)
      t.rotate(byRadians: angle)
      t.translateX(by: -r.midX, yBy: -r.midY)
      return t
    }
    func rotate() { if angle != 0 { rotation.concat() } }
    func local(_ p: CGPoint) -> CGPoint {
      let r = box
      let x = p.x - r.midX
      let y = p.y - r.midY
      return CGPoint(
        x: r.midX + x * cos(angle) + y * sin(angle), y: r.midY + y * cos(angle) - x * sin(angle))
    }
    var knobs: [CGPoint] {
      let r = box
      if kind == .arrow { return points }
      if kind == .text {
        return [
          CGPoint(x: r.minX - 7, y: r.minY - 7), CGPoint(x: r.maxX + 7, y: r.minY - 7),
          CGPoint(x: r.maxX + 7, y: r.maxY + 7), CGPoint(x: r.minX - 7, y: r.maxY + 7),
          CGPoint(x: r.midX, y: r.maxY + 20),
        ]
      }
      guard kind == .shape || area else { return [] }
      return [
        CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
        CGPoint(x: r.maxX, y: r.midY),
        CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.midX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY),
        CGPoint(x: r.minX, y: r.midY), CGPoint(x: r.midX, y: r.maxY + 16),
      ]
    }
    var attributes: [NSAttributedString.Key: Any] {
      var a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
      if outlined {
        a[.strokeWidth] = -5
        a[.strokeColor] = NSColor.white
      }
      return a
    }
    var redactionPath: CGPath? {
      guard kind == .mosaic || kind == .pen || (kind == .shape && area) else { return nil }
      let path = kind == .shape && oval ? NSBezierPath(ovalIn: rect) : mask
      if angle != 0 { path.transform(using: rotation as AffineTransform) }
      return path.cgPath
    }
    var filterClip: NSBezierPath {
      let clip = mask
      if angle != 0 { clip.transform(using: rotation as AffineTransform) }
      return clip
    }
    var mask: NSBezierPath {
      if area && !rect.isEmpty { return NSBezierPath(rect: rect) }
      if area || points.allSatisfy({ $0 == points[0] }) {
        return NSBezierPath(
          ovalIn: CGRect(
            x: points[0].x - width / 2, y: points[0].y - width / 2, width: width, height: width))
      }
      let path = CGMutablePath()
      path.addLines(between: points)
      return NSBezierPath(
        cgPath: path.copy(
          strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1))
    }
    var rect: CGRect {
      let a = points[0]
      let b = points.last!
      return CGRect(
        x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
  }
  private var markRevision: UInt = 0
  private var marks: [Mark] = [] {
    didSet {
      markRevision &+= 1
      // Every edit invalidates in-flight OCR. Keep the independent display
      // layer when only a pen stroke, cover or other unrelated mark changes.
      if let layer = translationLayer, !Self.labels(in: marks).elementsEqual(layer.labels, by: {
        $0.points == $1.points && $0.ink === $1.ink && $0.translationFill === $1.translationFill
          && $0.text == $1.text
      }) { translationLayer = nil }
    }
  }
  private var history: [[Mark]] = []
  private var future: [[Mark]] = []
  private var selected: Int?
  private var draft: Mark?
  private var hover: Action? { didSet { if oldValue != hover { needsDisplay = true } } }
  override var needsPanelToBecomeKey: Bool { true }
  // Let the text view keep its input session while the canvas handles a drag.
  override var acceptsFirstResponder: Bool { field == nil }
  var canSwitchDisplays: Bool {
    region.isEmpty && drag == nil && field == nil && scrollLookup == nil &&
      !toolsOpen && inspector == nil && CaptureOCRView.current(in: self) == nil
  }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(
      NSTrackingArea(
        rect: bounds,
        options: [
          .activeAlways, .mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .inVisibleRect,
        ],
        owner: self, userInfo: nil))
  }
  private var handles: [CGPoint] {
    return handles(for: region)
  }
  private func handles(for r: CGRect) -> [CGPoint] {
    return [
      (r.minX, r.minY), (r.midX, r.minY), (r.maxX, r.minY), (r.maxX, r.midY),
      (r.maxX, r.maxY), (r.midX, r.maxY), (r.minX, r.maxY), (r.minX, r.midY),
    ].map { CGPoint(x: $0.0, y: $0.1) }
  }
  private func handle(at p: CGPoint) -> Int? {
    guard replayImage == nil, !region.isEmpty else { return nil }
    return handles.firstIndex { hypot($0.x - p.x, $0.y - p.y) <= 8 }
  }
  private var buttonWidth: CGFloat {
    // Reserve the tools disclosure and both group separators on narrow screens.
    let available = bounds.width - toolsWidth - 10
    return min(32, max(1, floor(available / CGFloat(buttons.count - 1))))
  }
  private var bar: CGRect {
    guard !region.isEmpty else { return .zero }
    if let drag { guard case .slider = drag else { return .zero } }
    let width = CGFloat(buttons.count - 1) * buttonWidth + 10 + toolsWidth
    let y: CGFloat
    if region.minY >= 45 {
      y = region.minY - 40
    } else if region.maxY + 80 <= bounds.height {
      y = region.maxY + 9
    } else {
      y = region.minY + 7
    }
    return CGRect(
      x: max(0, min(bounds.width - width, region.maxX - width)), y: y, width: width, height: 32)
  }
  private var toolsFrame: CGRect {
    let anchor = bar
    let below = anchor.minY - 12, above = bounds.maxY - anchor.maxY - 12
    let count = CGFloat(tools.count)
    let rowHeight = min(30, max(1, floor((max(below, above) - 10) / count)))
    let h = rowHeight * count + 10, w = min(202, bounds.width - 12)
    // Prefer the side away from the selection, keeping the main toolbar clickable.
    let down = below >= h && (anchor.minY < region.minY || above < h)
    return CGRect(x: max(6, min(bounds.maxX - w - 6, anchor.minX)),
                  y: down ? anchor.minY - h - 6 : anchor.maxY + 6, width: w, height: h)
  }
  func button(_ action: Action) -> CGRect {
    guard !bar.isEmpty else { return .zero }
    if action == .tools {
      return CGRect(x: bar.minX, y: bar.minY, width: toolsWidth, height: 32)
    }
    if let i = tools.firstIndex(of: action) {
      guard toolsOpen else { return .zero }
      let frame = toolsFrame.insetBy(dx: 5, dy: 5)
      let height = frame.height / CGFloat(tools.count)
      return CGRect(x: frame.minX, y: frame.maxY - CGFloat(i + 1) * height,
                    width: frame.width, height: height)
    }
    guard let i = buttons.firstIndex(of: action) else { return .zero }
    let gap: CGFloat = i >= Self.commonButtons.count ? 10 : action == .undo ? 5 : 0
    let offset = CGFloat(i - 1) * buttonWidth + gap
    return CGRect(
      x: bar.minX + toolsWidth + offset,
      y: bar.minY, width: buttonWidth,
      height: 32)
  }
  private func action(at p: CGPoint) -> Action? {
    if toolsOpen, toolsFrame.contains(p) { return tools.first { button($0).contains(p) } }
    guard bar.contains(p) else { return nil }
    return buttons.first { button($0).contains(p) }
  }
  private func enabled(_ a: Action) -> Bool {
    switch a {
    case .undo: return !history.isEmpty
    case .redo: return !future.isEmpty
    case .translate: return translationAvailable
    case .scroll: return !editingPin && replayImage == nil && marks.isEmpty
    default: return true
    }
  }

  override func draw(_ dirtyRect: NSRect) {
    if longCapture {
      NSColor.underPageBackgroundColor.setFill()
      bounds.fill()
      if inspector != nil { return }
    } else if !editingPin {
      source.draw(in: bounds)
    }
    drawCapturedPointer()
    let mask = NSBezierPath(rect: bounds)
    defer { drawLoupe() }
    let highlight = region.isEmpty && drag == nil ? hoveredWindow : .zero
    mask.appendRect(highlight.isEmpty ? region : highlight)
    mask.windingRule = .evenOdd
    NSColor.black.withAlphaComponent(0.55).setFill()
    if !editingPin && !longCapture { mask.fill() }
    // A hover candidate cannot be resized or exported until it is selected.
    if !highlight.isEmpty {
      accent.setStroke()
      let outline = NSBezierPath(rect: highlight.insetBy(dx: 0.5, dy: 0.5))
      outline.lineWidth = 1
      outline.stroke()
    }
    if !longCapture && pixels != nil && drag == nil && !toolsOpen
      && !region.intersects(helpFrame) && !bar.intersects(helpFrame)
    {
      drawHelp()
    }
    defer { drawStatus() }
    guard !region.isEmpty else { return }
    if previewTask != nil {
      NSColor.underPageBackgroundColor.setFill()
      region.fill()
      drawSymbol("hourglass", x: region.midX, y: region.midY, color: .secondaryLabelColor)
    } else {
      (longPreview ?? replayImage)?.draw(in: region)
      drawMarks(preview: longPreview)
    }
    showHandles()
    drawSelection(region)
    if let vertex, !toolsOpen, CaptureOCRView.current(in: self) == nil {
      if region.contains(pointer) && draft == nil {
        ink.withAlphaComponent(0.65).set()
        lineStyle.draw(from: vertex, to: pointer, width: thickness)
      }
      accent.setFill()
      NSBezierPath(ovalIn: CGRect(x: vertex.x - 3, y: vertex.y - 3, width: 6, height: 6)).fill()
    }
    if !bar.isEmpty {
      drawBar()
      drawPalette()
      if toolsOpen { drawTools() }
    }
  }
  private func drawStatus() {
    // Keyboard navigation has no pointer tooltip. Keep the AI disclosure on hover as well.
    let hint = toolsOpen ? (focusedTool ?? (hover == .translate ? .translate : nil)) : nil
    let status = hint?.title ?? message
    if !status.isEmpty {
      let t = NSAttributedString(
        string: status,
        attributes: [
          .foregroundColor: NSColor.labelColor,
          .font: NSFont.systemFont(ofSize: 13, weight: .medium),
        ])
      var text = CGRect(x: bounds.midX - t.size().width / 2, y: bounds.maxY - 50,
                        width: t.size().width, height: t.size().height)
      if hint != nil && text.insetBy(dx: -12, dy: -7).intersects(bar.union(toolsFrame)) {
        text.origin.y = bounds.minY + 24
      }
      IslandGlass.drawSurface(text.insetBy(dx: -12, dy: -7))
      t.draw(at: IslandGlass.pixelAligned(text.origin))
    }
  }

  private func drawSelection(_ selection: CGRect) {
    accent.setStroke()
    let border = NSBezierPath(rect: selection)
    border.lineWidth = 2
    border.stroke()
    for p in replayImage == nil ? handles(for: selection) : [] {
      let dot = NSBezierPath(ovalIn: CGRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9))
      accent.setFill()
      dot.fill()
      NSColor.white.setStroke()
      dot.stroke()
    }
    if !editingPin {
      var dimensions = "\(Int(selection.width)) × \(Int(selection.height)) pt"
      if longCapture, let longPixelSize {
        dimensions = "\(longPixelSize.width) × \(longPixelSize.height) px"
      }
      let label = NSAttributedString(
        string: dimensions,
        attributes: [
          .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
          .foregroundColor: NSColor.labelColor,
        ])
      let w = ceil(label.size().width) + 12
      let above =
        selection.maxY + 31 <= bounds.height && (bar.isEmpty || bar.minY <= selection.minY)
      let tagY =
        above
        ? selection.maxY + 5 : (selection.height >= 36 ? selection.maxY - 30 : selection.minY - 70)
      let tag = CGRect(x: min(selection.minX, bounds.width - w - 3), y: tagY, width: w, height: 26)
      IslandGlass.drawSurface(tag)
      label.draw(at: IslandGlass.pixelAligned(CGPoint(x: tag.minX + 6, y: tag.midY - label.size().height / 2)))
    }
  }
  // Use identical hit rectangles for pointer tracking, tooltips and keyboard editing.
  // Inset only the visual states, so the full target remains clickable.
  private func highlightCell(_ rect: CGRect, active: Bool) {
    (active ? ButtonTheme.current.nsColor : NSColor.labelColor.withAlphaComponent(0.09)).setFill()
    NSBezierPath(roundedRect: rect.insetBy(dx: 2, dy: 2), xRadius: 7, yRadius: 7).fill()
  }

  private func drawBar() {
    IslandGlass.drawSurface(bar.insetBy(dx: -2, dy: -1), shadowed: true)
    let primary: Action = editingPin || pinOnReturn ? .pin : .copy
    let secondaryTool = tool.flatMap { tools.contains($0) ? $0 : nil }
    for a in buttons {
      let r = button(a)
      if a == .undo || a == (editingPin ? .save : .cancel) || a == .shape {
        NSColor.separatorColor.setFill()
        let x = a == .shape ? r.minX : r.minX - 2.5
        CGRect(x: x - 0.5, y: r.midY - 8, width: 1, height: 16).fill()
      }
      let active = a == .tools ? toolsOpen || secondaryTool != nil : !toolsOpen && a == tool
      if active || (a == hover && enabled(a)) { highlightCell(r, active: active) }
      let color: NSColor = active ? ButtonTheme.current.selectedInk : !enabled(a) ? .disabledControlTextColor
        : a == primary ? ButtonTheme.current.nsColor : .labelColor
      if a == .text {
        // The localized textformat symbol can expand into a two-character word.
        let glyph = NSAttributedString(string: "T", attributes: [
          .font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: color,
        ])
        glyph.draw(at: IslandGlass.pixelAligned(CGPoint(x: r.midX - glyph.size().width / 2, y: r.midY - glyph.size().height / 2)))
        continue
      }
      if a == .tools {
        if let secondaryTool {
          drawSymbol(secondaryTool.symbol, x: r.midX - 6, y: r.midY, color: color)
        } else {
          let title = NSAttributedString(string: "更多", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: color,
          ])
          title.draw(at: IslandGlass.pixelAligned(CGPoint(
            x: r.midX - 6 - title.size().width / 2, y: r.midY - title.size().height / 2)))
        }
        drawSymbol(toolsOpen ? "chevron.up" : "chevron.down", x: r.midX + 14, y: r.midY,
                   color: color, size: 8)
      } else {
        drawSymbol(editingPin && a == .pin ? "checkmark" : a.symbol, x: r.midX, y: r.midY, color: color)
      }
    }
  }

  private func drawSymbol(_ name: String, x: CGFloat, y: CGFloat, color: NSColor, size: CGFloat = 15) {
    guard let icon = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return }
    let config = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
      .applying(.init(paletteColors: [color]))
    let glyph = icon.withSymbolConfiguration(config) ?? icon
    glyph.draw(at: IslandGlass.pixelAligned(CGPoint(x: x - glyph.size.width / 2, y: y - glyph.size.height / 2)),
               from: .zero, operation: .sourceOver, fraction: 1)
  }

  private func drawTools() {
    // The menu can overlap the selected page. Keep the icons legible on busy captures.
    NSColor.windowBackgroundColor.setFill()
    NSBezierPath(roundedRect: toolsFrame, xRadius: 12, yRadius: 12).fill()
    IslandGlass.drawSurface(toolsFrame, shadowed: true)
    for action in tools {
      let r = button(action)
      let available = enabled(action)
      if action == .pen || action == .scroll {
        NSColor.separatorColor.setFill()
        CGRect(x: r.minX + 8, y: r.maxY, width: r.width - 16, height: 1).fill()
      }
      if available && (focusedTool ?? hover) == action { highlightCell(r, active: false) }
      let ink: NSColor = !available ? .disabledControlTextColor : action == tool ? accent : .labelColor
      drawSymbol(action.symbol, x: r.minX + 17, y: r.midY, color: ink, size: 13)
      let (name, hint): (String, String) = switch action {
      case .ocr: ("识别文字", "⇧⌘O")
      case .translate: ("AI 翻译", available ? "发送文字给 AI" : "AI 未连接")
      case .scroll: ("截长屏", "L")
      case .redo: ("重做", "⇧⌘Z")
      default: (action.title, action == tool ? "✓" : "")
      }
      let label = NSAttributedString(string: name, attributes: [
        .font: NSFont.systemFont(ofSize: 13), .foregroundColor: ink,
      ])
      label.draw(at: IslandGlass.pixelAligned(CGPoint(x: r.minX + 34, y: r.midY - label.size().height / 2)))
      let detail = NSAttributedString(string: hint, attributes: [
        .font: NSFont.systemFont(ofSize: 12), .foregroundColor: available ? NSColor.secondaryLabelColor : ink,
      ])
      detail.draw(at: IslandGlass.pixelAligned(CGPoint(
        x: r.maxX - detail.size().width - 10, y: r.midY - detail.size().height / 2)))
    }
  }

  private func drawMarks(preview: NSImage? = nil) {
    let visible = marks + (draft.map { [$0] } ?? [])
    if preview != nil, !blurTasks.isEmpty || !blurPreviews.isEmpty {
      // Sliding the strength must not retain one image per visited value.
      let active = Set(visible.lazy.filter { $0.kind == .mosaic && $0.smooth }.map(\.blockSize))
      for key in blurTasks.keys where !active.contains(key) {
        blurTasks.removeValue(forKey: key)?.cancel()
      }
      blurPreviews = blurPreviews.filter { active.contains($0.key) }
    }
    // Keep one contiguous group in its original paint order. A later cover or
    // eraser must still draw above the labels, including during a live drag.
    if let preview, visible.count >= 16 {
      let labels = Self.labels(in: visible)
      if labels.count >= 16, let context = NSGraphicsContext.current?.cgContext,
        let (layer, frame) = previewLabels(labels) {
        drawMarks(visible[..<labels.startIndex], skipping: editingIndex, preview: preview)
        context.draw(layer, in: frame)
        drawMarks(visible[labels.endIndex...], skipping: editingIndex, preview: preview)
        return
      }
    }
    drawMarks(visible[...], skipping: editingIndex, preview: preview)
  }

  private static func labels(in marks: [Mark]) -> ArraySlice<Mark> {
    guard let first = marks.firstIndex(where: { $0.kind == .translate }) else { return [] }
    return marks[first...].prefix { $0.kind == .translate }
  }

  // A long page can contain hundreds of translated lines. Rasterize those
  // labels once at display scale. Export and OCR always use the vector marks.
  private func previewLabels(_ labels: ArraySlice<Mark>) -> (CGImage, CGRect)? {
    let frame = backingAlignedRect(region, options: .alignAllEdgesOutward)
    let size = convertToBacking(frame).size
    let width = Int(size.width.rounded()), height = Int(size.height.rounded())
    if let layer = translationLayer, layer.frame == frame,
      layer.image.width == width, layer.image.height == height {
      return (layer.image, frame)
    }
    // Limit the extra layer to 16 MiB, falling back to direct drawing.
    guard width > 0, height > 0, width <= 4_194_304 / height,
      let surface = CGContext(data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    surface.scaleBy(x: CGFloat(width) / frame.width, y: CGFloat(height) / frame.height)
    surface.translateBy(x: -frame.minX, y: -frame.minY)
    surface.clear(frame)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: surface, flipped: false)
    drawMarks(labels)
    NSGraphicsContext.restoreGraphicsState()
    guard let image = surface.makeImage() else { return nil }
    translationLayer = TranslationLayer(image: image, frame: frame, labels: Array(labels))
    return (image, frame)
  }

  private func drawMarks(
    _ snapshot: ArraySlice<Mark>, skipping editingIndex: Int? = nil, preview: NSImage? = nil
  ) {
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    region.clip()
    for index in snapshot.indices where index != editingIndex {
      let mark = snapshot[index]
      let path = NSBezierPath()
      path.lineWidth = mark.width
      path.lineJoinStyle = .round
      path.lineCapStyle = .round
      let a = mark.points[0]
      let b = mark.points.last!
      mark.ink.set()
      switch mark.kind {
      case .translate:
        let r = mark.rect
        mark.translationFill.setFill()
        r.fill()
        let text = mark.text as NSString
        let measured = text.size(withAttributes: [.font: Self.translationFont])
        let layout = Self.translationLayout(measured, in: r.size)
        guard layout.scale > 0, let context = NSGraphicsContext.current?.cgContext else { continue }
        context.saveGState()
        context.clip(to: r)
        context.translateBy(x: r.minX, y: r.midY - layout.height * layout.scale / 2)
        context.scaleBy(x: layout.scale, y: layout.scale)
        text.draw(at: .zero, withAttributes: [.font: layout.font, .foregroundColor: mark.ink])
        context.restoreGState()
      case .shape:
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        mark.rotate()
        if mark.oval { path.appendOval(in: mark.rect) } else { path.appendRect(mark.rect) }
        if mark.area {
          path.fill()
        } else {
          path.stroke()
        }
        continue
      case .pen, .marker:
        if mark.kind == .marker {
          mark.ink.withAlphaComponent(0.48).setStroke()
          if mark.area {
            mark.ink.withAlphaComponent(0.48).setFill()
            let area = NSBezierPath(rect: mark.rect)
            area.transform(using: mark.rotation as AffineTransform)
            area.fill()
            continue
          }
          path.lineWidth = mark.width
        }
        path.move(to: a)
        for p in mark.points { path.line(to: p) }
      case .arrow:
        mark.style.draw(from: a, to: b, width: mark.width)
        continue
      case .text:
        NSGraphicsContext.saveGraphicsState()
        mark.rotate()
        (mark.text as NSString).draw(
          with: mark.box, options: [.usesLineFragmentOrigin, .usesFontLeading],
          attributes: mark.attributes)
        NSGraphicsContext.restoreGraphicsState()
      case .eraser, .mosaic:
        let clip = mark.filterClip
        let rect = clip.bounds.intersection(region)
        guard !rect.isEmpty, !rect.isNull else { continue }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        clip.addClip()
        // Only the screen draw supplies a thumbnail. Use the same source
        // and coordinate system as its background for all replay tools.
        let replay = preview ?? replayImage
        if mark.kind == .eraser {
          if let replay {
            replay.draw(in: region)
          } else {
            source.draw(in: bounds)
            drawCapturedPointer()
          }
          continue
        }
        if mark.smooth, let preview {
          if let blurred = previewBlur(preview, blockSize: mark.blockSize) {
            blurred.draw(in: region)
            continue
          }
          // The export fallback also protects the area while its preview
          // is loading, and permanently if CI cannot render this strength.
        } else if mark.smooth {
          let original = replayImage ?? source
          let frame = replayImage == nil ? bounds : region
          if let image = original.cgImage(forProposedRect: nil, context: nil, hints: nil),
            let blurred = Self.blur(image, in: frame, rect: rect, blockSize: mark.blockSize) {
            NSImage(cgImage: blurred, size: rect.size).draw(in: rect)
            continue
          }
        }
        let tiny = Self.pixelated(replay ?? source, in: replay == nil ? nil : region,
                                  rect: rect, blockSize: mark.blockSize)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.imageInterpolation = mark.smooth ? .high : .none
        tiny.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()
      default: break
      }
      path.stroke()
    }
  }

  var copyBoard: NSPasteboard = .general
  private(set) var copyGeneration: Int?
  private func export(_ action: CaptureEditor.Destination) {
    copyGeneration = action == .copy ? copyBoard.changeCount : nil
    guard let image = renderedSelection() else { return }
    complete?(.finish(image, action))
  }
  private func renderedSelection() -> NSImage? {
    // A second mouse button can request a pin before the first is released.
    // Only completed marks have matching pixels and OCR exclusions.
    guard drag == nil, draft == nil else { return nil }
    commitText()
    guard !region.isEmpty, !rejectBlocked(region) else { return nil }
    if let replayImage, marks.isEmpty { return replayImage }
    let scale = window?.backingScaleFactor ?? 1
    let reps = replayImage?.representations ?? []
    let rep = reps.max { $0.pixelsWide < $1.pixelsWide }
    let raster = reps.count == 1 ? longPixelSize : nil
    let pixelWidth = raster?.width ?? rep?.pixelsWide ?? 0
    let pixelHeight = raster?.height ?? rep?.pixelsHigh ?? 0
    let width = max(1, pixelWidth > 0 ? pixelWidth : Int(region.width * scale))
    let height = max(1, pixelHeight > 0 ? pixelHeight : Int(region.height * scale))
    guard
      let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: width,
        pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: bitmap)
    else {
      NSSound.beep()
      return nil
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(width) / region.width, y: CGFloat(height) / region.height)
    context.cgContext.translateBy(x: -region.minX, y: -region.minY)
    if let replayImage { replayImage.draw(in: region) } else { source.draw(in: bounds) }
    drawCapturedPointer()
    drawMarks()
    NSGraphicsContext.restoreGraphicsState()
    bitmap.size = replayImage?.size ?? region.size
    let image = NSImage(size: bitmap.size)
    image.addRepresentation(bitmap)
    if let replayImage, Self.longRasters.contains(replayImage) { Self.longRasters.add(image) }
    CaptureRedactions(paths: marks.compactMap(\.redactionPath), in: region,
                      inheriting: .of(replayImage)).attach(to: image)
    return image
  }

  func clearSelection() {
    CaptureOCRView.current(in: self)?.dismiss()
    if toolsOpen { toolsOpen = false }
    cancelScrollLookup()
    windowPick = nil
    endInspection()
    clearMessage()
    vertex = nil
    replayIndex = -1
    editingIndex = nil
    field?.removeFromSuperview()
    field = nil
    selected = nil
    marks = []
    history = []
    future = []
    draft = nil
    drag = nil
    tool = nil
    region = .zero
    removeAllToolTips()
    needsDisplay = true
  }
  private func checkpoint() {
    history.append(marks)
    future = []
  }
  private func performAction(_ a: Action, modifiers: NSEvent.ModifierFlags = []) {
    commitText()
    guard enabled(a) else { return }
    // Temporary tools leave the active drawing mode and its selection intact.
    if a == .tools {
      toolsOpen.toggle()
      return
    }
    if a == .ocr || a == .translate {
      recognizeSelection(translate: a == .translate)
      return
    }
    vertex = nil
    selected = nil
    switch a {
    case .scroll:
      beginScroll(exact: modifiers.contains(.option))
      refreshTips()
    case .cancel: complete?(.cancel)
    case .shelf: export(.shelf)
    case .pin: export(.pin)
    case .save: export(.save)
    case .copy: export(.copy)
    case .undo:
      future.append(marks)
      marks = history.removeLast()
      restoreTextOptions()
    case .redo:
      history.append(marks)
      marks = future.removeLast()
      restoreTextOptions()
    default:
      tool = tool == a ? nil : a
      refreshTips()
    }
    needsDisplay = true
  }
  private func restoreTextOptions() {
    if tool == .text, let m = marks.last, m.kind == .text {
      selected = marks.count - 1
      syncOptions(m)
    }
  }
  private func syncOptions(_ m: Mark) {
    if m.kind == .text {
      textLevel = m.font.pointSize / 3.5
      bold = NSFontManager.shared.traits(of: m.font).contains(.boldFontMask)
      italic = NSFontManager.shared.traits(of: m.font).contains(.italicFontMask)
      fontIndex = fontNames.firstIndex(of: m.font.familyName ?? "") ?? 0
      outlined = m.outlined
    }
    if m.kind == .mosaic {
      smooth = m.smooth
      blockSize = m.blockSize
    }
    if m.kind == .shape { ellipse = m.oval }
    if [.shape, .marker, .mosaic, .eraser].contains(m.kind) {
      if m.area { rectangleMode.insert(m.kind) } else { rectangleMode.remove(m.kind) }
    }
    if m.kind == .arrow {
      lineStyle = m.style
      if lineStyle != .line { lastArrow = lineStyle }
    }
    if m.kind != .mosaic && m.kind != .eraser { ink = m.ink }
    thickness = m.width
  }
  // Keep AppKit's marked text, selection and undo handling in the inline editor.
  private final class TextInput: NSTextView {
    // During composition the input method asks for the first marked glyph.
    // Anchor its panel to the trailing caret without changing the rendered text.
    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?)
      -> NSRect
    {
      // Some IMEs re-query the whole composition as more letters arrive.
      guard hasMarkedText(), range.location == markedRange().location, range.length > 0,
        range.location < (string as NSString).length
      else {
        return super.firstRect(forCharacterRange: range, actualRange: actualRange)
      }
      let first = (string as NSString).rangeOfComposedCharacterSequence(at: range.location)
      let rect = super.firstRect(forCharacterRange: first, actualRange: actualRange)
      guard rect.width > 0, let canvas = superview as? CaptureCanvas, let window,
        let layout = layoutManager, let container = textContainer
      else { return rect }
      // Match the annotation toolbar's nominal em and line spacing. For very
      // large or small sizes stay close to the actual TextKit line fragment.
      let face = canvas.textFont
      let em = canvas.textLevel * 3 + 3
      let advance = rect.width * em / face.pointSize
      let lineHeight = ceil(em * 1.2)
      let screenFrame = window.convertToScreen(convert(bounds, to: nil))
      var line = 0
      let glyph = layout.glyphIndexForCharacter(at: range.location)
      layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) {
        _, _, _, span, stop in
        if NSLocationInRange(glyph, span) { stop.pointee = true } else { line += 1 }
      }
      let bottom = screenFrame.maxY - CGFloat(line + 1) * lineHeight - 2
      // A centered zoom can put the frame on a half point. Snap the origin
      // separately so fractional glyph advances don't change the rounding.
      var offset = floor(rect.minX - screenFrame.minX) + advance.rounded()
      // TextKit inserts spacing at the Han/Latin boundary. Measure the committed
      // Han run and the initial Pinyin glyph together at the toolbar's nominal size.
      var span = NSRange()
      let fragment = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: &span)
      let start = layout.characterIndexForGlyph(at: span.location)
      if start < range.location {
        let prefix = (string as NSString).substring(
          with: NSRange(location: start, length: range.location - start))
        if prefix.unicodeScalars.allSatisfy({ $0.properties.isIdeographic }) {
          let nominal = NSFontManager.shared.convert(face, toSize: em)
          let width = (prefix as NSString).size(withAttributes: [.font: nominal]).width
          offset = floor(fragment.minX + width + advance)
        }
      }
      let x = screenFrame.minX.rounded() + offset
      let y = min(rect.minY, max(rect.minY - rect.height / 3, bottom))
      return CGRect(x: x, y: y, width: 0, height: lineHeight)
    }
    // The IME updates its marked range before sending textDidChange on commit.
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
      super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
      (superview as? CaptureCanvas)?.layoutInput()
    }
    override func insertText(_ string: Any, replacementRange: NSRange) {
      let committing = hasMarkedText()
      super.insertText(string, replacementRange: replacementRange)
      // An IME can restore the typing attributes cached before a mid-composition resize.
      if committing && !hasMarkedText() { (superview as? CaptureCanvas)?.styleInput() }
    }
    private let inputUndo = UndoManager()
    override var undoManager: UndoManager? { inputUndo }
    override var needsPanelToBecomeKey: Bool { true }
    private func editCommand(_ event: NSEvent) -> Bool {
      guard !hasMarkedText() else { return false }
      let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
      let key = event.charactersIgnoringModifiers?.lowercased()
      if key == "z" && (mods == .command || mods == [.command, .shift]) {
        breakUndoCoalescing()
        if mods.contains(.shift) { inputUndo.redo() } else { inputUndo.undo() }
        return true
      }
      guard mods == .command else { return false }
      switch key {
      case "a": selectAll(nil)
      case "c": copy(nil)
      case "x": cut(nil)
      case "v": pasteAsPlainText(nil)
      default: return false
      }
      return true
    }
    override func cancelOperation(_ sender: Any?) {
      if hasMarkedText() {
        super.cancelOperation(sender)
        return
      }
      (superview as? CaptureCanvas)?.endInput()
    }
    override func keyDown(with event: NSEvent) {
      if editCommand(event) { return }
      if event.keyCode == 53 && !hasMarkedText() {
        cancelOperation(nil)
        return
      }
      super.keyDown(with: event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      editCommand(event) || super.performKeyEquivalent(with: event)
    }
    override func scrollWheel(with event: NSEvent) { superview?.scrollWheel(with: event) }
    override func rightMouseDown(with event: NSEvent) { superview?.rightMouseDown(with: event) }
  }
  private func endInput() {
    commitText()
    selected = nil
    needsDisplay = true
  }
  private func commitText() {
    guard let input = field else { return }
    if input.hasMarkedText() { input.unmarkText() }
    let index = editingIndex
    let text = input.string
    field = nil
    editingIndex = nil
    input.delegate = nil
    window?.makeFirstResponder(self)
    input.removeFromSuperview()
    if !text.isEmpty {
      var mark = Mark(
        kind: .text, points: [input.frame.origin], ink: ink, font: input.font ?? textFont,
        outlined: outlined, text: text)
      mark.wrapWidth = max(1, region.maxX - input.frame.minX)
      if let index {
        let old = marks[index]
        mark.angle = old.angle
        if old.points != mark.points || old.text != text || old.font != mark.font || old.ink != ink
          || old.outlined != outlined
        {
          checkpoint()
          marks[index] = mark
        }
        selected = index
      } else {
        checkpoint()
        marks.append(mark)
        selected = marks.count - 1
      }
    } else if let index {
      checkpoint()
      marks.remove(at: index)
      selected = nil
    }
    needsDisplay = true
  }
  private func insertText(at p: CGPoint, replacing index: Int? = nil) {
    if window is EditorPanel, !NSApp.isActive {
      NSApp.activate(ignoringOtherApps: true)
      window?.makeKey()
    }
    let input = TextInput(frame: CGRect(x: 0, y: 0, width: 10, height: 20))
    input.isRichText = false
    input.importsGraphics = false
    input.drawsBackground = false
    input.focusRingType = .none
    input.allowsUndo = true
    input.isAutomaticQuoteSubstitutionEnabled = false
    input.isAutomaticDashSubstitutionEnabled = false
    input.isAutomaticTextReplacementEnabled = false
    input.isContinuousSpellCheckingEnabled = false
    input.isAutomaticSpellingCorrectionEnabled = false
    input.isVerticallyResizable = false
    input.isHorizontallyResizable = false
    input.textContainerInset = .zero
    input.textContainer?.lineFragmentPadding = 0
    input.textContainer?.widthTracksTextView = false
    input.textContainer?.heightTracksTextView = false
    input.setAccessibilityLabel("标注文字")
    selected = nil
    editingIndex = index
    if let index {
      let old = marks[index]
      syncOptions(old)
      input.string = old.text
      textAnchor = CGPoint(x: old.box.minX, y: old.box.maxY)
    } else {
      textAnchor = CGPoint(
        x: min(p.x, region.maxX - 2), y: min(region.maxY, p.y + ceil(textFont.pointSize * 0.65)))
    }
    field = input
    addSubview(input)
    styleInput()
    input.delegate = self
    window?.makeFirstResponder(input)
    input.setSelectedRange(NSRange(location: (input.string as NSString).length, length: 0))
  }
  private func styleInput(center: CGPoint? = nil) {
    guard let input = field else { return }
    let mark = Mark(kind: .text, points: [.zero], ink: ink, font: textFont, outlined: outlined)
    if input.hasMarkedText() {
      // Keep the IME's selection and composition attributes while resizing.
      input.textStorage?.addAttributes(
        mark.attributes, range: NSRange(location: 0, length: input.textStorage?.length ?? 0))
      input.typingAttributes = mark.attributes
      layoutInput(center: center)
      return
    }
    input.font = mark.font
    input.textColor = ink
    input.insertionPointColor = NSColor(white: 0.12, alpha: 1)
    input.textStorage?.setAttributes(
      mark.attributes, range: NSRange(location: 0, length: (input.string as NSString).length))
    input.typingAttributes = mark.attributes
    window?.makeFirstResponder(input)
    layoutInput(center: center)
  }
  func textDidChange(_ notification: Notification) { layoutInput() }
  private func layoutInput(center: CGPoint? = nil) {
    guard let input = field, let layout = input.layoutManager, let container = input.textContainer
    else { return }
    let available = max(1, region.width)
    // A newline can occupy the full line fragment in TextKit. Measure as for export.
    let preview = Mark(
      kind: .text, points: [.zero], ink: ink, font: input.font ?? textFont,
      outlined: outlined, text: input.string, wrapWidth: available)
    let w = max(2, preview.box.width)
    container.containerSize = CGSize(width: w, height: CGFloat.greatestFiniteMagnitude)
    layout.ensureLayout(for: container)
    let used = layout.usedRect(for: container)
    let h = min(
      region.height,
      max(
        ceil(layout.defaultLineHeight(for: input.font ?? textFont)),
        ceil(max(used.maxY, layout.extraLineFragmentRect.maxY))))
    if let center {
      textAnchor = CGPoint(
        x: max(region.minX, center.x - w / 2), y: min(region.maxY, center.y + h / 2))
    }
    input.frame = CGRect(
      x: min(textAnchor.x, region.maxX - w), y: max(region.minY, textAnchor.y - h), width: w,
      height: h)
    input.inputContext?.invalidateCharacterCoordinates()
    input.needsDisplay = true
    needsDisplay = true
  }
  private func isOCRShortcut(_ event: NSEvent) -> Bool {
    event.modifierFlags.intersection([.shift, .command, .control, .option]) == [.command, .shift]
      && event.charactersIgnoringModifiers?.lowercased() == "o"
  }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if let ocr = CaptureOCRView.current(in: self) { return ocr.handleKey(event) }
    guard field == nil, event.modifierFlags.contains(.command),
      ["a", "z", "c", "s", "t"].contains(event.charactersIgnoringModifiers?.lowercased() ?? "")
        || (123...126).contains(event.keyCode) || isOCRShortcut(event)
    else {
      return super.performKeyEquivalent(with: event)
    }
    keyDown(with: event)
    return true
  }
  @discardableResult
  func cancelScreenshotFromEscape(_ event: NSEvent) -> Bool {
    guard event.keyCode == 53, !editingPin, let complete else { return false }
    // The IME alone owns Escape during marked-text composition.
    if field?.hasMarkedText() == true
      || (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true { return false }
    guard !event.isARepeat else { return true }
    cancelScrollLookup()
    CaptureOCRView.current(in: self)?.dismiss()
    toolsOpen = false
    closeColorPanel()
    endInspection()
    complete(.cancel)
    return true
  }

  override func keyDown(with event: NSEvent) {
    if cancelScreenshotFromEscape(event) { return }
    if event.keyCode == 53 && !editingPin &&
      (field?.hasMarkedText() == true
       || (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true) { return }
    if let ocr = CaptureOCRView.current(in: self) { ocr.handleKey(event); return }
    if inspector != nil {
      let command = event.modifierFlags.contains(.command)
      if command {
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": export(.copy)
        case "s": export(event.modifierFlags.contains(.shift) ? .quickSave : .save)
        case "t": export(.pin)
        default:
          if [36, 76].contains(event.keyCode) { export(.shelf) }
        }
      } else if [53, 49, 36].contains(event.keyCode) {
        toggleInspection()
      } else if let inspector, [123, 124, 125, 126].contains(event.keyCode) {
        let clip = inspector.contentView
        let origin = clip.bounds.origin
        let x = event.keyCode == 123 ? -48 : event.keyCode == 124 ? 48 : 0
        let y = event.keyCode == 125 ? -48 : event.keyCode == 126 ? 48 : 0
        clip.scroll(to: clip.constrainBoundsRect(CGRect(origin: CGPoint(x: origin.x + CGFloat(x),
          y: origin.y + CGFloat(y)), size: clip.bounds.size)).origin)
        inspector.reflectScrolledClipView(clip)
      }
      return
    }
    let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if event.isARepeat && [36, 76].contains(event.keyCode) { return }
    if toolsOpen {
      switch event.keyCode {
      case 53: toolsOpen = false; return
      case 123, 124, 125, 126:
        hover = nil
        let choices = tools.filter(enabled)
        let down = event.keyCode == 124 || event.keyCode == 125
        let start = focusedTool.flatMap { choices.firstIndex(of: $0) } ?? (down ? -1 : 0)
        focusedTool = choices[(start + (down ? 1 : -1) + choices.count) % choices.count]
        return
      case 36, 76:
        // Hover alone must never turn Return or ⌘Return into an AI request.
        let action = focusedTool
        toolsOpen = false
        if modifiers.isEmpty || (modifiers == .option && action == .scroll) {
          if let action { performAction(action, modifiers: modifiers) }
          return
        }
        if modifiers != .command { return }
      default: toolsOpen = false
      }
    }
    if field == nil && isOCRShortcut(event) {
      if !event.isARepeat && drag == nil && !region.isEmpty { performAction(.ocr) }
      return
    }
    cancelScrollLookup()
    clearMessage()
    if event.keyCode == 37
      && event.modifierFlags.intersection([.control, .option, .command, .shift]).isEmpty
      && !editingPin && replayImage == nil && field == nil
    {
      guard !event.isARepeat else { return }
      if region.isEmpty {
        trackCurrentPosition(at: NSEvent.mouseLocation)
        begin?()
      }
      beginScroll(exact: false, atPointer: true)
      return
    }
    if handleAdjustment(event) { return }
    guard drag == nil || event.keyCode == 53 else { return }
    switch event.keyCode {
    case 51, 117:
      if let i = selected, marks.indices.contains(i) {
        checkpoint()
        marks.remove(at: i)
        selected = nil
        needsDisplay = true
      }
    case 53: complete?(.cancel)
    case 49 where region.isEmpty:
      guard !hoveredWindow.isEmpty else { return }
      begin?()
      region = hoveredWindow
      windowPick = (pointer, region)
      refreshTips()
      needsDisplay = true
    case 36, 76:
      if editingPin {
        export(.pin)
      } else if event.modifierFlags.contains(.command) {
        export(.shelf)
      } else {
        export(pinOnReturn ? .pin : .copy)
      }
    default:
      guard event.modifierFlags.contains(.command) else { return }
      switch event.charactersIgnoringModifiers?.lowercased() {
      case "z": performAction(event.modifierFlags.contains(.shift) ? .redo : .undo)
      case "s": export(event.modifierFlags.contains(.shift) ? .quickSave : .save)
      case "t": export(.pin)
      case "c": export(.copy)
      default: break
      }
    }
  }
  override func rightMouseDown(with event: NSEvent) {
    if let ocr = CaptureOCRView.current(in: self) { ocr.dismiss(); return }
    if toolsOpen { toolsOpen = false; return }
    cancelScrollLookup()
    if inspector != nil { return }
    vertex = nil
    if tool != nil || field != nil {
      let wasEditing = field != nil
      commitText()
      if !wasEditing { tool = nil }
      draft = nil
      drag = nil
      selected = nil
      refreshTips()
      needsDisplay = true
    } else if !editingPin && !region.isEmpty {
      clearSelection()
      updatePointer(convert(event.locationInWindow, from: nil))
    } else {
      complete?(.cancel)
    }
  }
  override func otherMouseDown(with event: NSEvent) {
    if let ocr = CaptureOCRView.current(in: self) { ocr.dismiss(); return }
    if toolsOpen { toolsOpen = false; return }
    if event.buttonNumber == 2 && region.contains(convert(event.locationInWindow, from: nil)) {
      export(.pin)
    }
  }
  override func cursorUpdate(with event: NSEvent) { mouseMoved(with: event) }
  override func mouseExited(with event: NSEvent) {
    focusedTool = nil
    hover = nil
    updatePointer(CGPoint(x: -1, y: -1))
    needsDisplay = true
  }
  override func mouseMoved(with event: NSEvent) {
    if inspector != nil { return }
    let p = convert(event.locationInWindow, from: nil)
    if toolsOpen || CaptureOCRView.current(in: self) != nil {
      focusedTool = nil
      hover = toolsOpen ? tools.first { button($0).contains(p) && enabled($0) } : nil
      NSCursor.arrow.set()
      return
    }
    if palette.contains(p) || palette.contains(pointer) { needsDisplay = true }
    updatePointer(p)
    hover = action(at: p)
    if vertex != nil { needsDisplay = true }
    if bar.contains(p) || palette.contains(p) {
      NSCursor.arrow.set()
    } else if let i = handle(at: p) {
      (i == 1 || i == 5 ? NSCursor.resizeUpDown : i == 3 || i == 7 ? .resizeLeftRight : .crosshair)
        .set()
    } else if let field, field.frame.insetBy(dx: -7, dy: -9).contains(p), !field.frame.contains(p) {
      NSCursor.openHand.set()
    } else if region.contains(p), tool == .text {
      NSCursor.iBeam.set()
    } else if region.contains(p), tool == nil {
      NSCursor.openHand.set()
    } else {
      NSCursor.crosshair.set()
    }
  }
  override func mouseDown(with event: NSEvent) {
    if inspector != nil { return }
    if let ocr = CaptureOCRView.current(in: self) { ocr.mouseDown(with: event); return }
    if toolsOpen {
      let p = convert(event.locationInWindow, from: nil)
      if let action = action(at: p), tools.contains(action) {
        guard enabled(action) else { return }
        toolsOpen = false
        performAction(action, modifiers: event.modifierFlags)
      } else if !toolsFrame.contains(p) {
        toolsOpen = false
      }
      return
    }
    cancelScrollLookup()
    clearMessage()
    window?.makeKey()
    let p = convert(event.locationInWindow, from: nil)
    if field != nil && palette.contains(p) {
      selectOption(p)
      styleInput()
      return
    }
    if let input = field, !input.string.isEmpty {
      let mark = Mark(kind: .text, points: [input.frame.origin], editingBox: input.frame)
      if let k = mark.knobs.firstIndex(where: { hypot(p.x - $0.x, p.y - $0.y) < 7 }) {
        if [0, 1, 3].contains(k) {
          drag = .scaleInput(input.frame, p, textLevel)
          return
        }
      } else if input.frame.insetBy(dx: -7, dy: -9).contains(p), !input.frame.contains(p) {
        drag = .moveInput(input.frame, p)
        NSCursor.closedHand.set()
        return
      }
    }
    if let input = field, input.string.isEmpty, input.frame.insetBy(dx: -16, dy: -25).contains(p) {
      endInput()
      return
    }
    commitText()
    window?.makeFirstResponder(self)
    updatePointer(p)
    if palette.contains(p) {
      selectOption(p)
      updateSelected()
      needsDisplay = true
      return
    }
    if bar.contains(p) {
      if let a = action(at: p) {
        if a == .save && event.modifierFlags.contains(.shift) {
          export(.quickSave)
        } else {
          performAction(a)
        }
      }
      return
    }
    if event.clickCount == 2, region.contains(p),
      let index = marks.lastIndex(where: { $0.kind == .text && $0.box.contains($0.local(p)) })
    {
      tool = .text
      vertex = nil
      refreshTips()
      insertText(at: p, replacing: index)
      return
    }
    if vertex == nil && startEditing(at: p) { return }
    if let i = handle(at: p) {
      drag = .resize(i, region)
    } else if region.contains(p) {
      if let tool {
        switch tool {
        case .text:
          insertText(at: p)
          return
        default:
          drag = .draw
          draft = Mark(
            kind: tool, points: [p, p], ink: ink, width: thickness, style: lineStyle, oval: ellipse,
            area: rectangleMode.contains(tool), blockSize: blockSize,
            smooth: smooth)
        }
      } else if event.clickCount == 2 {
        export(.copy)
        return
      } else {
        drag = .move(p, region)
      }
    } else {
      if editingPin {
        export(.pin)
        return
      }
      begin?()
      clearSelection()
      drag = .select(p)
    }
    removeAllToolTips()
    needsDisplay = true
  }
  private func adjustSelection(to frame: CGRect) {
    let dx = frame.minX - region.minX
    let dy = frame.minY - region.minY
    region = frame
    // On a replay the image itself moves, including every undo/redo snapshot.
    guard replayImage != nil, dx != 0 || dy != 0 else { return }
    func offset(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x + dx, y: point.y + dy) }
    func translate(_ mark: Mark) -> Mark {
      var moved = mark
      moved.points = mark.points.map(offset)
      return moved
    }
    vertex = vertex.map(offset)
    marks = marks.map(translate)
    history = history.map { $0.map(translate) }
    future = future.map { $0.map(translate) }
  }
  // The minimum guards new screen selections. A valid image can be
  // much narrower than eight points when scaled to fit a long page.
  private func validSelection(_ rect: CGRect) -> Bool {
    !rect.isEmpty && (replayImage != nil || (rect.width >= 8 && rect.height >= 8))
  }
  override func mouseDragged(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    let scale = window?.backingScaleFactor ?? 1
    let p = CGPoint(
      x: max(0, min(bounds.width, (point.x * scale).rounded() / scale)),
      y: max(0, min(bounds.height, (point.y * scale).rounded() / scale)))
    updatePointer(p)
    switch drag {
    case .select(let a):
      region = Mark(kind: .shape, points: [a, p]).rect.intersection(bounds)
    case .resize(let i, let r):
      var left = r.minX
      var right = r.maxX
      var bottom = r.minY
      var top = r.maxY
      if [0, 6, 7].contains(i) { left = min(p.x, right - 8) }
      if [2, 3, 4].contains(i) { right = max(p.x, left + 8) }
      if [0, 1, 2].contains(i) { bottom = min(p.y, top - 8) }
      if [4, 5, 6].contains(i) { top = max(p.y, bottom + 8) }
      region = CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
    case .move(let a, let r):
      let origin = CGPoint(
        x: max(0, min(bounds.width - r.width, (r.minX + p.x - a.x).rounded())),
        y: max(0, min(bounds.height - r.height, (r.minY + p.y - a.y).rounded())))
      adjustSelection(to: CGRect(origin: origin, size: r.size))
    case .draw:
      var end = CGPoint(
        x: max(region.minX, min(region.maxX, p.x)), y: max(region.minY, min(region.maxY, p.y)))
      if event.modifierFlags.contains(.shift), let origin = draft?.points.first {
        let dx = end.x - origin.x
        let dy = end.y - origin.y
        if tool == .shape {
          let d = min(abs(dx), abs(dy))
          end = CGPoint(x: origin.x + (dx < 0 ? -d : d), y: origin.y + (dy < 0 ? -d : d))
        } else if tool == .arrow {
          let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (CGFloat.pi / 4)
          let x = cos(angle)
          let y = sin(angle)
          let length = min(
            hypot(dx, dy),
            (x < 0 ? origin.x - region.minX : region.maxX - origin.x) / max(abs(x), 0.00001),
            (y < 0 ? origin.y - region.minY : region.maxY - origin.y) / max(abs(y), 0.00001))
          end = CGPoint(x: origin.x + x * length, y: origin.y + y * length)
        }
      }
      if tool == .pen
        || (draft?.area == false && (tool == .marker || tool == .mosaic || tool == .eraser))
      {
        draft?.points.append(end)
      } else {
        draft?.points[1] = end
      }
    case .moveInput(let r, let start):
      textAnchor = CGPoint(
        x: max(region.minX, min(region.maxX - r.width, r.minX + p.x - start.x)),
        y: min(region.maxY, max(region.minY + r.height, r.maxY + p.y - start.y)))
      layoutInput()
    case .scaleInput(let r, let start, let level):
      let center = CGPoint(x: r.midX, y: r.midY)
      textLevel = min(85, max(1, level * textScale(r, start, p)))
      styleInput(center: center)
    case .edit(let i, let mark, let start, let k):
      if p == start {
        marks[i] = mark
        break
      }
      edit(i, mark, start, p, k, event.modifierFlags.contains(.shift))
    case .slider:
      blockSize = intensity(p.x - palette.minX)
      if let selected { marks[selected].blockSize = blockSize }
    case nil: return
    }
    needsDisplay = true
  }
  @objc func view(
    _ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
    userData data: UnsafeMutableRawPointer?
  ) -> String {
    if let tip = paletteTips.first(where: { $0.0.contains(point) }) { return tip.1 }
    if action(at: point) == .pin {
      if editingPin { return "完成标注" }
      if pinOnReturn { return "置顶贴图（回车或 ⌘T）" }
    }
    if let action = action(at: point), !enabled(action) {
      if action == .translate { return "AI 翻译 · AI 未连接" }
      if action == .scroll {
        return editingPin || replayImage != nil ? "截长屏 · 仅实时截图" : "截长屏 · 请先撤销标注"
      }
    }
    return action(at: point)?.title ?? ""
  }
  override func mouseUp(with event: NSEvent) {
    guard drag != nil else { return }
    if case .slider = drag {
      mouseDragged(with: event)
      drag = nil
      needsDisplay = true
      return
    }
    mouseDragged(with: event)
    if case .moveInput = drag { NSCursor.openHand.set() }
    if case .edit(let i, let initial, _, _) = drag {
      let changed = marks[i]
      if changed.points != initial.points || changed.angle != initial.angle
        || changed.font != initial.font
      {
        marks[i] = initial
        checkpoint()
        marks[i] = changed
      } else {
        marks[i] = initial
      }
      syncOptions(marks[i])
    }
    if case .select(let start) = drag, abs(start.x - pointer.x) < 3, abs(start.y - pointer.y) < 3,
      !hoveredWindow.isEmpty
    {
      region = hoveredWindow
      windowPick = (start, region)
    }
    drag = nil
    if !validSelection(region) {
      clearSelection()
      return
    }
    if var draft {
      if draft.kind == .arrow {
        if draft.rect.width < 2 && draft.rect.height < 2 {
          let end = draft.points.last!
          defer { vertex = end }
          guard let start = vertex else {
            self.draft = nil
            refreshTips()
            needsDisplay = true
            return
          }
          draft.points[0] = start
        } else {
          vertex = nil
        }
      }
      checkpoint()
      marks.append(draft)
      selected = marks.count - 1
      self.draft = nil
    }
    refreshTips()
    needsDisplay = true
  }
}

extension CaptureCanvas {
  var palette: CGRect {
    guard !toolsOpen, let tool, !bar.isEmpty else { return .zero }
    let width: CGFloat
    switch tool {
    case .shape: width = 301
    case .arrow: width = 310
    case .pen: width = 200
    case .marker: width = 232
    case .mosaic: width = 199
    case .text: width = 521
    case .eraser: width = 64
    default: return .zero
    }
    let below = bar.minY >= 40 && bar.minY < region.minY
    let y = below || bar.maxY + 36 > bounds.maxY ? bar.minY - 36 : bar.maxY + 4
    return CGRect(
      x: min(bounds.maxX - width - 4, button(.shape).minX), y: y, width: width, height: 32)
  }
  private func drawPalette() {
    let r = palette
    guard !r.isEmpty, let tool else { return }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    let transform = NSAffineTransform()
    transform.translateX(by: r.minX, yBy: r.minY)
    transform.concat()
    let bg = CGRect(origin: .zero, size: r.size)
    IslandGlass.drawSurface(bg.insetBy(dx: -2, dy: -1), shadowed: true)
    NSBezierPath(roundedRect: bg, xRadius: 8, yRadius: 8).addClip()
    if r.contains(pointer), let (hit, _) = paletteTips.first(where: { $0.0.contains(pointer) }) {
      highlightCell(hit.offsetBy(dx: -r.minX, dy: -r.minY), active: false)
    }
    let dark = NSColor.labelColor
    func cell(_ x: CGFloat, _ active: Bool) {
      if active { highlightCell(CGRect(x: x, y: 0, width: 32, height: 32), active: true) }
      (active ? ButtonTheme.current.selectedInk : dark).set()
    }
    func divider(_ x: CGFloat) {
      NSColor.separatorColor.setFill()
      CGRect(x: x, y: 8, width: 1, height: 16).fill()
    }
    func label(
      _ string: String, _ x: CGFloat, _ width: CGFloat, _ font: NSFont = .systemFont(ofSize: 14),
      _ color: NSColor = .labelColor
    ) {
      let item = NSAttributedString(
        string: string, attributes: [.font: font, .foregroundColor: color])
      item.draw(at: IslandGlass.pixelAligned(CGPoint(x: x + (width - item.size().width) / 2, y: 16 - item.size().height / 2)))
    }
    func popup(_ x: CGFloat, _ width: CGFloat, _ title: String) {
      NSColor.controlBackgroundColor.setFill()
      NSBezierPath(
        roundedRect: CGRect(x: x, y: 5, width: width, height: 22), xRadius: 5, yRadius: 5
      ).fill()
      let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor,
      ]
      (title as NSString).draw(
        with: CGRect(x: x + 5, y: 7, width: width - 26, height: 17),
        options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
      ButtonTheme.current.nsColor.setFill()
      NSBezierPath(
        roundedRect: CGRect(x: x + width - 19, y: 7, width: 17, height: 18), xRadius: 4, yRadius: 4
      ).fill()
      NSColor.white.setStroke()
      let chevron = NSBezierPath()
      chevron.lineWidth = 1.5
      chevron.lineCapStyle = .round
      for direction: CGFloat in (x == 284 ? [-1] : [-1, 1]) {
        let cx = x + width - 10.5
        let cy: CGFloat = x == 284 ? 16 : 16 + direction * 2
        chevron.move(to: CGPoint(x: cx - 3, y: cy))
        chevron.line(to: CGPoint(x: cx, y: cy + 3 * direction))
        chevron.line(to: CGPoint(x: cx + 3, y: cy))
      }
      chevron.stroke()
    }
    if tool == .text {
      for (i, item) in ["B", "I", "A"].enumerated() {
        let x = CGFloat(i * 32)
        let active = [bold, italic, outlined][i]
        cell(x, active)
        let font = [
          NSFont.boldSystemFont(ofSize: 16),
          NSFontManager.shared.convert(.systemFont(ofSize: 16), toHaveTrait: .italicFontMask),
          NSFont.systemFont(ofSize: 16),
        ][i]
        if i == 2 {
          ("A" as NSString).draw(
            at: CGPoint(x: x + 10, y: 6),
            withAttributes: [
              .font: NSFont.boldSystemFont(ofSize: 16), .strokeWidth: 5,
              .strokeColor: active ? ButtonTheme.current.selectedInk : dark,
            ])
        } else {
          label(
            item, x, 32, font,
            active ? ButtonTheme.current.selectedInk : dark)
        }
      }
      divider(99)
      popup(105, 172, fontNames[fontIndex])
      popup(284, 64, Double(textLevel).formatted(.number.precision(.fractionLength(0...2))))
      divider(355)
    } else {
      let rectMode = rectangleMode.contains(tool)
      cell(0, !rectMode)
      let d = min(14, max(1.5, thickness))
      NSBezierPath(ovalIn: CGRect(x: 16 - d / 2, y: 16 - d / 2, width: d, height: d)).fill()
      if [.shape, .marker, .mosaic, .eraser].contains(tool) {
        cell(32, rectMode)
        // A one-physical-pixel checkerboard disappears on scaled displays.
        // Keep the fill/region glyph legible at any backing scale.
        let area = CGRect(x: 40, y: 10, width: 16, height: 12)
        let outline = tool == .shape && ellipse ? NSBezierPath(ovalIn: area) : NSBezierPath(rect: area)
        NSGraphicsContext.saveGraphicsState()
        outline.addClip()
        for row in 0..<6 {
          for col in 0..<8 where (row + col).isMultiple(of: 2) {
            CGRect(x: 40 + col * 2, y: 10 + row * 2, width: 2, height: 2).fill()
          }
        }
        NSGraphicsContext.restoreGraphicsState()
        outline.stroke()
      }
      switch tool {
      case .shape:
        divider(66)
        cell(69, !ellipse)
        NSBezierPath(rect: CGRect(x: 77, y: 10, width: 16, height: 12)).stroke()
        cell(101, ellipse)
        NSBezierPath(ovalIn: CGRect(x: 109, y: 10, width: 16, height: 12)).stroke()
        divider(135)
      case .arrow:
        divider(34)
        popup(42, 62, "")
        dark.set()
        lineStyle.draw(from: CGPoint(x: 54, y: 16), to: CGPoint(x: 68, y: 16), width: 1.6)
        (lineStyle == .line ? NSColor.disabledControlTextColor : dark).set()
        lastArrow.draw(from: CGPoint(x: 118, y: 20), to: CGPoint(x: 133, y: 20), width: 1.5)
        (lineStyle == .line ? dark : NSColor.disabledControlTextColor).set()
        LineStyle.line.draw(from: CGPoint(x: 118, y: 11), to: CGPoint(x: 133, y: 11), width: 1.5)
        divider(144)
      case .mosaic:
        divider(66)
        NSGraphicsContext.saveGraphicsState()
        CGRect(x: 68, y: 0, width: 32, height: 32).clip()
        let diameter = 12 + CGFloat(blockSize) * 1.2
        if smooth {
          for i in 0...8 {
            dark.withAlphaComponent(0.12).setStroke()
            let circle = NSBezierPath(
              ovalIn: CGRect(
                x: 84 - diameter / 2, y: 16 - diameter / 2, width: diameter, height: diameter))
            circle.lineWidth = 1 + CGFloat(i) * CGFloat(blockSize) / 12
            circle.stroke()
          }
        } else {
          let step = CGFloat(blockSize) / 2
          let n = Int(ceil(16 / step))
          for i in -n...n {
            for k in -n...n {
              let radius = hypot(CGFloat(i) * step, CGFloat(k) * step)
              guard abs(radius - diameter / 2) < max(1.2, step * 0.6) else { continue }
              dark.withAlphaComponent(0.85).setFill()
              CGRect(
                x: 84 + (CGFloat(i) - 0.5) * step, y: 16 + (CGFloat(k) - 0.5) * step, width: step,
                height: step
              ).fill()
            }
          }
        }
        NSGraphicsContext.restoreGraphicsState()
        let offset = CGFloat(blockSize - 3) * 50 / 21
        NSColor.separatorColor.setFill()
        CGRect(x: 108, y: 15, width: 55, height: 3).fill()
        accent.setFill()
        CGRect(x: 106, y: 15, width: offset + 3, height: 3).fill()
        let knob = CGRect(x: 104 + offset, y: 11, width: 10, height: 10)
        NSColor.white.setFill()
        let border = smooth ? NSBezierPath(ovalIn: knob) : NSBezierPath(rect: knob)
        border.fill()
        accent.setStroke()
        border.lineWidth = 2
        border.stroke()
        label(String(blockSize), 166, 30)
        return
      case .eraser: return
      case .marker: divider(66)
      default: divider(34)
      }
    }
    let start = r.width - 160
    let swatch = CGRect(x: start, y: 4, width: 24, height: 24)
    let swatchPath = NSBezierPath(roundedRect: swatch, xRadius: 3, yRadius: 3)
    if tool == .marker {
      NSGraphicsContext.saveGraphicsState()
      swatchPath.addClip()
      for i in 0..<6 {
        for j in 0..<6 {
          NSColor(white: (i + j) % 2 == 0 ? 1 : 0.66, alpha: 1).setFill()
          CGRect(x: start + CGFloat(i * 4), y: CGFloat(4 + j * 4), width: 4, height: 4).fill()
        }
      }
      NSGraphicsContext.restoreGraphicsState()
    }
    ink.withAlphaComponent(tool == .marker ? 0.5 : 1).setFill()
    swatchPath.fill()
    NSColor.gray.setStroke()
    swatchPath.stroke()
    let corner = NSBezierPath()
    corner.move(to: CGPoint(x: swatch.maxX - 9, y: swatch.minY))
    corner.line(to: CGPoint(x: swatch.maxX, y: swatch.minY + 9))
    corner.line(to: CGPoint(x: swatch.maxX, y: swatch.minY))
    corner.close()
    NSGradient(colors: [.red, .yellow, .green, .cyan, .blue, .magenta])?.draw(in: corner, angle: 90)
    dark.setStroke()
    corner.lineWidth = 0.5
    corner.stroke()
    for (i, c) in colors.enumerated() {
      let tile = NSBezierPath(
        roundedRect: CGRect(
          x: start + 27 + CGFloat(i % 10) * 13, y: i < 10 ? 17 : 4, width: 11, height: 11),
        xRadius: 3, yRadius: 3)
      c.setFill()
      tile.fill()
      let over = tile.bounds.insetBy(dx: -1, dy: -1).contains(
        CGPoint(x: pointer.x - r.minX, y: pointer.y - r.minY))
      (over ? accent : dark.withAlphaComponent(0.24)).setStroke()
      tile.lineWidth = over ? 1.5 : 0.75
      tile.stroke()
    }
  }
  private func selectOption(_ p: CGPoint) {
    guard let tool else { return }
    let x = p.x - palette.minX
    let start = palette.width - 160
    defer { needsDisplay = true }
    if tool != .mosaic && tool != .eraser && x >= start {
      if x < start + 26 {
        if let color = chooseColor() { ink = color }
      } else {
        let i = min(9, Int((x - start - 26) / 13)) + (p.y >= palette.midY ? 0 : 10)
        ink = colors[i]
      }
      return
    }
    if tool == .text {
      switch x {
      case ..<32: bold.toggle()
      case ..<64: italic.toggle()
      case ..<96: outlined.toggle()
      case 105..<277: choose(fontNames, selected: fontIndex, at: p) { self.fontIndex = $0 }
      case 284..<348:
        choose((1...16).map(String.init), selected: Int(textLevel.rounded()) - 1, at: p) {
          self.textLevel = CGFloat($0 + 1)
        }
      default: break
      }
    } else if x < 32 {
      rectangleMode.remove(tool)
    } else if tool == .arrow {
      if x < 105 {
        choose(LineStyle.allCases.map(\.name), selected: lineStyle.rawValue, at: p) { i in
          guard let style = LineStyle(rawValue: i) else { return }
          self.lineStyle = style
          if style != .line { self.lastArrow = style }
        }
      } else {
        lineStyle = lineStyle == .line ? lastArrow : .line
        vertex = nil
      }
    } else if x < 65 {
      rectangleMode.insert(tool)
    } else if tool == .shape {
      ellipse = x >= 101
    } else if tool == .mosaic {
      if x < 101 {
        smooth.toggle()
      } else {
        blockSize = intensity(x)
        drag = .slider
      }
    }
  }
  @objc private func acceptColor() { NSApp.stopModal(withCode: .OK) }
  @objc private func cancelColor() { NSApp.stopModal(withCode: .cancel) }
  private func chooseColor() -> NSColor? {
    let panel = NSColorPanel.shared
    let oldAccessory = panel.accessoryView
    let oldLevel = panel.level
    let oldAlpha = panel.showsAlpha
    let previousColor = panel.color
    let ok = NSButton(title: "确定", target: self, action: #selector(acceptColor))
    let cancel = NSButton(title: "取消", target: self, action: #selector(cancelColor))
    ok.keyEquivalent = "\r"
    cancel.keyEquivalent = "\u{1b}"
    let buttons = NSStackView(views: [cancel, ok])
    buttons.frame = CGRect(x: 0, y: 0, width: 170, height: 38)
    buttons.distribution = .fillEqually
    panel.accessoryView = buttons
    panel.showsAlpha = true
    panel.color = ink
    panel.level = .screenSaver + 1
    colorPanel = panel
    defer {
      panel.orderOut(nil)
      panel.accessoryView = oldAccessory
      panel.showsAlpha = oldAlpha
      panel.color = previousColor
      panel.level = oldLevel
      colorPanel = nil
      window?.makeKey()
    }
    let observer = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: panel, queue: .main
    ) { _ in
      MainActor.assumeIsolated { NSApp.stopModal(withCode: .cancel) }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    return NSApp.runModal(for: panel) == .OK ? panel.color : nil
  }
  private func choose(_ values: [String], selected: Int, at p: CGPoint, apply: (Int) -> Void) {
    let menu = NSMenu()
    menu.autoenablesItems = false
    for (index, value) in values.enumerated() {
      let item = menu.addItem(withTitle: value, action: nil, keyEquivalent: "")
      if tool == .arrow, let style = LineStyle(rawValue: index) {
        let icon = NSImage(size: NSSize(width: 36, height: 16), flipped: false) { _ in
          NSColor.black.set()
          style.draw(from: CGPoint(x: 3, y: 8), to: CGPoint(x: 33, y: 8), width: 2.5)
          return true
        }
        icon.isTemplate = true
        item.image = icon
      }
      item.tag = index
      item.state = index == selected ? .on : .off
      item.target = self
      item.action = #selector(selectMenu(_:))
    }
    choice = nil
    menu.popUp(positioning: nil, at: p, in: self)
    if let choice { apply(choice) }
  }
  @objc private func selectMenu(_ sender: NSMenuItem) { choice = sender.tag }
  private func toggleMode() {
    vertex = nil
    if tool == .shape { ellipse.toggle() }
    if tool == .arrow { lineStyle = lineStyle == .line ? lastArrow : .line }
    updateSelected()
    needsDisplay = true
  }
  private var paletteTips: [(CGRect, String)] {
    let r = palette
    guard !r.isEmpty, let tool else { return [] }
    var tips: [(CGRect, String)] = []
    func add(_ x: CGFloat, _ w: CGFloat, _ label: String) {
      tips.append((CGRect(x: r.minX + x, y: r.minY, width: w, height: r.height), label))
    }
    if tool == .text {
      add(0, 32, "粗体")
      add(32, 32, "斜体")
      add(64, 32, "文字描边")
      add(105, 172, "字体")
      add(284, 64, "字号（滚轮调整）")
    } else {
      add(0, 32, tool == .shape ? "轮廓" : "线宽（滚轮调整）")
      if [.shape, .marker, .mosaic, .eraser].contains(tool) {
        add(32, 32, tool == .shape ? "填充" : "矩形区域")
      }
      switch tool {
      case .shape:
        add(69, 32, "矩形")
        add(101, 32, "椭圆")
      case .arrow:
        add(42, 62, "箭头样式")
        add(105, 38, "箭头 / 直线（Tab）")
      case .mosaic:
        add(68, 32, "马赛克 / 模糊")
        add(101, 98, "强度")
      default: break
      }
    }
    if tool != .mosaic && tool != .eraser {
      add(r.width - 160, 26, "自定义颜色")
      for (i, c) in colors.enumerated() {
        guard let rgb = c.usingColorSpace(.sRGB) else { continue }
        let hex = String(
          format: "#%02X%02X%02X", Int((rgb.redComponent * 255).rounded()),
          Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
        tips.append(
          (
            CGRect(
              x: r.maxX - 134 + CGFloat(i % 10) * 13, y: r.minY + (i < 10 ? 16 : 3), width: 13,
              height: 13), hex
          ))
      }
    }
    return tips
  }
  private func refreshTips() {
    removeAllToolTips()
    guard !bar.isEmpty else { return }
    for a in toolsOpen ? buttons + tools : buttons { addToolTip(button(a), owner: self, userData: nil) }
    for (rect, _) in paletteTips { addToolTip(rect, owner: self, userData: nil) }
  }
  private func adjustWidth(_ up: Bool) {
    if tool == .text {
      textLevel = min(85, max(1, textLevel + (up ? 1 : -1)))
      if let input = field {
        styleInput(center: CGPoint(x: input.frame.midX, y: input.frame.midY))
      } else {
        updateSelected()
      }
      needsDisplay = true
      return
    }
    thickness = min(32, max(1, thickness + (up ? 1 : -1)))
    draft?.width = thickness
    if draft == nil { updateSelected() }
    needsDisplay = true
  }
  override func scrollWheel(with event: NSEvent) {
    guard !toolsOpen, CaptureOCRView.current(in: self) == nil else { return }
    if tool != nil && event.scrollingDeltaY != 0 { adjustWidth(event.scrollingDeltaY > 0) }
  }
  func trackCurrentPosition(at point: CGPoint) {
    let flags = NSEvent.modifierFlags
    let active = shortcut?.activeModifiers(flags) ?? flags
    inspectControls = active.contains(.control)
    magnify = active.contains(.option)
    if let window { updatePointer(window.convertPoint(fromScreen: point)) }
  }
  private func updatePointer(_ point: CGPoint) {
    defer { pointer = point }
    let index = windows.firstIndex { $0.contains(point) }
    let windowRect = index.map { windows[$0] } ?? .zero
    lookup?.cancel()
    if !inspectControls || !control.contains(point) || !windowRect.contains(control) {
      control = .zero
    }
    let rect = control.isEmpty ? windowRect : control
    // A list or toolbar can contain smaller targets. Keep its outline while resolving the next hover.
    if inspectControls, let index, let controlAt, region.isEmpty, drag == nil {
      lookup = Task { [weak self] in
        do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
        let result = await Task.detached { controlAt(point, index) }.value
        guard !Task.isCancelled, let self, self.region.isEmpty, self.drag == nil else { return }
        let frame = windowRect.intersection(result ?? .zero)
        self.control =
          frame.contains(point) && frame.width >= 8 && frame.height >= 8 ? frame : .zero
        self.hoveredWindow = self.control.isEmpty ? windowRect : self.control
        self.needsDisplay = true
      }
    }
    if hoveredWindow != rect || showLoupe || point.x < 325 || pointer.x < 325 {
      needsDisplay = true
    }
    hoveredWindow = rect
  }
  override func flagsChanged(with event: NSEvent) {
    let flags = shortcut?.activeModifiers(event.modifierFlags) ?? event.modifierFlags
    if region.isEmpty && drag == nil {
      inspectControls = flags.contains(.control)
      if !inspectControls { control = .zero }
      updatePointer(convert(event.locationInWindow, from: nil))
    }
    magnify = flags.contains(.option)
    if [56, 60].contains(event.keyCode), event.modifierFlags.contains(.shift), showLoupe {
      hexColor.toggle()
    }
    needsDisplay = true
  }
  private var showLoupe: Bool {
    if replayImage != nil || toolsOpen || CaptureOCRView.current(in: self) != nil { return false }
    if magnify { return true }
    switch drag {
    case .select, .resize: return true
    default: return region.isEmpty && bounds.contains(pointer)
    }
  }
  private var sample: (Int, Int, String)? {
    guard let pixels else { return nil }
    let x = min(
      pixels.pixelsWide - 1, max(0, Int(pointer.x * CGFloat(pixels.pixelsWide) / bounds.width)))
    let y = min(
      pixels.pixelsHigh - 1,
      max(0, Int((bounds.height - pointer.y) * CGFloat(pixels.pixelsHigh) / bounds.height)))
    guard let c = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return nil }
    let v = [c.redComponent, c.greenComponent, c.blueComponent].map { Int(($0 * 255).rounded()) }
    return (
      x, y,
      hexColor ? String(format: "#%02X%02X%02X", v[0], v[1], v[2]) : "\(v[0]), \(v[1]), \(v[2])"
    )
  }
  private func drawLoupe() {
    guard showLoupe, let (x, y, label) = sample, let image = pixels?.cgImage else { return }
    let ox = min(
      max(4, pointer.x + 164 > bounds.maxX ? pointer.x - 158 : pointer.x + 18), bounds.width - 144)
    let oy = min(bounds.height - 134, max(4, pointer.y < 152 ? pointer.y + 18 : pointer.y - 148))
    let box = CGRect(x: ox, y: oy, width: 140, height: 130)
    IslandGlass.drawSurface(box)
    let grid = CGRect(x: ox + 5, y: oy + 27, width: 130, height: 98)
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(roundedRect: grid, xRadius: 5, yRadius: 5).addClip()
    NSGraphicsContext.current?.imageInterpolation = .none
    let area = CGRect(x: x - 8, y: y - 6, width: 17, height: 13).intersection(
      CGRect(x: 0, y: 0, width: image.width, height: image.height))
    if let crop = image.cropping(to: area) {
      NSImage(cgImage: crop, size: area.size).draw(
        in: CGRect(
          x: grid.midX - 4 + (area.minX - CGFloat(x)) * 8,
          y: grid.midY + 4 - (area.maxY - CGFloat(y)) * 8, width: area.width * 8,
          height: area.height * 8))
    }
    let focus = CGRect(x: grid.midX - 4, y: grid.midY - 4, width: 8, height: 8)
    NSColor.white.setStroke()
    NSBezierPath(rect: focus.insetBy(dx: -1, dy: -1)).stroke()
    accent.setStroke()
    NSBezierPath(rect: focus).stroke()
    NSGraphicsContext.restoreGraphicsState()
    let string = NSAttributedString(
      string: label,
      attributes: [
        .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
        .foregroundColor: NSColor.labelColor,
      ])
    string.draw(at: IslandGlass.pixelAligned(CGPoint(x: box.midX - string.size().width / 2, y: oy + 6)))
  }
  private func handleAdjustment(_ event: NSEvent) -> Bool {
    let command = event.modifierFlags.contains(.command)
    let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
    if !command && (key == "`" || key == "!") {
      includeCursor.toggle()
      needsDisplay = true
      return true
    }
    if command && key == "a" && drag == nil {
      begin?()
      if replayImage == nil { region = bounds }
      refreshTips()
      needsDisplay = true
      return true
    }
    if command && !(123...126).contains(event.keyCode) { return false }
    if key == "," || key == ".", !editingPin, !recent.isEmpty, drag == nil {
      let next = key == "," ? min(recent.count - 1, replayIndex + 1) : max(-1, replayIndex - 1)
      guard next != replayIndex else { return true }
      clearSelection()
      replayIndex = next
      if let image = replayImage {
        let scale = min(
          1, (bounds.width - 24) / image.size.width, (bounds.height - 96) / image.size.height)
        func fit(_ extent: CGFloat, in available: CGFloat) -> (CGFloat, CGFloat) {
          // Rounding a very thin page and its origin down can exclude
          // the center point from hit testing or hide the entire image.
          let size = max(1, extent * scale)
          if size < 8 { return ((available - size) / 2, size) }
          return (floor((available - floor(size)) / 2), floor(size))
        }
        let (x, w) = fit(image.size.width, in: bounds.width)
        let (y, h) = fit(image.size.height, in: bounds.height)
        region = CGRect(x: x, y: y, width: w, height: h)
        preparePreview(image, size: region.size)
        refreshTips()
      }
      return true
    }
    if showLoupe, key == "c", let value = sample?.2 {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(value, forType: .string)
      complete?(.cancel)
      return true
    }
    if event.keyCode == 48 {
      toggleMode()
      return true
    }
    if tool != nil && (key == "1" || key == "2") {
      adjustWidth(key == "2")
      return true
    }
    let step = 1 / (window?.backingScaleFactor ?? 1)
    if !command,
      let dir = [
        "w": CGPoint(x: 0, y: 1), "a": CGPoint(x: -1, y: 0), "s": CGPoint(x: 0, y: -1),
        "d": CGPoint(x: 1, y: 0),
      ][key],
      let window, let top = NSScreen.screens.first?.frame.maxY
    {
      let p = CGPoint(
        x: min(bounds.width - step, max(0, pointer.x + dir.x * step)),
        y: min(bounds.height, max(step, pointer.y + dir.y * step)))
      let world = window.convertPoint(toScreen: p)
      CGWarpMouseCursorPosition(CGPoint(x: world.x, y: top - world.y))
      updatePointer(p)
      if case .select(let start) = drag { region = Mark(kind: .shape, points: [start, p]).rect }
      needsDisplay = true
      return true
    }
    guard !region.isEmpty, drag == nil, (123...126).contains(event.keyCode) else { return false }
    let flags = event.modifierFlags
    let dx: CGFloat = event.keyCode == 123 ? -step : event.keyCode == 124 ? step : 0
    let dy: CGFloat = event.keyCode == 125 ? -step : event.keyCode == 126 ? step : 0
    if let i = selected, marks.indices.contains(i), !command, !flags.contains(.control) {
      let m = marks[i]
      let distance: CGFloat = flags.contains(.shift) ? 10 : 1
      checkpoint()
      edit(i, m, .zero, CGPoint(x: dx * distance, y: dy * distance), -1, false)
      needsDisplay = true
      return true
    }
    var r = region
    if replayImage != nil && (command || flags.contains(.control) || flags.contains(.shift)) {
      return true
    }
    if flags.contains(.control) || command {
      r = r.union(r.offsetBy(dx: dx, dy: dy))
    } else if flags.contains(.shift) {
      r = r.intersection(r.offsetBy(dx: dx, dy: dy))
    } else {
      r = r.offsetBy(dx: dx, dy: dy)
    }
    if validSelection(r), bounds.contains(r) {
      adjustSelection(to: r)
      refreshTips()
      needsDisplay = true
    }
    return true
  }
}
extension CaptureCanvas {
  private func showHandles() {
    let mark: Mark
    if let input = field {
      mark = Mark(kind: .text, points: [input.frame.origin], editingBox: input.frame)
    } else {
      guard let i = selected, marks.indices.contains(i), draft == nil else { return }
      mark = marks[i]
    }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    mark.rotate()
    let text = mark.kind == .text
    if mark.kind != .arrow && !mark.knobs.isEmpty {
      let outline = NSBezierPath(rect: text ? mark.box.insetBy(dx: -4, dy: -6) : mark.box)
      if !text { outline.setLineDash([3, 3], count: 2, phase: 0) }
      NSColor.black.withAlphaComponent(0.6).setStroke()
      outline.stroke()
    }
    for (index, point) in mark.knobs.enumerated() {
      let d: CGFloat = text ? 13 : 6
      let box = CGRect(x: point.x - d / 2, y: point.y - d / 2, width: d, height: d)
      if (text && index == 4) || index == 8 {
        let ring = NSBezierPath(
          ovalIn: CGRect(x: point.x - 6, y: point.y - 6, width: 12, height: 12))
        accent.setFill()
        ring.fill()
        NSColor.white.setStroke()
        ring.stroke()
        let spiral = NSBezierPath()
        for i in 0...60 {
          let t = CGFloat(i) / 60
          let v = CGPoint(x: point.x + 4 * t * cos(t * 11), y: point.y + 4 * t * sin(t * 11))
          if i == 0 { spiral.move(to: v) } else { spiral.line(to: v) }
        }
        spiral.stroke()
      } else if text {
        accent.setFill()
        NSBezierPath(roundedRect: box, xRadius: 2, yRadius: 2).fill()
        let glyph = NSBezierPath()
        glyph.lineWidth = index == 2 ? 1.6 : 0.95
        glyph.lineCapStyle = .round
        glyph.lineJoinStyle = .round
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: point.x + x, y: point.y + y) }
        if index == 2 {
          for sign: CGFloat in [-1, 1] {
            glyph.move(to: at(-3, -3 * sign))
            glyph.line(to: at(3, 3 * sign))
          }
        } else {
          let slope: CGFloat = index == 0 ? 1 : -1
          glyph.move(to: at(-3, -3 * slope))
          glyph.line(to: at(3, 3 * slope))
          for sign: CGFloat in [-1, 1] {
            glyph.move(to: at(0.4 * sign, 3 * sign * slope))
            glyph.line(to: at(3 * sign, 3 * sign * slope))
            glyph.line(to: at(3 * sign, 0.4 * sign * slope))
          }
        }
        NSColor.white.setStroke()
        glyph.stroke()
      } else {
        NSColor.white.withAlphaComponent(0.6).setFill()
        NSColor.black.setStroke()
        box.fill()
        NSBezierPath(rect: box).stroke()
      }
    }
  }
  private func startEditing(at p: CGPoint) -> Bool {
    guard let tool else { return false }
    if let i = selected, marks.indices.contains(i) {
      let m = marks[i]
      let local = m.local(p)
      if let k = m.knobs.firstIndex(where: { hypot(local.x - $0.x, local.y - $0.y) < 7 }) {
        if m.kind == .text && k == 2 {
          checkpoint()
          marks.remove(at: i)
          selected = nil
        } else {
          drag = .edit(i, m, p, k)
        }
        needsDisplay = true
        return true
      }
    }
    if let i = marks.lastIndex(where: { mark in
      guard mark.kind == tool else { return false }
      if mark.kind == .text || mark.kind == .shape || mark.area {
        return mark.box.contains(mark.local(p))
      }
      if mark.kind == .arrow || mark.kind == .pen || mark.kind == .marker {
        let path = CGMutablePath()
        path.addLines(between: mark.points)
        return path.copy(
          strokingWithWidth: max(8, mark.width), lineCap: .round, lineJoin: .round, miterLimit: 1
        ).contains(p)
      }
      return false
    }) {
      selected = i
      syncOptions(marks[i])
      drag = .edit(i, marks[i], p, -1)
      needsDisplay = true
      return true
    }
    selected = nil
    return false
  }
  private func textScale(_ r: CGRect, _ start: CGPoint, _ p: CGPoint) -> CGFloat {
    // The corner handles sit outside the text. Measure travel against the glyph box.
    let radius = max(1, hypot(r.width + 4, r.height + 4) / 2)
    let delta = hypot(p.x - r.midX, p.y - r.midY) - hypot(start.x - r.midX, start.y - r.midY)
    return max(0, 1 + delta / radius)
  }
  private func edit(_ i: Int, _ m: Mark, _ start: CGPoint, _ p: CGPoint, _ k: Int, _ shift: Bool) {
    let r = m.box
    func rotation() -> CGFloat {
      let angle = atan2(p.y - r.midY, p.x - r.midX) - CGFloat.pi / 2
      let step = CGFloat.pi / 12
      return shift ? (angle / step).rounded() * step : angle
    }
    if k == -1 {
      let dx = min(region.maxX - r.maxX, max(region.minX - r.minX, p.x - start.x))
      let dy = min(region.maxY - r.maxY, max(region.minY - r.minY, p.y - start.y))
      marks[i].points = m.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
    } else if m.kind == .text {
      if k == 4 {
        marks[i].angle = rotation()
      } else {
        let scale = textScale(r, start, p)
        let size = min(300, max(6, m.font.pointSize * scale))
        marks[i].font = NSFontManager.shared.convert(m.font, toSize: size)
        marks[i].wrapWidth = region.width
        textLevel = size / 3.5
        let new = marks[i].box
        marks[i].points = [CGPoint(x: r.midX - new.width / 2, y: r.midY - new.height / 2)]
        if shift { marks[i].angle = 0 }
      }
    } else if m.kind == .arrow {
      marks[i].points[k] = p
    } else {
      if k == 8 {
        marks[i].angle = rotation()
        return
      }
      let p = m.local(p)
      let anchor = m.knobs[(k + 4) % 8]
      var end = CGPoint(x: k == 1 || k == 5 ? r.maxX : p.x, y: k == 3 || k == 7 ? r.maxY : p.y)
      if shift, k % 2 == 0, r.width > 0, r.height > 0 {
        let dx = p.x - anchor.x
        let dy = p.y - anchor.y
        let scale = max(0.01, min(abs(dx) / r.width, abs(dy) / r.height))
        end = CGPoint(
          x: anchor.x + (dx < 0 ? -1 : 1) * scale * r.width,
          y: anchor.y + (dy < 0 ? -1 : 1) * scale * r.height)
      }
      marks[i].points = [
        CGPoint(x: k == 1 || k == 5 ? r.minX : anchor.x, y: k == 3 || k == 7 ? r.minY : anchor.y),
        end,
      ]
      let center = CGPoint(x: marks[i].box.midX, y: marks[i].box.midY)
      let world = m.rotation.transform(center)
      marks[i].points = marks[i].points.map {
        CGPoint(x: $0.x + world.x - center.x, y: $0.y + world.y - center.y)
      }
    }
  }
  private func updateSelected() {
    guard let i = selected, marks.indices.contains(i), marks[i].kind == tool else { return }
    checkpoint()
    marks[i].ink = ink
    marks[i].width = thickness
    if tool == .text {
      let center = marks[i].box
      marks[i].font = textFont
      marks[i].wrapWidth = region.width
      let size = marks[i].box.size
      marks[i].points = [CGPoint(x: center.midX - size.width / 2, y: center.midY - size.height / 2)]
    }
    marks[i].outlined = outlined
    marks[i].oval = ellipse
    marks[i].style = lineStyle
    marks[i].smooth = smooth
    marks[i].blockSize = blockSize
    if tool == .shape { marks[i].area = rectangleMode.contains(.shape) }
    needsDisplay = true
  }
}

extension CaptureCanvas {
  private var helpFrame: CGRect { CGRect(x: 12, y: 12, width: 300, height: 211) }
  var helpRows: [([String], String)] {
    if region.isEmpty {
      return [
        ([], "拖动框选，或单击选取窗口"),
        (["⌘", "A"], "选取整个屏幕"), (["L"], "截取滚动内容"),
        ([",", "."], "回看最近的截图"), (["W", "A", "S", "D"], "移动指针 1 像素"),
        (["`", "/", "!"], "显示或隐藏截图中的指针"), (["⎋"], "退出截图"),
      ]
    }
    return [
      (["↩"], pinOnReturn ? "置顶贴图" : "复制选区"),
      (["⌘", "↩"], "放入暂存并识别文字"),
      (["⌘", "S"], "另存为"),
      pinOnReturn ? (["⌘", "C"], "复制选区") : (["⌘", "T"], "置顶贴图"),
      (["⇧", "⌘", "O"], "在本机识别选区文字"),
      (["←", "↑", "↓", "→"], "移动选区 1 像素"), (["⎋"], "退出截图"),
    ]
  }
  private func drawHelp() {
    let rect = helpFrame
    guard !rect.contains(pointer), bounds.contains(rect) else { return }
    IslandGlass.drawSurface(rect)
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor,
    ]
    for (index, row) in helpRows.enumerated() {
      let y = rect.maxY - 29 - CGFloat(index) * 28
      if row.0.isEmpty {
        (row.1 as NSString).draw(at: IslandGlass.pixelAligned(CGPoint(x: rect.minX + 16, y: y)),
          withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                           .foregroundColor: NSColor.labelColor])
        continue
      }
      for (offset, key) in row.0.reversed().enumerated() {
        let keyRect = CGRect(x: rect.minX + 79 - CGFloat(offset) * 21, y: y, width: 18, height: 17)
        if key != "/" {
          let keycap = NSBezierPath(roundedRect: keyRect, xRadius: 4, yRadius: 4)
          NSColor.controlBackgroundColor.setFill()
          keycap.fill()
          NSColor.separatorColor.setStroke()
          keycap.stroke()
        }
        let label = NSAttributedString(string: key, attributes: attributes)
        label.draw(at: IslandGlass.pixelAligned(CGPoint(x: keyRect.midX - label.size().width / 2, y: y + 1)))
      }
      (row.1 as NSString).draw(at: IslandGlass.pixelAligned(CGPoint(x: rect.minX + 112, y: y)), withAttributes: attributes)
    }
  }
}
