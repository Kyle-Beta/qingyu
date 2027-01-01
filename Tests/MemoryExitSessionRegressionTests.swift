import AppKit

@MainActor
func checkMemoryExitSession() async throws {
  // No real application resolution. Only the injected closures below can run.
  typealias Target = MemoryAppControl.Target
  typealias Report = MemoryBatchExit.Report
  let mib = UInt64(1 << 20)
  let targets = (1...4).map { index in
    Target(app: .current, pid: .max - pid_t(index), bundleID: "test.selected.\(index)",
      bundlePath: "/Applications/Fixture\(index).app", launchedAt: Date(timeIntervalSince1970: 19),
      name: "Fixture\(index)")
  }
  let apps = targets.map {
    MemorySnapshot.Application(id: $0.pid, name: $0.name, bytes: 500 * mib, icon: nil, quitTarget: $0)
  }
  let mixed = Report(outcomes: [(targets[0], .exited), (targets[1], .requested),
                                (targets[2], .refused), (targets[3], .unavailable)],
                     before: 2048 * mib, after: 2198 * mib)
  let result = MemoryExitSummary(mixed, keepNames: true)
  precondition(result.total == 4 && result.exited == 1 && result.pending == 1
    && result.refused == 1 && result.skipped == 1 && result.items.count == 4)
  precondition(result.comparison == "2048.0 MB → 2198.0 MB" && result.change == "可用内存净增 150.0 MB")
  func measure(_ before: UInt64?, _ after: UInt64?, _ status: MemoryAppControl.Result = .exited) -> MemoryExitSummary {
    MemoryExitSummary(Report(outcomes: [(targets[0], status)], before: before, after: after), keepNames: false)
  }
  precondition(measure(4096 * mib, 4010 * mib).change == "可用内存净减 86.0 MB")
  precondition(measure(900, 901).change == "可用内存基本不变")
  precondition(measure(nil, mib).change == "可用内存变化未知" && measure(mib, nil).comparison == nil)
  precondition(measure(0, 100 * mib, .requested).comparison == nil)
  precondition(!measure(0, 100 * mib, .refused).change.contains("MB"))
  precondition(!measure(0, 100 * mib, .unavailable).change.contains("MB"))

  let model = Model()
  let session = model.memoryExits
  let browser = model.memoryBrowser
  func selectAll() {
    model.showingLive = true
    model.showingMemory = true
    browser.reconcile(apps)
    for target in targets { browser.toggle(target) }
    precondition(browser.selected.count == 4 && browser.selectedBytes == 2000 * mib)
  }
  func waitForResult() async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while session.running && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    precondition(!session.running && model.canCleanMemory)
  }
  var sends = 0
  selectAll()
  session.start(model, active: { false }, perform: { _ in preconditionFailure("Inactive session") })
  precondition(!session.running && browser.selected.count == 4)
  session.start(model, active: { true }, perform: { received in
    sends += 1
    precondition(received == targets)
    return mixed
  })
  precondition(session.count == 4 && browser.selected.isEmpty && !model.canCleanMemory)
  session.start(model, active: { true }, perform: { _ in preconditionFailure("Duplicate dispatch") })
  model.memoryCleanup.start(model)
  precondition(!model.memoryCleanup.running)
  try await waitForResult()
  precondition(sends == 1 && session.last?.items.count == 4 && session.showingResult)
  model.showingMemory = false
  precondition(session.last?.items.isEmpty == true && session.last?.exited == 1)
  session.dismissResult()
  precondition(!session.showingResult && session.last?.change == result.change)
  selectAll()
  session.start(model, active: { true }, perform: { _ in preconditionFailure("Closed before dispatch") })
  model.showingMemory = false
  try await waitForResult()
  selectAll()
  session.start(model, active: { true }, perform: { _ in
    model.showingMemory = false // A save prompt covered the panel after dispatch.
    return mixed
  })
  try await waitForResult()
  precondition(session.last?.items.isEmpty == true && session.last?.change == result.change)
  print("PASS · batch net changes, protected dispatch, redaction, partial saves and cache exclusion")
}
