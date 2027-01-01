import AppKit
import Observation

/// Do not retain NSRunningApplication objects after measuring the batch.
/// On dismissal only aggregate counts and the two system readings survive.
struct MemoryExitSummary {
  struct Item: Identifiable {
    let id: pid_t
    let name: String
    let result: MemoryAppControl.Result

    var status: String {
      switch result {
      case .exited: "已退出"
      case .requested: "仍在运行"
      case .refused: "请求被拒绝"
      case .unavailable: "状态已变，已跳过"
      }
    }
  }

  let total: Int
  let exited: Int
  let pending: Int
  let refused: Int
  let skipped: Int
  let before: UInt64?
  let after: UInt64?
  private(set) var items: [Item]

  init(_ report: MemoryBatchExit.Report, keepNames: Bool) {
    let outcomes = report.outcomes
    total = outcomes.count
    exited = outcomes.filter { $0.result == .exited }.count
    pending = outcomes.filter { $0.result == .requested }.count
    refused = outcomes.filter { $0.result == .refused }.count
    skipped = outcomes.filter { $0.result == .unavailable }.count
    before = report.before
    after = exited > 0 ? report.after : nil
    items = keepNames ? outcomes.map {
      Item(id: $0.target.pid, name: $0.target.name, result: $0.result)
    } : []
  }

  mutating func discardNames() { items = [] }

  var status: String { "已退出 \(exited)/\(total)" }

  var change: String {
    guard exited > 0 else { return pending > 0 ? "请查看应用保存提示" : "未确认退出，未计释放量" }
    guard let before, let after else { return "可用内存变化未知" }
    guard let delta = MemoryCleanup.difference(before, after) else { return "可用内存基本不变" }
    return (after > before ? "可用内存净增 " : "可用内存净减 ") + delta
  }

  var comparison: String? {
    guard exited > 0, let before, let after else { return nil }
    return MemoryCleanup.size(before) + " → " + MemoryCleanup.size(after)
  }
}

@MainActor @Observable
final class MemoryExitSession {
  private(set) var count = 0
  private(set) var last: MemoryExitSummary?
  private(set) var showingResult = false
  @ObservationIgnored private var keepNames = false
  var running: Bool { count > 0 }

  func dismissResult() { showingResult = false }

  func conceal() {
    keepNames = false
    if last?.items.isEmpty == false { last?.discardNames() }
  }

  // A save sheet may cover the panel. Once normal quit requests are sent,
  // finish the single measurement without depending on the view's lifetime.
  func start(_ model: Model,
             active: @escaping @MainActor () -> Bool = { MemorySessionMonitor.shared.active },
             perform: @escaping @MainActor ([MemoryAppControl.Target]) async -> MemoryBatchExit.Report? = {
               await MemoryBatchExit.run($0)
             }) {
    let browser = model.memoryBrowser
    let targets = browser.selected
    guard !targets.isEmpty, !running, model.showingMemory, model.canOpenMemoryOverview,
          !model.memoryCleanup.running, active() else { return }
    count = targets.count
    keepNames = true
    showingResult = false
    model.memoryCleanup.dismissResult()
    browser.message = ""
    browser.clearSelection()
    browser.release()
    Task { @MainActor in
      defer { count = 0 }
      guard keepNames, model.showingMemory, model.canOpenMemoryOverview, active() else { return }
      guard let report = await perform(targets) else { return }
      last = MemoryExitSummary(report, keepNames: keepNames && model.showingMemory && active())
      showingResult = true
    }
  }
}
