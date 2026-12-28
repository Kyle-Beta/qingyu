import Combine
import CryptoKit
import SwiftUI
import Synchronization

@MainActor
func checkConcurrencyRegressions(in scratch: URL) async throws {
  let root = scratch.appendingPathComponent("concurrency-" + UUID().uuidString)
  try FileManager().createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager().removeItem(at: root) }
  // A directory enumerator must not share mutable state with another job.
  try await withThrowingTaskGroup(of: Void.self) { group in
    for i in 1...4 {
      group.addTask {
        let folder = root.appendingPathComponent("scan-\(i)")
        try FileManager().createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: i).write(to: folder.appendingPathComponent("item-\(i)"))
        let report = root.appendingPathComponent("stats-\(i).txt")
        _ = try await FileTools.run("stats", inputs: [folder], output: report) { _ in }
        let text = try String(contentsOf: report, encoding: .utf8)
        precondition(text.contains("共 \(i) 字节") && text.contains("item-\(i)"))
        let memory = SystemMemory.sample()!
        precondition(memory.used > 0 && memory.used + memory.available == memory.total)
      }
    }
    try await group.waitForAll()
  }

  let title = "轻屿 🌱 TEST / Test"
  let marked = ClipStrip.highlight(title, matching: "test")
  precondition(String(marked.characters) == title)
  let matches = marked.runs.compactMap { run -> String? in
    guard run[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] != nil else { return nil }
    return String(marked[run.range].characters)
  }
  precondition(matches == ["TEST", "Test"])
  print("PASS · simultaneous file reports, host memory sampling and localized search highlights")

  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  let state = ClipState(ClipHistory(board: board))
  let parent = root.appendingPathComponent("protected")
  let directory = parent.appendingPathComponent("background-backup")
  let key = SymmetricKey(size: .bits256)
  let requests = Mutex(0)
  let backup = ClipBackup(store: ClipStore(directory: directory) { create in
    precondition(create)
    requests.withLock {
      if $0 == 0 { precondition(!Thread.isMainThread) }
      $0 += 1
    }
    return key
  })
  defer { backup.stop() }
  var reports = [String]()
  backup.report = { message in
    MainActor.preconditionIsolated()
    reports.append(message)
  }
  let value = "Synthetic background backup"
  board.clearContents()
  precondition(board.setString(value, forType: .string))
  state.history.poll()
  precondition(state.history.items.first?.title == value)
  backup.start(state, enabled: true)
  let limit = ContinuousClock.now + .seconds(5)
  while reports.isEmpty && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
  precondition(reports == [""] && requests.withLock { $0 } == 1)
  precondition(backup.lastSavedAt != nil)
  let reader = ClipStore(directory: directory) { _ in key }
  let (records, _) = try reader.load(lifetime: 0)
  precondition(records.count == 1 && records.first?.1.title == value)

  // Disable during the debounce period. An obsolete write must not recreate
  // the encrypted index or retain its cached key across re-enabling.
  board.clearContents()
  precondition(board.setString(value + " updated", forType: .string))
  state.history.poll()
  precondition(state.history.items.count == 2)
  // The integration executable has its own defaults domain. Observe the
  // preference at the exact point where the synchronous erase starts.
  precondition(Bundle.main.bundleIdentifier != InstalledUpdate.identifier)
  let defaults = UserDefaults.standard
  let previous = defaults.object(forKey: "disableClipboardBackup")
  defer { defaults.set(previous, forKey: "disableClipboardBackup") }
  let model = Model()
  model.backupClips = true
  let setting = model.$backupClips.dropFirst().sink { enabled in
    precondition(defaults.bool(forKey: "disableClipboardBackup") == !enabled)
    backup.setEnabled(enabled)
  }
  model.backupClips = false
  try await Task.sleep(for: .milliseconds(350))
  let files = try FileManager().contentsOfDirectory(atPath: directory.path)
  precondition(files.isEmpty && reports == ["", ""] && backup.lastSavedAt == nil)
  model.backupClips = true
  setting.cancel()
  precondition(backup.flush() && requests.withLock { $0 } == 2)
  precondition(backup.lastSavedAt != nil)
  // A missing backup directory still requires forgetting the in-memory key.
  try FileManager().removeItem(at: directory)
  backup.setEnabled(false)
  backup.setEnabled(true)
  precondition(backup.flush() && requests.withLock { $0 } == 3)
  print("PASS · asynchronous encrypted writes, disable during debounce and key cache release")

  let manager = FileManager()
  let index = directory.appendingPathComponent("history.islet")
  let unopened = ClipBackup(store: ClipStore(directory: directory) { _ in key })
  unopened.setEnabled(false)
  unopened.stop()
  precondition(manager.fileExists(atPath: index.path))

  // A non-directory parent reproduces the ambiguous fileExists == false
  // result even when the test process can bypass POSIX permissions.
  let offline = root.appendingPathComponent("offline")
  try manager.moveItem(at: parent, to: offline)
  try Data([1]).write(to: parent)
  backup.setEnabled(false)
  precondition(reports.last?.contains("无法删除") == true && !backup.flush())
  backup.setEnabled(true)
  precondition(!backup.flush() && state.history.items.count == 2)
  try manager.removeItem(at: parent)
  try manager.moveItem(at: offline, to: parent)
  precondition(manager.fileExists(atPath: index.path))
  precondition(backup.flush() && reports.last == "")
  let remaining = try manager.contentsOfDirectory(atPath: directory.path)
  precondition(remaining.isEmpty && state.history.items.count == 2)
  print("PASS · inaccessible backups stay disabled and retry removal without restoring stale data")
  try checkBackupFileBoundaries(in: root, items: state.history.items)
  try checkInterruptedHistoryClear(in: root, board: board)
}

