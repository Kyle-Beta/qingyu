import Combine
import Foundation

@MainActor
final class Organizer: ObservableObject {
  struct Batch: Identifiable {
    let id = UUID()
    let folder: SortFolder
    let moves: [SortFolder.Move]
  }

  private struct Configuration: Codable {
    var folder: URL?
    var rules = FolderRule.examples
    var enabled = false
  }

  private static let key = "folderOrganizer.v1"
  private let defaults: UserDefaults?
  private let settle: Duration
  private var watcher: Task<Void, Never>?
  @Published private var config: Configuration {
    didSet { defaults?.set(try? JSONEncoder().encode(config), forKey: Self.key) }
  }
  @Published private(set) var working = false
  @Published private(set) var status = ""
  @Published private(set) var last: Batch?
  @Published var preview: Batch?
  var protectedPaths: () -> Set<String> = { [] }
  var processing = { false }
  var notify: (String, Bool) -> Void = { _, _ in }

  var folder: URL? { config.folder }
  var rules: [FolderRule] { config.rules }
  var enabled: Bool { config.enabled }
  var canRun: Bool { folder != nil && !rules.isEmpty && rules.allSatisfy(\.valid) }
  var locked: Bool { working || enabled || preview != nil }

  init(defaults: UserDefaults? = .standard, settle: Duration = .seconds(6)) {
    self.defaults = defaults
    self.settle = settle
    config =
      defaults?.data(forKey: Self.key).flatMap {
        try? JSONDecoder().decode(Configuration.self, from: $0)
      } ?? Configuration()
  }

  func choose(_ url: URL) {
    guard !locked else { return }
    config.folder = url.resolvingSymlinksInPath().standardizedFileURL
    last = nil
    status = ""
  }

  func setRules(_ rules: [FolderRule]) {
    guard !locked, rules.allSatisfy(\.valid) else { return }
    config.rules = rules
    status = ""
  }

  func resume() {
    if enabled { start() }
  }

  func start() {
    guard watcher == nil, canRun, !working, preview == nil, let folder else { return }
    config.enabled = true
    status = "正在记录已有文件…"
    watcher = Task {
      do {
        try await watch(folder)
      } catch {
        guard !Task.isCancelled else { return }
        stop()
        status = "整理已暂停 · " + error.localizedDescription
        notify("整理已暂停，请查看设置", true)
      }
    }
  }

  func stop() {
    watcher?.cancel()
    watcher = nil
    config.enabled = false
    status = "已暂停自动整理"
  }

  // Wait for a directory change, then require two identical samples of each new file.
  private func watch(_ url: URL) async throws {
    let folder = try await Task.detached { try SortFolder(url) }.value
    try Task.checkCancellation()
    let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: folder.fd, eventMask: [.write, .rename, .delete, .revoke], queue: .main)
    source.setEventHandler { signal.yield(()) }
    source.setCancelHandler { withExtendedLifetime(folder) {} }
    source.activate()
    defer {
      source.cancel()
      signal.finish()
    }
    var ignored = try await Task.detached { try folder.names() }.value
    try Task.checkCancellation()
    status = "监听中 · 仅处理此后新增的文件"
    for await _ in events {
      var previous = [String: SortFolder.Move]()
      var emptyChecks = [String: Int]()
      repeat {
        let (names, candidates) = try await Task.detached { [ignored, rules] in
          let names = try folder.names()
          return (names, folder.plan(names.subtracting(ignored), rules: rules))
        }.value
        try Task.checkCancellation()
        ignored.formIntersection(names)
        let ready = candidates.filter { $0 == previous[$0.name] && $0.stamp.size > 0 }
        previous = Dictionary(uniqueKeysWithValues: candidates.map { ($0.name, $0) })
        if !ready.isEmpty, !processing() {
          let moved = await apply(Batch(folder: folder, moves: ready))
          try Task.checkCancellation()
          for move in ready {
            previous[move.name] = nil
            if !moved.contains(move.name) { ignored.insert(move.name) }
          }
        }
        // Writing into a new, initially empty file may not emit another directory event.
        for move in candidates where move.stamp.size == 0 {
          emptyChecks[move.name, default: 0] += 1
          if emptyChecks[move.name, default: 0] >= 5 { previous[move.name] = nil }
        }
        if previous.isEmpty { break }
        try await Task.sleep(for: settle)
      } while !Task.isCancelled
    }
  }

  func scan() async {
    guard !locked, canRun, let url = folder else { return }
    working = true
    defer { working = false }
    status = "正在预览…"
    do {
      let batch = try await Task.detached { [rules] in
        let folder = try SortFolder(url)
        let moves = folder.plan(try folder.names(), rules: rules).filter { $0.stamp.size > 0 }
        return Batch(folder: folder, moves: moves)
      }.value
      status = batch.moves.isEmpty ? "未找到匹配的文件" : "匹配 \(batch.moves.count) 个文件"
      if !batch.moves.isEmpty { preview = batch }
    } catch { status = error.localizedDescription }
  }

  func confirm(_ selected: Set<String>) async {
    guard let batch = preview, !working, !enabled, !selected.isEmpty else { return }
    preview = nil
    let moves = batch.moves.filter { selected.contains($0.name) }
    await apply(Batch(folder: batch.folder, moves: moves))
  }

  func undo() async {
    guard let last, !locked else { return }
    await apply(last, undo: true)
  }

  @discardableResult
  private func apply(_ batch: Batch, undo: Bool = false) async -> Set<String> {
    guard !processing() else {
      status = "请在岛内任务完成后重试"
      return []
    }
    working = true
    defer { working = false }
    let protected = protectedPaths()
    let done = await Task.detached {
      batch.folder.apply(batch.moves, undo: undo, protected: protected)
    }.value
    let moved = Set(done.map(\.name))
    let count = batch.moves.count - done.count
    if undo {
      last =
        count == 0
        ? nil : Batch(folder: batch.folder, moves: batch.moves.filter { !moved.contains($0.name) })
    } else if !done.isEmpty {
      last = Batch(folder: batch.folder, moves: done)
    }
    let summary = (undo ? "已移回 " : "已整理 ") + "\(done.count) 个文件"
    status = summary + (count > 0 ? "，跳过 \(count) 个（重名、变更、占用或权限）" : "")
    notify(summary + (count > 0 ? " · 跳过 \(count) 个" : ""), false)
    return moved
  }
}
