import AppKit
import CryptoKit

@MainActor
func checkClipIntake(in scratch: URL) async throws {
  try await checkClipboardSuspension()
  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  let history = ClipHistory(board: board, shared: true)
  let state = ClipState(history)
  let directory = scratch.appendingPathComponent("intake-backup")
  let key = SymmetricKey(size: .bits256)
  func store() -> ClipStore { ClipStore(directory: directory, key: { _ in key }) }
  let backup = ClipBackup(store: store())
  backup.start(state, enabled: true)
  defer { backup.stop() }
  precondition(backup.flush())

  func begin(_ text: String) {
    board.clearContents()
    precondition(board.setString(text, forType: .string))
    history.prepareForDisplay(recording: true, lifetime: 0)
    precondition(history.pendingChange == board.changeCount)
  }
  func settle() async throws {
    let end = ContinuousClock.now + .seconds(3)
    while history.pendingChange != nil {
      precondition(ContinuousClock.now < end)
      try await Task.sleep(for: .milliseconds(2))
    }
  }
  func savedTitles() throws -> [String] {
    precondition(backup.flush())
    return try store().load(lifetime: 0).0.map { $0.1.item(at: $0.0).title }
  }
  begin("Allowed")
  try await settle()
  for action in ["conceal", "pause", "exclude", "stop"] {
    begin("Provisional")
    switch action {
    case "conceal":
      precondition(board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")))
    case "pause": history.prepareForDisplay(recording: false, lifetime: 0)
    case "exclude": history.excludedApps = ["fixture.private"]
    default: history.cancelPendingRead()
    }
    let during = try savedTitles()
    try await settle()
    let after = try savedTitles()
    precondition(during == ["Allowed"] && after == during && state.filtered.map(\.title) == during)
  }
  begin("Cleared")
  history.clear()
  try await Task.sleep(for: .milliseconds(40))
  let empty = try savedTitles()
  precondition(empty.isEmpty && state.filtered.isEmpty)
  print("PASS · incomplete, concealed, paused and cancelled copies never reach backup even on immediate flush")

  begin("Older")
  try await settle()
  begin("Opening")
  state.showGroup()
  _ = state.mountStrip()
  var chosen = [String]()
  state.commit = { items, _, _ in chosen += items.map(\.title) }
  state.collect = { items in chosen += items.map(\.title) }
  state.select()
  state.island()
  state.deleteSelection()
  precondition(chosen.isEmpty && state.spaceTarget == nil && state.filtered.map(\.title) == ["Older"])
  // A stationary pointer can enter the first card as the strip appears.
  state.hoveredID = state.filtered.first?.id
  precondition(state.spaceTarget == nil && state.spaceHint(smart: true) == nil)
  try await settle()
  precondition(state.spaceTarget?.title == "Older")
  state.hoveredID = nil
  precondition(state.spaceTarget?.title == "Opening")
  state.select()
  precondition(chosen == ["Opening"])
  state.unmountStrip()
  begin("Arriving")
  state.showGroup()
  _ = state.mountStrip()
  state.selectedID = state.filtered.last!.id
  try await settle()
  state.select()
  precondition(chosen == ["Opening", "Older"])
  state.unmountStrip()
  begin("Private")
  state.showGroup()
  _ = state.mountStrip()
  precondition(board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")))
  try await settle()
  state.select()
  precondition(chosen == ["Opening", "Older", "Arriving"])
  state.unmountStrip()
  for notified in [true, false] {
    begin("Intermediate")
    state.showGroup()
    _ = state.mountStrip()
    let replacement = notified ? "New owner" : "Changed before timer"
    board.clearContents()
    precondition(board.setString(replacement, forType: .string))
    if notified { history.poll() }
    chosen.removeAll()
    state.select()
    precondition(chosen.isEmpty)
    try await settle()
    state.select()
    precondition(chosen == [replacement] && !state.filtered.contains { $0.title == "Intermediate" })
    state.unmountStrip()
  }
  let saved = history.items
  history.clear()
  begin("After launch")
  state.showGroup()
  _ = state.mountStrip()
  _ = history.restoreBackup(saved, removed: [], lifetime: 0)
  chosen.removeAll()
  state.select()
  precondition(chosen.isEmpty)
  try await settle()
  state.select()
  precondition(chosen == ["After launch"])
  state.unmountStrip()
  // Force a new owner between observing changeCount and checking access.
  var replaced = false
  let producer = history.$pendingChange.sink { change in
    guard change != nil, !replaced else { return }
    replaced = true
    board.clearContents()
    precondition(board.setString("Replaced on access", forType: .string))
  }
  board.clearContents()
  precondition(board.setString("About to change", forType: .string))
  history.prepareForDisplay(recording: true, lifetime: 0)
  producer.cancel()
  state.showGroup()
  _ = state.mountStrip()
  chosen.removeAll()
  state.select()
  precondition(replaced && chosen.isEmpty)
  try await settle()
  state.select()
  precondition(chosen == ["Replaced on access"])
  state.unmountStrip()
  var observations = 0
  let observer = history.$pendingChange.sink { if $0 != nil { observations += 1 } }
  board.clearContents()
  precondition(board.setString("Transient", forType: .string))
  history.poll()
  board.clearContents()
  precondition(board.setString("Next timer", forType: .string))
  try await Task.sleep(for: .milliseconds(60))
  precondition(observations == 1 && history.items.first?.title == "Replaced on access")
  history.poll()
  try await settle()
  observer.cancel()
  precondition(observations == 2 && history.items.first?.title == "Next timer")
  print("PASS · opening selection waits for the new copy and respects manual navigation")
}

@MainActor
private func checkClipboardSuspension() async throws {
  let workspace = NotificationCenter(), screen = NotificationCenter()
  let session = MemorySessionMonitor(workspace: workspace, screen: screen, initialSession: { (true, false) })
  let (lock, unlock) = MemorySessionMonitor.lockEvents
  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  let controller = ClipboardController(model: Model(), board: board)
  controller.start(session: session)
  defer { controller.stop() }
  let state = controller.state
  func copy(_ text: String) {
    board.clearContents()
    precondition(board.setString(text, forType: .string))
  }
  copy("At login")
  controller.toggle()
  precondition(!controller.isVisible && !state.enabled && state.history.items.isEmpty)
  screen.post(name: unlock, object: nil)
  state.history.poll()
  precondition(state.enabled && state.history.items.isEmpty)
  let unknown = state.history.pendingWrite()
  precondition(!unknown.isObserved && state.history.canReplaceObservedCopy(unknown))
  screen.post(name: lock, object: nil)
  screen.post(name: unlock, object: nil)
  precondition(board.changeCount == unknown.changeCount && !state.history.canReplaceObservedCopy(unknown))
  copy("Before lock")
  state.history.poll()
  let receipt = state.history.pendingWrite()
  precondition(receipt.isObserved)
  controller.toggle()
  precondition(controller.isVisible)
  screen.post(name: lock, object: nil)
  precondition(!controller.isVisible && !state.enabled && !state.history.canReplaceObservedCopy(receipt))
  workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
  screen.post(name: unlock, object: nil)
  copy("Other session")
  try await Task.sleep(for: .milliseconds(500))
  precondition(!state.enabled && state.history.items.map(\.title) == ["Before lock"])
  workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
  state.history.poll()
  precondition(state.enabled && state.history.items.map(\.title) == ["Before lock"])
  copy("After unlock")
  let limit = ContinuousClock.now + .seconds(3)
  while state.history.items.count < 2 && ContinuousClock.now < limit {
    try await Task.sleep(for: .milliseconds(10))
  }
  precondition(state.history.items.map(\.title) == ["After unlock", "Before lock"])
  print("PASS · lock and user switching stop polling, dismiss the strip and skip suspended copies on resume")
}