@MainActor
private func checkInterruptedHistoryClear(in root: URL, board: NSPasteboard) throws {
  enum Recovery: CaseIterable { case noClear, retry, restart }
  let manager = FileManager()
  let key = SymmetricKey(size: .bits256)
  func copy(_ value: String, into history: ClipHistory) {
    board.clearContents()
    precondition(board.setString(value, forType: .string))
    history.poll()
    precondition(history.items.first?.title == value)
  }

  for recovery in Recovery.allCases {
    let suite = "local.islet.clear-tests." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let parent = root.appendingPathComponent("history-\(recovery)")
    let directory = parent.appendingPathComponent("Clipboard")
    let offline = root.appendingPathComponent("offline-\(recovery)")
    func store() -> ClipStore { ClipStore(directory: directory) { _ in key } }
    func open() -> ClipBackup { ClipBackup(store: store(), clearDefaults: UserDefaults(suiteName: suite)!) }
    let seed = ClipHistory(board: board)
    copy("Old history", into: seed)
    precondition(StorageSettings.measure(directory) == 0)
    try store().save(.init(items: seed.items, groups: []), records: seed.items.map(ClipRecord.init))
    let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    let old = files.first { $0.pathExtension == "clip" }!
    precondition((StorageSettings.measure(directory) ?? 0) > 0)
    let alias = root.appendingPathComponent("alias-\(recovery)")
    try manager.createSymbolicLink(at: alias, withDestinationURL: directory)
    precondition(StorageSettings.measure(alias) == nil)
    try manager.moveItem(at: parent, to: offline)
    try Data([1]).write(to: parent)
    precondition(StorageSettings.measure(directory) == nil)

    let session = open()
    let state = ClipState(ClipHistory(board: board))
    var message = ""
    session.report = { message = $0 }
    session.start(state, enabled: true)
    precondition(!session.flush() && state.history.items.isEmpty)
    if recovery != .noClear {
      copy("Live copy", into: state.history)
      state.clear()
      precondition(message == ClipBackup.eraseFailure && !session.flush())
      let marker = defaults.persistentDomain(forName: suite) ?? [:]
      precondition(marker.count == 1 && marker.values.first as? Bool == true)
    }
    if recovery == .retry {
      copy("New copy", into: state.history)
    } else {
      session.stop()
    }
    if recovery == .restart {
      // Restart once while the directory is still inaccessible. Do not
      // restore, disarm the pending clear, or report a successful flush.
      let blocked = open()
      let empty = ClipState(ClipHistory(board: board))
      blocked.start(empty, enabled: true)
      precondition(!blocked.isRestoring && !blocked.flush())
      blocked.stop()
    }
    try manager.removeItem(at: parent)
    try manager.moveItem(at: offline, to: parent)
    if recovery == .retry {
      precondition(session.flush() && message.isEmpty)
      session.stop()
    }

    let next = open()
    let restored = ClipState(ClipHistory(board: board))
    next.start(restored, enabled: true)
    precondition(next.flush())
    let expected = recovery == .noClear ? ["Old history"] : recovery == .retry ? ["New copy"] : []
    precondition(restored.history.items.map(\.title) == expected)
    precondition(manager.fileExists(atPath: old.path) == (recovery == .noClear))
    precondition(defaults.persistentDomain(forName: suite)?.isEmpty != false)
    next.stop()
    if recovery == .noClear {
      // The next read owns the serial store when Clear is pressed. Verify
      // that the intent is already visible before that read can complete.
      let marked = Mutex(false)
      let held = ClipStore(directory: directory) { create in
        if !create {
          let incoming = UserDefaults(suiteName: suite)!
          let end = ContinuousClock.now + .seconds(2)
          while ContinuousClock.now < end {
            if incoming.persistentDomain(forName: suite)?.values.first as? Bool == true {
              marked.withLock { $0 = true }
              break
            }
            Thread.sleep(forTimeInterval: 0.002)
          }
        }
        return key
      }
      let delayed = ClipBackup(store: held, clearDefaults: defaults)
      let current = ClipState(ClipHistory(board: board))
      delayed.start(current, enabled: true)
      current.clear()
      precondition(delayed.flush() && delayed.lastSavedAt == nil)
      precondition(marked.withLock { $0 } && !manager.fileExists(atPath: old.path))
      precondition(defaults.persistentDomain(forName: suite)?.isEmpty != false)
      delayed.stop()
    }
  }
  print("PASS · inaccessible storage, failed explicit clear across restarts and untouched unread backups")
}

