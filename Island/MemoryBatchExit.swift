import AppKit

/// A batch always asks the selected running instances to quit normally.
/// The system-wide readings include concurrent activity in other apps.
enum MemoryBatchExit {
  typealias Target = MemoryAppControl.Target
  typealias Outcome = (target: Target, result: MemoryAppControl.Result)

  struct Report {
    let outcomes: [Outcome]
    let before: UInt64?
    let after: UInt64?
  }

  @MainActor
  static func run(_ targets: [Target],
                  resolve: (pid_t) -> NSRunningApplication? = NSRunningApplication.init(processIdentifier:),
                  ownerOf: (pid_t) -> uid_t? = MemoryAppControl.owner(of:),
                  available: () -> UInt64? = { SystemMemory.sample()?.available },
                  pause: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) async -> Report? {
    guard !targets.isEmpty, !Task.isCancelled else { return nil }

    // A PID has at most one live owner. Retain its first selection, even if
    // stale, and let begin revalidate the full identity immediately before use.
    var seen = Set<pid_t>()
    var outcomes = [Outcome]()
    let before = available()
    for target in targets where seen.insert(target.pid).inserted {
      guard !Task.isCancelled else { return nil }
      let result = MemoryAppControl.begin(target, mode: .normal, resolve: resolve, ownerOf: ownerOf)
      outcomes.append((target, result))
    }

    func refresh() {
      for index in outcomes.indices where outcomes[index].result == .requested {
        if outcomes[index].target.app.isTerminated { outcomes[index].result = .exited }
      }
    }

    var after: UInt64?
    do {
      // Share the same four-second budget across all outstanding save prompts.
      for _ in 0..<20 {
        try Task.checkCancellation()
        refresh()
        guard outcomes.contains(where: { $0.result == .requested }) else { break }
        try await pause(.milliseconds(200))
      }
      refresh()
      if outcomes.contains(where: { $0.result == .exited }) {
        // Give the VM time to reclaim pages. Reject an incomplete window and
        // use its median instead of treating a transient peak as memory freed.
        var samples = [UInt64]()
        for _ in 0..<3 {
          try await pause(.milliseconds(160))
          try Task.checkCancellation()
          if let value = available() { samples.append(value) }
        }
        if samples.count == 3 { after = samples.sorted()[1] }
        refresh()
      }
    } catch { return nil }

    guard !Task.isCancelled else { return nil }
    return Report(outcomes: outcomes, before: before, after: after)
  }
}
