import AppKit

@MainActor
final class PinnedPictures {
  private(set) var windows: [Picture] = []

  @discardableResult
  func pin(_ image: NSImage) -> Bool {
    guard image.isValid, image.size.width > 0, image.size.height > 0,
      let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
    else { return false }
    let panel = Picture(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.isRestorable = false
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = true
    panel.title = "Islet 贴图"
    let view = NSImageView(image: image)
    view.imageScaling = .scaleProportionallyUpOrDown
    view.toolTip = "拖动移动 · 滚轮缩放 · 右键复制 · 双击关闭"
    panel.contentView = view
    panel.owner = self
    panel.resizeImage(on: screen, center: NSEvent.mouseLocation, factor: nil)
    windows.append(panel)
    panel.orderFrontRegardless()
    return true
  }

  func closeAll() {
    for window in windows { window.close() }
  }

  final class Picture: NSPanel {
    weak var owner: PinnedPictures?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    private var picture: NSImage? { (contentView as? NSImageView)?.image }

    override func close() {
      owner?.windows.removeAll { $0 === self }
      super.close()
    }

    func resizeImage(on screen: NSScreen, center: CGPoint, factor: CGFloat?) {
      guard let size = picture?.size else { return }
      let bounds = screen.visibleFrame.insetBy(dx: 6, dy: 6)
      let fit = min(bounds.width / size.width, bounds.height / size.height)
      let scale = factor.map { min(fit, max(32 / max(size.width, size.height), frame.width / size.width * $0)) }
        ?? min(1, fit * 0.72)
      let w = max(1, round(size.width * scale)), h = max(1, round(size.height * scale))
      let rect = CGRect(x: min(bounds.maxX - w, max(bounds.minX, center.x - w / 2)),
                        y: min(bounds.maxY - h, max(bounds.minY, center.y - h / 2)),
                        width: w, height: h)
      setFrame(rect, display: true)
    }

    @discardableResult
    func copyImage(to board: NSPasteboard) -> Bool {
      guard let picture else { return false }
      board.clearContents()
      return board.writeObjects([picture])
    }

    @objc private func copyPicture() { if !copyImage(to: .general) { NSSound.beep() } }
    @objc private func resetSize() {
      if let screen { resizeImage(on: screen, center: CGPoint(x: frame.midX, y: frame.midY), factor: nil) }
    }
    @objc private func dismissPicture() { close() }

    override func sendEvent(_ event: NSEvent) {
      switch event.type {
      case .leftMouseDown:
        if event.clickCount == 2 { close(); return }
        makeKeyAndOrderFront(nil)
        performDrag(with: event)
      case .scrollWheel:
        guard let screen else { return }
        let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.008 : 0.1)
        resizeImage(on: screen, center: CGPoint(x: frame.midX, y: frame.midY),
                    factor: exp(min(0.4, max(-0.4, delta))))
      case .rightMouseDown:
        guard let contentView else { return }
        let menu = NSMenu()
        for (title, action) in [("复制图片", #selector(copyPicture)), ("恢复大小", #selector(resetSize)),
                                ("关闭贴图", #selector(dismissPicture))] {
          menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        NSMenu.popUpContextMenu(menu, with: event, for: contentView)
      case .keyDown where event.keyCode == 53: close()
      case .keyDown where event.keyCode == 8 && event.modifierFlags.contains(.command): copyPicture()
      default: super.sendEvent(event)
      }
    }
  }
}
