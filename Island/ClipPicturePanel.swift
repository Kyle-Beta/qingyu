import AppKit
import SwiftUI

/// This window never takes the keyboard away from history or its search field.
@MainActor
final class ClipPicturePanel {
  private final class Picture: NSPanel {
    var dismiss = {}
    var dismissOnClick = true
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func sendEvent(_ event: NSEvent) {
      if dismissOnClick && event.type == .leftMouseDown {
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
    // An ordered strip can briefly have no screen during a display or Space transition.
    guard item.canPreview, let display = strip.screen ?? NSScreen.screens.first(where: {
      $0.frame.contains(CGPoint(x: strip.frame.midX, y: strip.frame.midY))
    }) else {
      return
    }
    let y = strip.frame.maxY + 12
    let height = min(720, display.visibleFrame.maxY - y - 12)
    guard height > 120 else { return }
    let width: CGFloat
    let viewHeight: CGFloat
    let content: NSView
    if item.isImagePreview, let thumb = item.thumbnail {
      let aspect = thumb.size.width / max(1, thumb.size.height)
      width = min(display.frame.width - 32, 980, item.isLongImagePreview ? 760 : max(390, (height - 62) * aspect + 26))
      viewHeight = min(height, max(180, (width - 26) / max(0.001, aspect) + 62))
      let host = NSHostingView(rootView: ClipImagePreview(item: item))
      host.sizingOptions = []
      content = host
    } else {
      width = min(display.visibleFrame.width - 32, 760)
      viewHeight = min(height, 480)
      let scroll = NSTextView.scrollableTextView()
      scroll.borderType = .noBorder
      scroll.drawsBackground = true
      scroll.backgroundColor = .textBackgroundColor
      scroll.hasVerticalScroller = false
      scroll.hasHorizontalScroller = false
      scroll.frame = NSRect(x: 0, y: 0, width: width, height: viewHeight)
      guard let text = scroll.documentView as? NSTextView else { return }
      text.isEditable = false
      text.isSelectable = false
      text.textContainerInset = NSSize(width: 18, height: 18)
      text.font = item.suggestion == .code || item.suggestion == .json
        ? .monospacedSystemFont(ofSize: 14, weight: .regular) : .systemFont(ofSize: 16)
      text.drawsBackground = false
      text.textColor = .textColor
      if case .files(let urls) = item.payload {
        // Display only paths already recorded. Preview never opens a file or
        // asks Finder to resolve an alias or mount a remote location.
        text.string = urls.map(\.path).joined(separator: "\n")
        text.setAccessibilityLabel("文件路径")
      } else {
        text.string = item.searchable
        text.setAccessibilityLabel("剪贴板全文")
      }
      scroll.wantsLayer = true
      scroll.layer?.cornerRadius = 14
      scroll.layer?.masksToBounds = true
      content = scroll
    }
    let frame = NSRect(
      x: floor(display.frame.midX - width / 2), y: y, width: floor(width), height: floor(viewHeight)
    )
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
    window.title = item.isImagePreview ? "剪贴板图片预览" : item.kind == .files ? "文件路径" : "剪贴板全文预览"
    window.dismissOnClick = item.isImagePreview && !item.isLongImagePreview
    window.dismiss = { [weak self] in self?.close() }
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    window.contentView = content
    window.setFrame(frame, display: true)
    if window.parent !== strip {
      window.parent?.removeChildWindow(window)
      strip.addChildWindow(window, ordered: .above)
    }
    currentID = item.id
    panel = window
    window.orderFrontRegardless()
  }
}
