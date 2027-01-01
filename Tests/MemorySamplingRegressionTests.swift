import SwiftUI

// The mock identity never comes from the workspace. Only the test process's
// own footprint is read after the fixture becomes eligible.
private final class SamplingApplication: NSRunningApplication, @unchecked Sendable {
  enum Change: CaseIterable { case exitDuringName, cancelDuringName, changePIDDuringIcon, prohibitDuringIcon }
  var change: Change?
  var iconReads = 0
  var policy = NSApplication.ActivationPolicy.prohibited
  var pid: pid_t = 0
  var exited = false
  let image = NSImage(size: NSSize(width: 8, height: 8))

  override var bundleURL: URL? { URL(filePath: "/Applications/Fixture.app") }
  override var localizedName: String? {
    if change == .exitDuringName { exited = true }
    if change == .cancelDuringName { withUnsafeCurrentTask { $0?.cancel() } }
    return "Fixture"
  }
  override var activationPolicy: NSApplication.ActivationPolicy { policy }
  override var processIdentifier: pid_t { pid }
  override var isTerminated: Bool { exited }
  override var icon: NSImage? {
    iconReads += 1
    if change == .changePIDDuringIcon { pid = -1 }
    if change == .prohibitDuringIcon { policy = .prohibited }
    return image
  }

  override func addObserver(_ observer: NSObject, forKeyPath keyPath: String,
                            options: NSKeyValueObservingOptions = [], context: UnsafeMutableRawPointer?) {
    preconditionFailure("Transient running applications must not be observed individually")
  }
}

private func checkSamplingApplications() async {
  weak var dropped: SamplingApplication?
  weak var closing: SamplingApplication?
  do {
    let sampler = MemorySampler()
    do {
      let app = SamplingApplication()
      dropped = app
      await sampler.reload([app])
      let inactive = await sampler.snapshot()
      precondition(inactive?.applications.isEmpty == true && inactive?.skipped == 0)
      app.pid = getpid()
      let prohibited = await sampler.snapshot()
      precondition(prohibited?.applications.isEmpty == true)
      app.policy = .regular
      let active = await sampler.snapshot()
      precondition(active?.applications.map(\.id) == [getpid()] && active?.applications.first?.icon === app.image)
      precondition(active?.applications.first?.name == "轻屿" && active?.applications.first?.searchName == "Islet")
      _ = await sampler.snapshot()
      precondition(app.iconReads == 1)
      app.exited = true
      let terminated = await sampler.snapshot()
      precondition(terminated?.applications.isEmpty == true)
    }
    await sampler.reload([])
    precondition(dropped == nil)
    do {
      let app = SamplingApplication()
      closing = app
      app.policy = .regular
      await sampler.reload([app])
      let pending = await sampler.snapshot()
      precondition(pending?.applications.isEmpty == true && pending?.skipped == 0)
      app.pid = getpid()
      let active = await sampler.snapshot()
      precondition(active?.applications.first?.icon === app.image)
    }
    withExtendedLifetime(sampler) { precondition(closing != nil) }
  }
  precondition(closing == nil)
  print("PASS · live eligibility and PID changes, exit, reload and release without per-app KVO")

  for change in SamplingApplication.Change.allCases {
    let app = SamplingApplication()
    app.pid = getpid()
    app.policy = .regular
    app.change = change
    let sampler = MemorySampler()
    await sampler.reload([app])
    let result = await Task { await sampler.snapshot() }.value
    if change == .cancelDuringName {
      precondition(result == nil && app.iconReads == 0)
    } else {
      precondition(result?.applications.isEmpty == true && result?.skipped == 0)
      precondition(app.iconReads == (change == .exitDuringName ? 0 : 1))
    }
  }
  print("PASS · no stale rows or extra icon queries after mid-lookup exit, PID change, policy change or cancellation")
}

