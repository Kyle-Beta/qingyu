import AppKit
import ScreenCaptureKit

final class RecordingWindowPicker: NSObject, SCContentSharingPickerObserver {
  // Keep the picker-issued filter intact. Callbacks may arrive on any queue,
  // so publish the first result under lock and resume with a signal only.
  private let lock = NSLock()
  private var pending: CheckedContinuation<Void, Never>?
  private var selection: Result<SCContentFilter?, Error>?

  @MainActor func select() async throws -> SCContentFilter? {
    let picker = SCContentSharingPicker.shared
    let previous = picker.defaultConfiguration
    var options = SCContentSharingPickerConfiguration()
    options.allowedPickerModes = [.singleWindow]
    options.allowsChangingSelectedContent = false
    if let id = Bundle.main.bundleIdentifier { options.excludedBundleIDs = [id] }
    picker.defaultConfiguration = options
    defer {
      picker.remove(self)
      picker.isActive = false
      picker.defaultConfiguration = previous
    }
    return try await awaitSelection {
      picker.add(self)
      picker.isActive = true
      picker.present(using: .window)
    }
  }

  // Register the continuation before activation can report a startup error.
  @MainActor func awaitSelection(_ present: () -> Void) async throws -> SCContentFilter? {
    await withCheckedContinuation { continuation in
      lock.withLock { pending = continuation }
      present()
    }
    return try lock.withLock {
      defer { selection = nil }
      return try selection?.get()
    }
  }

  private func resolve(_ result: Result<SCContentFilter?, Error>) {
    let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
      guard let pending else { return nil }
      self.pending = nil
      selection = result
      return pending
    }
    continuation?.resume()
  }

  func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
    guard stream == nil else { return }
    resolve(.success(nil))
  }

  func contentSharingPicker(_ picker: SCContentSharingPicker,
    didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
    guard stream == nil else { return }
    resolve(.success(filter))
  }

  func contentSharingPickerStartDidFailWithError(_ error: Error) {
    resolve(.failure(error))
  }
}

@MainActor
final class RecordingRegionPicker: NSObject {
  struct Region {
    let displayID: CGDirectDisplayID
    let bounds: CGRect
    let rect: CGRect
  }
  private var panels: [NSPanel] = []
  private var pending: CheckedContinuation<Region?, Never>?

  func select() async -> Region? {
    for screen in NSScreen.screens {
      guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 else { continue }
      let bounds = screen.frame
      let panel = SelectionPanel(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
      panel.level = .screenSaver
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
      panel.backgroundColor = .clear
      panel.isOpaque = false
      panel.hasShadow = false
      panel.hidesOnDeactivate = false
      let overlay = RegionOverlay(frame: CGRect(origin: .zero, size: bounds.size))
      overlay.onSelect = { [weak self] rect in
        self?.complete(rect.map { Region(displayID: id, bounds: bounds, rect: $0) })
      }
      panel.contentView = overlay
      panel.setFrame(bounds, display: false)
      panels.append(panel)
    }
    guard !panels.isEmpty else { return nil }
    NotificationCenter.default.addObserver(self, selector: #selector(cancelSelection),
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    defer {
      NotificationCenter.default.removeObserver(self)
      panels.forEach { $0.orderOut(nil) }
      panels.removeAll()
    }
    return await withCheckedContinuation {
      pending = $0
      for panel in panels { panel.orderFrontRegardless() }
      let active = panels.first { $0.frame.contains(NSEvent.mouseLocation) } ?? panels[0]
      active.makeKey()
      active.makeFirstResponder(active.contentView)
    }
  }

  @objc private func cancelSelection() { complete(nil) }

  private func complete(_ region: Region?) {
    let continuation = pending
    pending = nil
    continuation?.resume(returning: region)
  }

  // The flipped overlay and SCStream sourceRect both use display-local points.
  static func selection(from a: CGPoint, to b: CGPoint, in bounds: CGRect) -> CGRect? {
    guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { return nil }
    let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                      width: abs(a.x - b.x), height: abs(a.y - b.y)).integral.intersection(bounds)
    return valid(rect, in: bounds) ? rect : nil
  }

  static func valid(_ rect: CGRect, in bounds: CGRect) -> Bool {
    rect.origin.x.isFinite && rect.origin.y.isFinite && rect.size.width.isFinite && rect.size.height.isFinite &&
      rect.size.width >= 16 && rect.size.height >= 16 && bounds.contains(rect)
  }

  // The common interior stays transparent. Only repaint changed edge strips,
  // with a small margin for the two-point outline and antialiasing.
  static func selectionDamage(from old: CGRect?, to new: CGRect?) -> [CGRect] {
    guard old != new else { return [] }
    guard let old, let new, old.intersects(new) else {
      return [old, new].compactMap { $0?.insetBy(dx: -3, dy: -3) }
    }
    let outer = old.union(new)
    let edges: [(CGRectEdge, CGFloat)] = [
      (.minXEdge, abs(old.minX - new.minX)), (.maxXEdge, abs(old.maxX - new.maxX)),
      (.minYEdge, abs(old.minY - new.minY)), (.maxYEdge, abs(old.maxY - new.maxY)),
    ]
    return edges.compactMap { edge, distance in
      guard distance > 0 else { return nil }
      return outer.divided(atDistance: distance, from: edge).slice.insetBy(dx: -3, dy: -3)
    }
  }
}

private final class SelectionPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 { (contentView as? RegionOverlay)?.onSelect?(nil) }
    else { super.keyDown(with: event) }
  }
}

