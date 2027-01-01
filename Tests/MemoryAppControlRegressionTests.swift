import AppKit

// Every resolver below returns a fixture or nil. A request must never reach
// Launch Services, even when an assertion about a rejected action fails.
private final class MemoryAppFixture: NSRunningApplication, @unchecked Sendable {
  var pid = pid_t.max - 1
  var launched: Date? = Date(timeIntervalSince1970: 1234)
  var policy = NSApplication.ActivationPolicy.regular
  var identifier = "test.memory.fixture"
  var url = URL(fileURLWithPath: "/Applications/IsletMemoryFixture.app")
  var exited = false
  var accepts = true
  var waitsForSave = false
  var normalCalls = 0
  var forceCalls = 0

  override var processIdentifier: pid_t { pid }
  override var launchDate: Date? { launched }
  override var activationPolicy: NSApplication.ActivationPolicy { policy }
  override var bundleIdentifier: String? { identifier }
  override var bundleURL: URL? { url }
  override var isTerminated: Bool { exited }
  override func isEqual(_ object: Any?) -> Bool { self === (object as? MemoryAppFixture) }
  override func terminate() -> Bool {
    normalCalls += 1
    exited = accepts && !waitsForSave
    return accepts
  }
  override func forceTerminate() -> Bool {
    forceCalls += 1
    exited = accepts
    return accepts
  }
}

@MainActor
func checkMemoryAppControl() async throws {
  typealias Control = MemoryAppControl
  let app = MemoryAppFixture()
  func eligible(_ path: String, id: String = "test.memory.fixture", user: uid_t = 501,
                owner: uid_t? = 501, regular: Bool = true, pid: pid_t = 80) -> Bool {
    Control.eligible(pid: pid, ownPID: 90, owner: owner, user: user, regular: regular,
                     bundleID: id, bundlePath: path, home: "/Users/Test")
  }
  let path = app.url.path
  precondition(eligible(path) && eligible("/Users/Test/Applications/Fixture.app"))
  precondition(!eligible(path, owner: 502) && !eligible(path, owner: nil))
  precondition(!eligible(path, user: 0, owner: 0) && !eligible(path, regular: false))
  for pid: pid_t in [-1, 0, 1, 90] { precondition(!eligible(path, pid: pid)) }
  for id in ["", "local.kyle.DropIsland", "com.apple.Finder", "com.apple.Dock",
             "com.apple.loginwindow", "com.apple.SystemUIServer", "com.apple.ControlCenter"] {
    precondition(!eligible(path, id: id))
  }
  for url in ["/System/Library/CoreServices/Fixture.app", "/Users/Other/Applications/Test.app",
              "/Applications/Test.app/Contents/Helper.app", "/Applications/Test.xpc"] {
    precondition(!eligible(url))
  }
  func capture() -> Control.Target? {
    Control.target(app, name: "Fixture", ownerOf: { _ in getuid() })
  }
  app.pid = getpid()
  precondition(capture() == nil)
  app.pid = pid_t.max - 1
  app.launched = nil
  precondition(capture() == nil)
  app.launched = Date(timeIntervalSince1970: 1234)
  print("PASS · memory actions protect system apps, helpers, other users, self and unknown launches")
  guard getuid() != 0 else { precondition(capture() == nil); return }
  let target = capture()!
  let replacement = MemoryAppFixture()
  var resolved: MemoryAppFixture? = replacement
  var owner: uid_t? = getuid()
  func send(_ mode: Control.Mode = .normal) async -> Control.Result {
    await Control.request(target, mode: mode, resolve: { pid in
      precondition(pid == target.pid)
      return resolved
    }, ownerOf: { _ in owner })
  }
  func expectUnavailable(line: UInt = #line) async {
    let result = await send(.forceConfirmed)
    precondition(result == .unavailable && app.forceCalls == 0 && replacement.forceCalls == 0,
                 "Stale application accepted at line \(line)")
  }
  await expectUnavailable()
  resolved = nil
  await expectUnavailable()
  resolved = app
  app.launched = target.launchedAt.addingTimeInterval(1)
  await expectUnavailable()
  app.launched = target.launchedAt
  app.pid -= 1
  await expectUnavailable()
  app.pid = target.pid
  app.policy = .accessory
  await expectUnavailable()
  app.policy = .regular
  owner = nil
  await expectUnavailable()
  owner = getuid() + 1
  await expectUnavailable()
  owner = getuid()
  app.exited = true
  await expectUnavailable()
  app.exited = false
  let cancelled = Task { @MainActor in await expectUnavailable() }
  cancelled.cancel()
  await cancelled.value
  precondition(app.normalCalls == 0 && replacement.normalCalls == 0)
  print("PASS · exit rejects reused PIDs, changed launches, policies, owners and cancelled requests")

  app.accepts = false
  let refused = await send()
  precondition(refused == .refused && app.normalCalls == 1 && app.forceCalls == 0)
  app.accepts = true
  app.waitsForSave = true
  let waiting = Task { @MainActor in await send() }
  for _ in 0..<100 where app.normalCalls < 2 { try await Task.sleep(for: .milliseconds(10)) }
  waiting.cancel()
  let pending = await waiting.value
  precondition(pending == .requested && !app.exited && app.normalCalls == 2 && app.forceCalls == 0)
  let forced = await send(.forceConfirmed)
  precondition(forced == .exited && app.exited && app.normalCalls == 2 && app.forceCalls == 1)
  let alreadyGone = await send(.forceConfirmed)
  precondition(alreadyGone == .unavailable && app.forceCalls == 1)
  let ordinary = MemoryAppFixture()
  let normal = Control.target(ordinary, name: "Fixture", ownerOf: { _ in getuid() })!
  let finished = await Control.request(normal, mode: .normal, resolve: { _ in ordinary },
                                       ownerOf: { _ in getuid() })
  precondition(finished == .exited && ordinary.normalCalls == 1 && ordinary.forceCalls == 0)
  print("PASS · simulated quit, refusal, pending saves and explicit force quit without automatic escalation")
}