// Keep the fixture off screen. Simulate only the window state AppKit reports
// to the reader. No real app list, display state or user session is changed.
@MainActor private final class SamplingPanel: NSPanel {
  var displayed = false
  var covered = false
  var minimized = false
  override var isVisible: Bool { displayed }
  override var isMiniaturized: Bool { minimized }
  override var occlusionState: NSWindow.OcclusionState { covered ? [] : [.visible] }

  func report() {
    NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
  }
}

@MainActor private func checkSamplingRestarts(_ panel: SamplingPanel, session: MemorySessionMonitor,
                                              screen: NotificationCenter) async throws {
  var starts = 0, stops = 0, published = 0
  var delayed = true
  var pending: CheckedContinuation<Void, Never>?
  defer { pending?.resume() }
  @MainActor func page(_ enabled: Bool) -> some View {
    Color.clear.memoryWindowTask(session: session, enabled: enabled) {
      starts += 1
      defer { stops += 1 }
      if delayed {
        await withCheckedContinuation { pending = $0 }
      } else {
        try? await Task.sleep(for: .seconds(60))
      }
      if !Task.isCancelled { published += 1 }
    }
  }
  let host = NSHostingView(rootView: page(true))
  panel.contentView = host
  host.layoutSubtreeIfNeeded()
  @MainActor func expect(_ started: Int, _ stopped: Int, line: UInt = #line) async throws {
    let limit = ContinuousClock.now + .seconds(3)
    while (starts < started || stops < stopped) && ContinuousClock.now < limit {
      try await Task.sleep(for: .milliseconds(10))
    }
    precondition(starts == started && stops == stopped && published == 0,
                 "Unexpected sampling task lifetime at line \(line)")
  }
  @MainActor func interrupt(_ burst: () -> Void) async throws {
    let before = starts
    // Queue a result immediately before the suspension. Both visibility
    // events arrive before the main actor can publish that result.
    let stale = pending!
    pending = nil
    stale.resume()
    burst()
    try await expect(before + 1, before)
  }
  try await expect(1, 0)
  try await interrupt {
    let (lock, unlock) = MemorySessionMonitor.lockEvents
    screen.post(name: lock, object: nil)
    screen.post(name: unlock, object: nil)
  }
  try await interrupt {
    panel.covered = true; panel.report()
    panel.covered = false; panel.report()
  }
  delayed = false
  try await interrupt {
    panel.displayed = false; panel.report()
    panel.displayed = true; panel.report()
  }
  host.rootView = page(false)
  host.layoutSubtreeIfNeeded()
  try await expect(4, 4)
  host.rootView = page(true)
  host.layoutSubtreeIfNeeded()
  try await expect(5, 4)
  panel.contentView = nil
  try await expect(5, 5)
  print("PASS · rapid lock, cover and reopen discard late results, cleanup and page removal cancel sampling")
}

