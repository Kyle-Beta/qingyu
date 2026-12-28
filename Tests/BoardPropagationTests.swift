import AppKit

// Only the child owns this unique pasteboard. A pipe acknowledgement means
// the setter returned, not that another process can see its new bytes yet.
@main @MainActor
struct BoardPropagationTests {
  private enum Command: UInt8 { case copy, text, bytes, concealed, excluded, replace, stop }
  private static let original = "Synthetic original"
  private static let replacement = "Synthetic replacement"
  private static let excluded = "test.islet.excluded"

  private static func receive(_ handle: FileHandle) throws -> UInt8 {
    var fd = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
    guard Darwin.poll(&fd, 1, 10_000) > 0, let byte = try handle.read(upToCount: 1)?.first else {
      throw CocoaError(.fileReadUnknown)
    }
    return byte
  }

  private static func ownBoard() throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let name = Data(board.name.rawValue.utf8)
    try FileHandle.standardOutput.write(contentsOf: Data([UInt8(name.count)]) + name)
    while let command = Command(rawValue: try receive(.standardInput)) {
      switch command {
      case .copy, .replace:
        board.clearContents()
        precondition(board.setString(command == .copy ? original : replacement, forType: .string))
      case .text:
        precondition(board.setString(replacement, forType: .string))
      case .bytes:
        precondition(board.setData(Data(replacement.utf8), forType: .string))
      case .concealed:
        precondition(board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")))
      case .excluded:
        precondition(board.setString(excluded, forType: .init("org.nspasteboard.source")))
      case .stop: return
      }
      try FileHandle.standardOutput.write(contentsOf: Data([command.rawValue]))
    }
  }

  static func main() async throws {
    if CommandLine.arguments.last == "--owner" { try ownBoard(); return }
    let child = Process(), input = Pipe(), output = Pipe()
    child.executableURL = Bundle.main.executableURL
    child.arguments = ["--owner"]
    child.standardInput = input
    child.standardOutput = output
    try child.run()
    defer { if child.isRunning { child.terminate() } }
    let count = try receive(output.fileHandleForReading)
    let bytes = try (0..<count).map { _ in try receive(output.fileHandleForReading) }
    let name = NSPasteboard.Name(String(decoding: bytes, as: UTF8.self))
    precondition(!bytes.isEmpty && name != .general)
    let board = NSPasteboard(name: name)
    let history = ClipHistory(board: board, shared: true)
    history.excludedApps = [excluded]

    func send(_ command: Command) throws {
      try input.fileHandleForWriting.write(contentsOf: Data([command.rawValue]))
      if command == .stop { return }
      let response = try receive(output.fileHandleForReading)
      precondition(response == command.rawValue)
    }
    func beginCopy(opening: Bool = false) async throws {
      let before = board.changeCount
      try send(.copy)
      let limit = ContinuousClock.now + .seconds(3)
      while board.changeCount == before || board.string(forType: .string) != original {
        precondition(ContinuousClock.now < limit)
        try await Task.sleep(for: .milliseconds(2))
      }
      if opening { history.prepareForDisplay(recording: true, lifetime: 0) }
      else { history.poll() }
      precondition(history.pendingChange == board.changeCount)
    }
    func finishCopy() async throws {
      let limit = ContinuousClock.now + .seconds(3)
      while history.pendingChange != nil {
        precondition(ContinuousClock.now < limit)
        try await Task.sleep(for: .milliseconds(2))
      }
    }
    // Observe the first type before the writer has supplied the final
    // representations. Even a transient publication would reach subscribers.
    var published = [String]()
    let observer = history.$items.sink { published += $0.map(\.title) }
    for command: Command in [.concealed, .excluded, .text, .bytes, .replace] {
      history.clear()
      published.removeAll()
      try await beginCopy(opening: command == .replace)
      precondition(history.items.isEmpty && published.isEmpty)
      let provisional = history.pendingWrite()
      precondition(!history.canReplaceObservedCopy(provisional))
      try send(command)
      try await finishCopy()
      precondition(!history.canReplaceObservedCopy(provisional))
      let expected = command == .concealed || command == .excluded ? [] : [replacement]
      precondition(published == expected && history.items.map(\.title) == expected,
                   "Unexpected provisional history for \(command)")
    }
    observer.cancel()
    history.clear()
    print("PASS · shared clipboard never publishes the provisional copy before late markers or changed bytes")

    func observe() async throws -> ClipHistory.PendingWrite {
      try await beginCopy()
      try await finishCopy()
      let pending = history.pendingWrite()
      precondition(pending.isObserved && history.canReplaceObservedCopy(pending))
      return pending
    }
    let unchanged = try await observe()
    try await unchanged.waitForPropagation()
    precondition(history.canReplaceObservedCopy(unchanged))
    for command: Command in [.text, .bytes, .concealed, .excluded, .replace] {
      for _ in 0..<8 {
        let pending = try await observe()
        try send(command)
        // Simulate file verification completing at the earliest possible
        // instant after the other process finished updating the copy.
        try await pending.waitForPropagation()
        precondition(history.write([history.items[0]], pending: pending) == .changed,
                     "Stale write allowed after \(command)")
        precondition((board.changeCount != pending.changeCount) == (command == .replace))
        precondition(history.items.count == 1 && history.items[0].title == original)
        if command == .concealed || command == .excluded {
          precondition(!history.canReplaceObservedCopy(history.pendingWrite()))
        }
      }
    }
    try send(.stop)
    child.waitUntilExit()
    precondition(child.terminationStatus == 0)
    print("PASS · two processes preserve in-place updates, new copies and late privacy markers on a private pasteboard")
  }
}
