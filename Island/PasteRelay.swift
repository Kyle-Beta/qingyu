import AppKit
import SwiftUI

/// Keeps focus restoration separate from the clipboard transaction. A later user
/// copy, another activation or a new history session cancels any pending paste.
@MainActor
final class PasteRelay {
  private var token = 0
  private let notice = BriefNotice()
  static var allowed: Bool { CGPreflightPostEventAccess() }

  static func requestAccess() {
    guard !allowed else { return }
    _ = CGRequestPostEventAccess()
    if !allowed,
      let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    {
      NSWorkspace.shared.open(url)
    }
  }

  func reset() {
    token += 1
    notice.dismiss()
  }

  func restore(_ recipient: NSRunningApplication?) {
    guard let recipient, !recipient.isTerminated, recipient != .current,
      NSWorkspace.shared.frontmostApplication == .current
    else { return }
    NSApp.yieldActivation(to: recipient)
    recipient.activate(options: [])
  }

  func deliver(to recipient: NSRunningApplication?, change: Int, paste: Bool) {
    reset()
    let session = token
    restore(recipient)
    guard paste, let recipient, !recipient.isTerminated, recipient != .current, Self.allowed
    else {
      notice.show("已复制，按 ⌘V 粘贴")
      return
    }
    attempt(recipient, session, change, 0)
  }

  private func attempt(_ app: NSRunningApplication, _ session: Int, _ change: Int, _ step: Int) {
    DispatchQueue.main.asyncAfter(deadline: .now() + (step == 0 ? 0.10 : 0.035)) { [weak self] in
      guard let self, self.token == session, NSPasteboard.general.changeCount == change else {
        return
      }
      let current = NSWorkspace.shared.frontmostApplication
      let held = NSEvent.modifierFlags.intersection([.shift, .option, .control])
      if step < 18 && (current == .current || current == nil || (current == app && !held.isEmpty)) {
        self.attempt(app, session, change, step + 1)
        return
      }
      guard !app.isTerminated, current == app, app.isActive, held.isEmpty, Self.allowed,
        let source = CGEventSource(stateID: .combinedSessionState),
        let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
        let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
      else {
        self.notice.show("已复制，回到原应用后按 ⌘V 粘贴")
        return
      }
      down.flags = .maskCommand
      up.flags = .maskCommand
      down.postToPid(app.processIdentifier)
      up.postToPid(app.processIdentifier)
    }
  }
}

/// Short, non-activating feedback for actions that should leave focus alone.
@MainActor
final class BriefNotice {
  private var notice: NSPanel?
  var isVisible: Bool { notice?.isVisible == true }

  func dismiss() {
    notice?.orderOut(nil)
    notice = nil
  }

  func show(_ message: String, symbol: String = "checkmark.circle.fill", duration: TimeInterval = 1.4) {
    dismiss()
    guard
      let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
        ?? NSScreen.main
    else { return }
    let host = NSHostingView(
      rootView: Label(message, systemImage: symbol)
        .font(.system(size: 14, weight: .medium)).padding(.horizontal, 19).padding(.vertical, 12)
        .background(.regularMaterial, in: Capsule()).fixedSize())
    let size = host.fittingSize
    let frame = NSRect(
      x: floor(screen.visibleFrame.midX - size.width / 2),
      y: screen.visibleFrame.minY + 24, width: size.width, height: size.height)
    let panel = NSPanel(
      contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.ignoresMouseEvents = true
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.contentView = host
    panel.orderFrontRegardless()
    notice = panel
    DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self, weak panel] in
      panel?.orderOut(nil)
      if self?.notice === panel { self?.notice = nil }
    }
  }
}
