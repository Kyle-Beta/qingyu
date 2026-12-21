import AppKit
import SwiftUI

/// This window never takes the keyboard away from history or its search field.
@MainActor
final class ClipPicturePanel {
  private final class Picture: NSPanel {
    var dismiss = {}
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func sendEvent(_ event: NSEvent) {
      if event.type == .leftMouseDown {
        dismiss()
        return
      }
      super.sendEvent(event)
    }
  }

  private var panel: Picture?
  private(set) var currentID: UUID?

  func contains(_ point: NSPoint) -> Bool {
    guard let panel, panel.isVisible else { return false }
    return panel.frame.contains(point)
  }

  @discardableResult
  func close() -> Bool {
    guard let panel else { return false }
    panel.parent?.removeChildWindow(panel)
    panel.orderOut(nil)
    panel.contentView = nil
    self.panel = nil
    currentID = nil
    return true
  }

  func show(_ item: ClipItem, above strip: NSWindow) {
    guard let display = strip.screen, let thumb = item.thumbnail, item.isImagePreview else {
      return
    }
    let y = strip.frame.maxY + 12
    let height = min(720, display.visibleFrame.maxY - y - 12)
    guard height > 120 else { return }
    let aspect = thumb.size.width / max(1, thumb.size.height)
    let width = min(display.frame.width - 32, 980, max(390, (height - 62) * aspect + 26))
    let viewHeight = min(height, max(180, (width - 26) / max(0.001, aspect) + 62))
    let frame = NSRect(
      x: floor(display.frame.midX - width / 2), y: y, width: floor(width), height: floor(viewHeight)
    )
    let host = NSHostingView(rootView: ClipImagePreview(item: item))
    host.sizingOptions = []
    let window =
      panel
      ?? Picture(
        contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered, defer: false)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = true
    window.level = strip.level
    window.hidesOnDeactivate = false
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    window.title = "剪贴板图片预览"
    window.dismiss = { [weak self] in self?.close() }
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    window.contentView = host
    window.setFrame(frame, display: true)
    if window.parent == nil { strip.addChildWindow(window, ordered: .above) }
    currentID = item.id
    panel = window
    window.orderFrontRegardless()
  }
}
