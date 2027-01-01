import Combine
import SwiftUI

// A display can wake before the session is unlocked or becomes active.
// Keep only suspension reasons across page replacements, never app information.
@MainActor final class MemorySessionMonitor: NSObject {
  static let shared = MemorySessionMonitor(
    workspace: NSWorkspace.shared.notificationCenter, screen: DistributedNotificationCenter.default(),
    initialSession: { currentSession })
  static var currentSession: (locked: Bool, offConsole: Bool) {
    let session = CGSessionCopyCurrentDictionary() as NSDictionary?
    return (session?["CGSSessionScreenIsLocked"] as? Bool == true,
            session?[kCGSessionOnConsoleKey] as? Bool == false)
  }
  private static let workspaceEvents = [
    (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
    (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
    (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification),
  ]
  static let lockEvents = (Notification.Name("com.apple.screenIsLocked"),
                           Notification.Name("com.apple.screenIsUnlocked"))
  private var suspended = Set<Notification.Name>()
  @Published private(set) var active = true

  init(workspace: NotificationCenter, screen: NotificationCenter,
       initialSession: () -> (locked: Bool, offConsole: Bool) = { (false, false) }) {
    super.init()
    let update = #selector(receive(_:))
    for (pause, resume) in Self.workspaceEvents {
      for name in [pause, resume] {
        workspace.addObserver(self, selector: update, name: name, object: nil)
      }
    }
    let (lock, unlock) = Self.lockEvents
    for name in [lock, unlock] {
      if let distributed = screen as? DistributedNotificationCenter {
        distributed.addObserver(self, selector: update, name: name, object: nil,
                                suspensionBehavior: .deliverImmediately)
      } else {
        screen.addObserver(self, selector: update, name: name, object: nil)
      }
    }
    // A login item may start after a lock or user switch. Subscribe before
    // checking once so the next transition cannot be missed.
    let initial = initialSession()
    if initial.locked { suspended.insert(lock) }
    if initial.offConsole { suspended.insert(NSWorkspace.sessionDidResignActiveNotification) }
    active = suspended.isEmpty
  }

  @objc private func receive(_ note: Notification) {
    for (pause, resume) in Self.workspaceEvents + [Self.lockEvents] {
      if note.name == pause { suspended.insert(pause) }
      if note.name == resume { suspended.remove(pause) }
    }
    if active != suspended.isEmpty { active = suspended.isEmpty }
  }
}

extension View {
  func memoryWindowTask(session: MemorySessionMonitor? = nil, enabled: Bool = true, revision: Int = 0,
                        priority: TaskPriority = .userInitiated,
                        changed: @escaping @MainActor (Bool) -> Void = { _ in },
                        _ action: @escaping @MainActor () async -> Void) -> some View {
    modifier(MemoryWindowTask(session: session ?? .shared, enabled: enabled, revision: revision,
      priority: priority, changed: changed, action: action))
  }

  func onMemoryWindowVisibilityChange(session: MemorySessionMonitor? = nil,
                                      _ changed: @escaping @MainActor (Bool) -> Void) -> some View {
    background(MemoryWindowReader(session: session ?? .shared, changed: changed)
      .allowsHitTesting(false).accessibilityHidden(true))
    .onDisappear { changed(false) }
  }
}

// A hide and reopen can be delivered in one SwiftUI update. Cancel at the
// event itself so an already queued sample can't populate the reopened panel.
private struct MemoryWindowTask: ViewModifier {
  @MainActor private final class Activity {
    var visible = false
    var task: Task<Void, Never>?
    deinit { task?.cancel() }
  }

  @State private var activity = Activity()
  let session: MemorySessionMonitor
  let enabled: Bool
  let revision: Int
  let priority: TaskPriority
  let changed: @MainActor (Bool) -> Void
  let action: @MainActor () async -> Void

  func body(content: Content) -> some View {
    content.onMemoryWindowVisibilityChange(session: session) { visible in
      activity.visible = visible
      update()
      changed(visible)
    }.onChange(of: enabled) { update() }
      .onChange(of: revision) {
        activity.task?.cancel()
        activity.task = nil
        update()
      }
  }

  private func update() {
    guard enabled && activity.visible else {
      activity.task?.cancel()
      activity.task = nil
      return
    }
    guard activity.task == nil else { return }
    activity.task = Task(priority: priority) { [action] in
      guard !Task.isCancelled else { return }
      await action()
    }
  }
}

// An ordered-out NSPanel can retain its hosting view. SwiftUI's onDisappear
// alone cannot stop a task when the app is hidden or the panel is covered.
private struct MemoryWindowReader: NSViewRepresentable {
  let session: MemorySessionMonitor
  let changed: @MainActor (Bool) -> Void

  func makeNSView(context: Context) -> Monitor { Monitor(frame: .zero) }

  func updateNSView(_ view: Monitor, context: Context) {
    view.changed = changed
    view.observe(session)
  }

  static func dismantleNSView(_ view: Monitor, coordinator: ()) {
    view.changed = nil
    view.stopObserving()
  }

  final class Monitor: NSView {
    private static let windowEvents = [
      NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
      NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification,
    ]
    private static let appEvents = [NSApplication.didHideNotification, NSApplication.didUnhideNotification]

    var changed: (@MainActor (Bool) -> Void)?
    private var session: MemorySessionMonitor?
    private var subscription: AnyCancellable?
    private var delivered: Bool?
    private var scheduled = false

    func observe(_ session: MemorySessionMonitor) {
      guard self.session !== session else { return }
      self.session = session
      subscription = session.$active.sink { [weak self] active in self?.scheduleRefresh(pause: !active) }
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      for name in Self.windowEvents + Self.appEvents {
        NotificationCenter.default.removeObserver(self, name: name, object: nil)
      }
      delivered = nil
      defer { scheduleRefresh() }
      guard let window else { return }
      let update = #selector(receive(_:))
      for name in Self.windowEvents {
        NotificationCenter.default.addObserver(self, selector: update, name: name, object: window)
      }
      for name in Self.appEvents {
        NotificationCenter.default.addObserver(self, selector: update, name: name, object: NSApp)
      }
    }

    func stopObserving() {
      for name in Self.windowEvents + Self.appEvents {
        NotificationCenter.default.removeObserver(self, name: name, object: nil)
      }
      subscription = nil
      session = nil
    }

    override func viewDidHide() { super.viewDidHide(); scheduleRefresh(pause: true) }
    override func viewDidUnhide() { super.viewDidUnhide(); scheduleRefresh() }

    @objc private func receive(_ note: Notification) {
      scheduleRefresh(pause: note.name == NSWindow.willCloseNotification || !visible)
    }

    private var visible: Bool {
      session?.active == true && !NSApp.isHidden && !isHiddenOrHasHiddenAncestor
        && window?.isVisible == true && window?.isMiniaturized == false
        && window?.occlusionState.contains(.visible) == true
    }

    func scheduleRefresh(pause: Bool = false) {
      // A wake or reopen may already be queued behind the suspension event.
      if pause && delivered == true {
        delivered = false
        changed?(false)
      }
      guard !scheduled else { return }
      scheduled = true
      // Read the current window after AppKit and SwiftUI finish updating it.
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        scheduled = false
        let active = visible
        guard delivered != active else { return }
        delivered = active
        changed?(active)
      }
    }
  }
}
