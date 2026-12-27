import AppKit
import ScreenCaptureKit

@MainActor
final class RecordingWindowPicker: NSObject, SCContentSharingPickerObserver {
  private var pending: CheckedContinuation<SCContentFilter?, Error>?

  func select() async throws -> SCContentFilter? {
    let picker = SCContentSharingPicker.shared
    let previous = picker.defaultConfiguration
    var options = SCContentSharingPickerConfiguration()
    options.allowedPickerModes = [.singleWindow]
    options.allowsChangingSelectedContent = false
    if let id = Bundle.main.bundleIdentifier { options.excludedBundleIDs = [id] }
    picker.defaultConfiguration = options
    picker.add(self)
    picker.isActive = true
    defer {
      picker.remove(self)
      picker.isActive = false
      picker.defaultConfiguration = previous
    }
    return try await withCheckedThrowingContinuation {
      pending = $0
      picker.present(using: .window)
    }
  }

  private func resolve(_ result: Result<SCContentFilter?, Error>) {
    let continuation = pending
    pending = nil
    continuation?.resume(with: result)
  }

  nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
    guard stream == nil else { return }
    Task { @MainActor in resolve(.success(nil)) }
  }

  nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
    didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
    guard stream == nil else { return }
    Task { @MainActor in resolve(.success(filter)) }
  }

  nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
    Task { @MainActor in resolve(.failure(error)) }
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
      let panel = SelectionPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
      panel.level = .screenSaver
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
      panel.backgroundColor = .clear
      panel.isOpaque = false
      panel.hasShadow = false
      panel.hidesOnDeactivate = false
      let overlay = RegionOverlay(frame: CGRect(origin: .zero, size: screen.frame.size))
      overlay.onSelect = { [weak self] rect in
        self?.complete(rect.map { Region(displayID: id, bounds: screen.frame, rect: $0) })
      }
      panel.contentView = overlay
      panel.setFrame(screen.frame, display: false)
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
    let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                      width: abs(a.x - b.x), height: abs(a.y - b.y)).integral.intersection(bounds)
    return rect.width >= 16 && rect.height >= 16 ? rect : nil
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
  private var region: CGRect? { didSet { needsDisplay = true } }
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
    let label = (region.map { "\(Int($0.width)) × \(Int($0.height))  ·  松开开始录屏" }
      ?? "拖动框选录屏区域  ·  Esc 取消") as NSString
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .medium),
                                               .foregroundColor: NSColor.labelColor]
    let size = label.size(withAttributes: attrs)
    let y = region.map { $0.minY > 52 ? $0.minY - 36 : min(bounds.maxY - 40, $0.maxY + 18) } ?? bounds.midY
    let x = min(bounds.width - size.width - 18, max(18, (region?.midX ?? bounds.midX) - size.width / 2))
    let box = CGRect(origin: CGPoint(x: x, y: y), size: size)
    NSColor.windowBackgroundColor.withAlphaComponent(0.96).setFill()
    NSBezierPath(roundedRect: box.insetBy(dx: -14, dy: -8), xRadius: 10, yRadius: 10).fill()
    label.draw(at: box.origin, withAttributes: attrs)
  }
}