private final class RegionOverlay: NSView {
  var onSelect: ((CGRect?) -> Void)?
  private var anchor: CGPoint?
  private var region: CGRect? {
    didSet {
      guard oldValue != region else { return }
      for strip in RecordingRegionPicker.selectionDamage(from: oldValue, to: region) { setNeedsDisplay(strip) }
      let previous = badge.box
      badge = makeBadge(region)
      if previous != badge.box { setNeedsDisplay(previous.insetBy(dx: -15, dy: -9)) }
      setNeedsDisplay(badge.box.insetBy(dx: -15, dy: -9))
    }
  }
  private let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .medium),
                                                     .foregroundColor: NSColor.labelColor]
  private lazy var badge = makeBadge(nil)
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
  override func cancelOperation(_ sender: Any?) { onSelect?(nil) }
  override func rightMouseDown(with event: NSEvent) { onSelect?(nil) }
  override func mouseDown(with event: NSEvent) {
    anchor = convert(event.locationInWindow, from: nil)
    region = nil
  }
  override func mouseDragged(with event: NSEvent) {
    guard let anchor else { return }
    region = RecordingRegionPicker.selection(from: anchor, to: convert(event.locationInWindow, from: nil), in: bounds)
  }
  override func mouseUp(with event: NSEvent) {
    mouseDragged(with: event)
    anchor = nil
    if let region { onSelect?(region) }
  }

  override func draw(_ dirtyRect: NSRect) {
    let mask = NSBezierPath(rect: bounds)
    mask.windingRule = .evenOdd
    if let region { mask.appendRect(region) }
    NSColor.black.withAlphaComponent(0.40).setFill()
    mask.fill()
    if let region {
      ButtonTheme.current.nsColor.setStroke()
      let outline = NSBezierPath(rect: region.insetBy(dx: -1, dy: -1))
      outline.lineWidth = 2
      outline.stroke()
    }
    NSColor.windowBackgroundColor.withAlphaComponent(0.96).setFill()
    NSBezierPath(roundedRect: badge.box.insetBy(dx: -14, dy: -8), xRadius: 10, yRadius: 10).fill()
    badge.label.draw(at: badge.box.origin, withAttributes: attrs)
  }

  private func makeBadge(_ region: CGRect?) -> (label: NSString, box: CGRect) {
    let label = (region.map { "\(Int($0.width)) × \(Int($0.height))  ·  松开开始录屏" }
      ?? "拖动框选录屏区域  ·  Esc 取消") as NSString
    let size = label.size(withAttributes: attrs)
    let y = region.map { $0.minY > 52 ? $0.minY - 36 : min(bounds.maxY - 40, $0.maxY + 18) } ?? bounds.midY
    let x = min(bounds.width - size.width - 18, max(18, (region?.midX ?? bounds.midX) - size.width / 2))
    return (label, CGRect(origin: CGPoint(x: x, y: y), size: size))
  }
}
