import SwiftUI

/// The same content is used by transient receipts and clickable task alerts.
struct NoticeBanner: View {
  let title: String
  let message: String

  var body: some View {
    HStack(spacing: 10) {
      Image(nsImage: NSApp.applicationIconImage)
        .resizable().scaledToFit().frame(width: 44, height: 44)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 3) {
        Text(verbatim: title)
          .font(.system(size: 13, weight: .semibold)).lineLimit(1)
        Text(verbatim: message)
          .font(.system(size: 13)).lineLimit(2).truncationMode(.tail)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.leading, 12).padding(.trailing, 16)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .foregroundStyle(Color(nsColor: .labelColor))
    .accessibilityElement(children: .combine)
  }
}

/// One non-activating banner per desktop. A new receipt replaces the previous
/// one without making it part of the user's notification history.
@MainActor
final class BriefNotice {
  enum Kind: String {
    case paste = "剪贴板", memory = "轻屿缓存", split = "窗口分屏", shelf = "暂存", drop = "摇晃投送"
  }

  weak var desktop: Desktop?
  var suspended = false {
    didSet { if suspended { dismiss() } }
  }
  private(set) var panel: NSPanel?
  private(set) var kind: Kind?
  private var expiry: Task<Void, Never>?
  var isVisible: Bool { panel?.isVisible == true }

  static func frame(in visible: NSRect, avoiding obstacle: NSRect? = nil) -> NSRect {
    let inset = min(14, visible.width / 4, visible.height / 4)
    let area = visible.insetBy(dx: inset, dy: inset)
    let size = NSSize(width: min(336, area.width), height: min(72, area.height))
    var rect = NSRect(x: area.maxX - size.width, y: area.maxY - size.height,
                      width: size.width, height: size.height)
    if let obstacle, rect.intersects(obstacle) {
      rect.origin.y = max(area.minY, obstacle.minY - 10 - size.height)
    }
    return rect
  }

  static func area(on screen: NSScreen) -> NSRect {
    var visible = screen.visibleFrame
    visible.size.height = min(visible.maxY, screen.frame.maxY - screen.safeAreaInsets.top) - visible.minY
    return visible
  }

  private func frame(on screen: NSScreen) -> NSRect {
    Self.frame(in: Self.area(on: screen), avoiding: desktop?.noticeObstacle)
  }

  func reposition() {
    guard let panel, let screen = panel.screen else { return }
    if desktop?.model.quiet == true { dismiss(); return }
    let rect = frame(on: screen)
    if panel.frame != rect { panel.setFrame(rect, display: true) }
  }

  func dismiss(_ source: Kind? = nil) {
    guard source == nil || source == kind else { return }
    expiry?.cancel()
    expiry = nil
    panel?.orderOut(nil)
    panel = nil
    kind = nil
  }

  @discardableResult
  func show(_ message: String, for source: Kind, duration: TimeInterval = 2, on display: NSScreen? = nil) -> Bool {
    guard let desktop, !message.isEmpty, !suspended, !NSApp.isHidden else { return false }
    let model = desktop.model
    guard !model.quiet, !model.sharing,
      let screen = display ?? (source == .shelf ? model.preferredScreen : nil)
        ?? WindowLayout.display(at: NSEvent.mouseLocation, in: NSScreen.screens, frame: \.frame)
        ?? NSScreen.main,
      source != .shelf || !desktop.obscured(screen)
    else { return false }

    let rect = frame(on: screen)
    let replacing = isVisible
    dismiss()
    let window = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: false)
    window.title = "Islet · " + source.rawValue
    window.level = .floating
    window.animationBehavior = .none
    window.hidesOnDeactivate = false
    window.ignoresMouseEvents = true
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = true
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
    let container = NSView(frame: NSRect(origin: .zero, size: rect.size))
    container.addGlass(radius: 20)
    let host = NSHostingView(rootView: NoticeBanner(title: window.title, message: message))
    host.sizingOptions = []
    host.frame = container.bounds
    host.autoresizingMask = [.width, .height]
    container.addSubview(host)
    window.contentView = container
    panel = window
    kind = source
    if !replacing { Self.animateIn(window, model: model) }
    window.orderFrontRegardless()
    expiry = Task { [weak self, weak window] in
      do { try await Task.sleep(for: .seconds(duration)) } catch { return }
      guard let self, let window, self.panel === window else { return }
      if let model = self.desktop?.model, model.motion,
        !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        let fade = 0.14 / model.profile.speed
        await NSAnimationContext.runAnimationGroup { context in
          context.duration = fade
          window.animator().alphaValue = 0
        }
        guard !Task.isCancelled, self.panel === window else { return }
      }
      self.dismiss()
    }
    return true
  }

  static func animateIn(_ window: NSWindow, model: Model) {
    guard model.motion, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
      let view = window.contentView else { return }
    view.wantsLayer = true
    let slide = CABasicAnimation(keyPath: "transform.translation.x")
    slide.fromValue = view.bounds.width
    slide.toValue = 0
    slide.duration = 0.25 / model.profile.speed
    slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.18, 0.84, 0.27, 1)
    view.layer?.add(slide, forKey: "noticeIn")
  }
}