@MainActor
func checkMemorySampling() async throws {
  let ranks = Dictionary(uniqueKeysWithValues: (-1...14).map { (pid_t($0), UInt64(15 - $0)) })
  var resolved = [pid_t]()
  let valid: [pid_t] = MemorySnapshot.top(ranks) { pid, _ in
    resolved.append(pid)
    return pid == 2 || pid == 9 ? nil : pid
  }
  precondition(valid == [1, 3, 4, 5, 6, 7, 8, 10, 11, 12])
  precondition(resolved == (1...12).map { pid_t($0) })
  let expanded: [pid_t] = MemorySnapshot.top(ranks, limit: ranks.count) { pid, _ in pid }
  precondition(expanded == (1...14).map { pid_t($0) })
  precondition(MemorySnapshot.top([-1: 1, 0: 2, 1: 0]).isEmpty)
  precondition(MemorySnapshot.displayName(" \tApp\n测试\u{202e} 名称\u{2028} ") == "App 测试 名称")
  precondition(MemorySnapshot.displayName("\u{0}\u{2066}\n") == nil)
  precondition(MemorySnapshot.displayName(String(repeating: "a", count: 300))?.count == 256)
  precondition(MemorySampler.mainBundle(URL(filePath: "/Applications/Fixture.app")))
  for path in ["/A.app/Contents/Helper.app", "/A.APP/contents/PlugIns/Test.app", "/A.xpc"] {
    precondition(!MemorySampler.mainBundle(URL(filePath: path)))
  }
  print("PASS · top ten valid app processes, bounded single-line names and helper exclusion")
  await checkSamplingApplications()

  let workspace = NotificationCenter(), screen = NotificationCenter()
  let session = MemorySessionMonitor(workspace: workspace, screen: screen)
  let (lock, unlock) = MemorySessionMonitor.lockEvents
  let late = MemorySessionMonitor(workspace: workspace, screen: screen, initialSession: { (true, false) })
  let switched = MemorySessionMonitor(workspace: workspace, screen: screen, initialSession: { (true, true) })
  precondition(!late.active && !switched.active && session.active)
  workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
  precondition(!late.active)
  screen.post(name: unlock, object: nil)
  precondition(late.active && !switched.active)
  workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
  precondition(late.active && switched.active && session.active)
  print("PASS · launch while locked waits for both unlock and the active user session")
  for event in [lock, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willSleepNotification,
                NSWorkspace.screensDidSleepNotification, NSWorkspace.didWakeNotification, unlock,
                NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.didWakeNotification] {
    let center = event == lock || event == unlock ? screen : workspace
    center.post(name: event, object: nil)
    precondition(!session.active)
  }
  workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
  precondition(session.active)

  let panel = SamplingPanel(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
  panel.isReleasedWhenClosed = false
  defer { panel.displayed = false; panel.contentView = nil }
  var changes = [Bool]()
  let host = NSHostingView(rootView: Color.clear.onMemoryWindowVisibilityChange(session: session) {
    changes.append($0)
  })
  panel.contentView = host
  host.layoutSubtreeIfNeeded()

  var expected = [Bool]()
  @MainActor func expect(_ value: Bool, line: UInt = #line) async throws {
    expected.append(value)
    panel.report()
    let limit = ContinuousClock.now + .seconds(3)
    while changes.count < expected.count && ContinuousClock.now < limit {
      try await Task.sleep(for: .milliseconds(10))
    }
    precondition(changes == expected,
                 "Unexpected memory sampling visibility at line \(line)")
  }
  try await expect(false)
  panel.displayed = true
  try await expect(true)
  panel.covered = true
  try await expect(false)
  panel.covered = false
  try await expect(true)
  panel.minimized = true
  try await expect(false)
  panel.minimized = false
  try await expect(true)
  panel.displayed = false
  try await expect(false)
  print("PASS · memory sampling pauses on occlusion, order-out, minimize, lock and overlapping sleep events")

  panel.displayed = true
  try await expect(true)
  workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
  try await expect(false)
  screen.post(name: lock, object: nil)
  var replacement = [Bool]()
  let next = NSHostingView(rootView: Color.clear.onMemoryWindowVisibilityChange(session: session) {
    replacement.append($0)
  })
  panel.contentView = next
  next.layoutSubtreeIfNeeded()
  let mounted = ContinuousClock.now + .seconds(3)
  while replacement.isEmpty && ContinuousClock.now < mounted { try await Task.sleep(for: .milliseconds(10)) }
  precondition(replacement == [false])
  workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
  panel.report()
  try await Task.sleep(for: .milliseconds(30))
  precondition(!session.active && replacement == [false])
  screen.post(name: unlock, object: nil)
  let visible = ContinuousClock.now + .seconds(3)
  while replacement.last != true && ContinuousClock.now < visible {
    try await Task.sleep(for: .milliseconds(10))
  }
  precondition(replacement == [false, true])
  print("PASS · replacement memory views remain suspended across screen wake until session unlock")
  try await checkSamplingRestarts(panel, session: session, screen: screen)
}