@MainActor
private func checkBackupFileBoundaries(in root: URL, items: [ClipItem]) throws {
  func rejected<T>(_ operation: () throws -> T) {
    do { _ = try operation(); preconditionFailure("unexpected access to a redirected backup") }
    catch {}
  }
  let fm = FileManager()
  let key = SymmetricKey(size: .bits256)
  let parent = root.appendingPathComponent("storage/local.kyle.DropIsland")
  let directory = parent.appendingPathComponent("Clipboard")
  let index = directory.appendingPathComponent("history.islet")
  let record = directory.appendingPathComponent(items[0].searchRevision.uuidString + ".clip")
  func save(_ store: ClipStore, _ item: ClipItem) throws {
    try store.save(.init(items: [item], groups: []), records: [ClipRecord(item)])
  }
  let store = ClipStore(directory: directory) { _ in key }
  try save(store, items[0])
  for path in [parent, directory, index, record] {
    let attributes = try fm.attributesOfItem(atPath: path.path)
    let permissions = (attributes[.posixPermissions] as! NSNumber).intValue
    precondition(permissions & 0o077 == 0)
  }
  let sealed = try Data(contentsOf: index)
  let payload = try Data(contentsOf: record)
  let alias = root.appendingPathComponent("linked-backup")
  let app = root.appendingPathComponent("local.kyle.DropIsland")
  try fm.createSymbolicLink(at: alias, withDestinationURL: directory)
  try fm.createSymbolicLink(at: app, withDestinationURL: parent)
  for path in [alias, app.appendingPathComponent("Clipboard")] {
    let linked = ClipStore(directory: path) { _ in key }
    rejected { try linked.load(lifetime: 0) }
    rejected { try save(linked, items[1]) }
    rejected { try linked.clear() }
    precondition((try? Data(contentsOf: index)) == sealed && (try? Data(contentsOf: record)) == payload)
  }

  // Replace a directory while the writer is waiting for its key. It must
  // neither publish a redirected index nor leave its temporary file behind.
  for i in 0...1 {
    let live = root.appendingPathComponent("live-\(i)")
    let moved = root.appendingPathComponent("moved-\(i)")
    try save(ClipStore(directory: live) { _ in key }, items[0])
    let existing = try Data(contentsOf: live.appendingPathComponent("history.islet"))
    let swapping = ClipStore(directory: live) { _ in
      let manager = FileManager()
      try manager.moveItem(at: live, to: moved)
      try manager.createSymbolicLink(at: live, withDestinationURL: directory)
      return key
    }
    rejected { try save(swapping, items[i]) }
    let contents = try fm.contentsOfDirectory(atPath: moved.path)
    precondition(contents.count == 2 && (try? Data(contentsOf: moved.appendingPathComponent("history.islet"))) == existing)
    precondition((try? Data(contentsOf: index)) == sealed && (try? Data(contentsOf: record)) == payload)
  }

  // An active payload cannot be reused through a file link. A stale link
  // or a folder with a payload name must never be recursively removed.
  let detached = root.appendingPathComponent("original")
  try fm.moveItem(at: record, to: detached)
  try fm.createSymbolicLink(at: record, withDestinationURL: detached)
  rejected { try store.load(lifetime: 0) }
  rejected { try save(store, items[0]) }
  let stale = directory.appendingPathComponent(UUID().uuidString + ".clip")
  try fm.createDirectory(at: stale, withIntermediateDirectories: false)
  let marker = stale.appendingPathComponent("private")
  try Data([1]).write(to: marker)
  try save(store, items[1])
  precondition(fm.fileExists(atPath: marker.path))
  let active = directory.appendingPathComponent(items[1].searchRevision.uuidString + ".clip")
  let linked = root.appendingPathComponent("linked-record")
  try fm.linkItem(at: active, to: linked)
  rejected { try store.clear() }
  precondition(fm.fileExists(atPath: active.path) && fm.fileExists(atPath: linked.path))
  try fm.removeItem(at: linked)
  // An interrupted atomic write can leave an unreferenced sealed payload.
  let orphan = directory.appendingPathComponent(UUID().uuidString + ".clip")
  try payload.write(to: orphan)
  try store.clear()
  precondition(!fm.fileExists(atPath: orphan.path))
  precondition((try? Data(contentsOf: detached)) == payload && fm.fileExists(atPath: marker.path))
  precondition(!fm.fileExists(atPath: index.path) && !fm.fileExists(atPath: active.path))

  try fm.moveItem(at: stale, to: index)
  rejected { try store.load(lifetime: 0) }
  rejected { try save(store, items[1]) }
  rejected { try store.clear() }
  precondition(fm.fileExists(atPath: index.appendingPathComponent("private").path))
  print("PASS · redirected backup folders, linked payloads and same-name folders stay protected")
}
