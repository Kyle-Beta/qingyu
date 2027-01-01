import AppKit

// Fake launch records and entirely synthetic VM samples. Even a regression
// in the dispatch path cannot reach a real application through this resolver.
private final class BatchAppFixture: NSRunningApplication, @unchecked Sendable {
  var pid = pid_t.max - 1
  var launched = Date(timeIntervalSince1970: 1234)
  var waits = false
  var accepts = true
  var exited = false
  var requests = 0
  override var processIdentifier: pid_t { pid }
  override var launchDate: Date? { launched }
  override var activationPolicy: NSApplication.ActivationPolicy { .regular }
  override var bundleIdentifier: String? { "test.batch.quit" }
  override var bundleURL: URL? { URL(fileURLWithPath: "/Applications/BatchTest.app") }
  override var isTerminated: Bool { exited }
  override func isEqual(_ other: Any?) -> Bool { self === other as? BatchAppFixture }
  override func terminate() -> Bool {
    requests += 1
    exited = accepts && !waits
    return accepts
  }
  override func forceTerminate() -> Bool { preconditionFailure("Unexpected batch force quit") }
}

@MainActor
func checkMemoryBatchExit() async throws {
  guard getuid() != 0 else { return }
  typealias Batch = MemoryBatchExit
  let apps = (1...8).map { index in
    let app = BatchAppFixture()
    app.pid = .max - pid_t(index)
    return app
  }
  let targets = apps.map {
    MemoryAppControl.target($0, name: "Fixture", ownerOf: { _ in getuid() })!
  }
  let replacement = BatchAppFixture()
  replacement.pid = apps[4].pid
  func resolve(_ pid: pid_t) -> NSRunningApplication? {
    pid == replacement.pid ? replacement : apps.first { $0.pid == pid }
  }
  func owner(_ pid: pid_t) -> uid_t? { pid == apps[5].pid ? nil : getuid() }
  apps[0].waits = true
  apps[1].waits = true
  apps[2].accepts = false
  apps[3].launched.addTimeInterval(1)
  apps[6].exited = true
  var readings: [UInt64?] = [100, 300, 9000, 290]
  var polls = 0
  let report = await Batch.run(targets + [targets[0]], resolve: resolve, ownerOf: owner, available: {
    if readings.count == 4 { precondition(apps.allSatisfy { $0.requests == 0 }) }
    return readings.removeFirst()
  }, pause: { delay in
    // All sends precede the first wait, even with multiple save dialogs.
    precondition(apps.map(\.requests) == [1, 1, 1, 0, 0, 0, 0, 1])
    if delay == .milliseconds(200) {
      polls += 1
      if polls == 3 { apps[0].exited = true }
    }
  })
  precondition(report?.outcomes.map(\.result) == [.exited, .requested, .refused, .unavailable,
                                                   .unavailable, .unavailable, .unavailable, .exited])
  precondition(report?.outcomes.map(\.target) == targets && replacement.requests == 0)
  precondition(report?.before == 100 && report?.after == 300 && readings.isEmpty && polls == 20)
  print("PASS · selected instances only, one quit each, shared save timeout and median system memory")

  let pending = await Batch.run([targets[1]], resolve: resolve, ownerOf: owner,
                                available: { 700 }, pause: { _ in })
  precondition(pending?.outcomes.first?.result == .requested && pending?.after == nil)
  for samples: [UInt64?] in [[nil, 500, 500, 500], [500, nil, 600, 600], [500, 250, 270, 260]] {
    apps[7].exited = false
    readings = samples
    let value = await Batch.run([targets[7]], resolve: resolve, ownerOf: owner,
                                available: { readings.removeFirst() }, pause: { _ in })
    precondition(value?.before == samples[0])
    precondition(value?.after == (samples[1] == nil ? nil : samples[3]))
  }
  let previous = apps[1].requests
  let cancelled = Task { @MainActor in
    await Batch.run([targets[1]], resolve: resolve, ownerOf: owner, available: { 1 }, pause: { _ in })
  }
  cancelled.cancel()
  let none = await cancelled.value
  precondition(none == nil && apps[1].requests == previous)
  let stopped = await Batch.run([targets[1]], resolve: resolve, ownerOf: owner,
                                available: { 1 }, pause: { _ in throw CancellationError() })
  precondition(stopped == nil && apps[1].requests == previous + 1)
  let empty = await Batch.run([], resolve: resolve, ownerOf: owner,
                              available: { preconditionFailure() }, pause: { _ in preconditionFailure() })
  precondition(empty == nil)
  print("PASS · no fabricated release after pending requests, missing VM readings or cancellation")
}
