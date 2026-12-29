import Combine
import Foundation

@MainActor
final class Organizer: ObservableObject {
  struct Batch: Identifiable {
    let id = UUID()
    let folder: SortFolder
    let moves: [SortFolder.Move]
  }

  // Legacy v1 preferences may contain an enabled flag. Decode only the manual settings.
  private struct Configuration: Codable {
    var folder: URL?
    var rules = FolderRule.examples
  }

  private static let key = "folderOrganizer.v1"
  private let defaults: UserDefaults?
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
  var canRun: Bool { folder != nil && !rules.isEmpty && rules.allSatisfy(\.valid) }
  var locked: Bool { working || preview != nil }

  init(defaults: UserDefaults? = .standard) {
    self.defaults = defaults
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
    guard let batch = preview, !working, !selected.isEmpty else { return }
    preview = nil
    let moves = batch.moves.filter { selected.contains($0.name) }
    await apply(Batch(folder: batch.folder, moves: moves))
  }

  func undo() async {
    guard let last, !locked else { return }
    await apply(last, undo: true)
  }

  private func currentProtection() -> Set<String>? {
    processing() ? nil : protectedPaths()
  }

  private func apply(_ batch: Batch, undo: Bool = false) async {
    guard !processing() else {
      status = "请在岛内任务完成后重试"
      return
    }
    working = true
    defer { working = false }
    let done = await Task.detached {
      var protection = SortFolder.Protection([])
      var done: [SortFolder.Move] = []
      for move in batch.moves {
        // Drops, pending screenshots and undo references can change during a
        // long batch. Recheck after resolving potentially slow aliases too.
        // If references keep changing, skip this item rather than moving
        // against stale information or indefinitely stalling the batch.
        for _ in 0..<3 {
          guard let paths = await self.currentProtection() else { return done }
          if protection.paths != paths {
            protection = SortFolder.Protection(paths)
            continue
          }
          if batch.folder.apply(move, undo: undo, protection: protection) { done.append(move) }
          break
        }
      }
      return done
    }.value
    let count = batch.moves.count - done.count
    if undo {
      let moved = Set(done.map(\.name))
      last =
        count == 0
        ? nil : Batch(folder: batch.folder, moves: batch.moves.filter { !moved.contains($0.name) })
    } else if !done.isEmpty {
      last = Batch(folder: batch.folder, moves: done)
    }
    let summary = (undo ? "已移回 " : "已整理 ") + "\(done.count) 个文件"
    status = summary + (count > 0 ? "，跳过 \(count) 个（重名、变更、占用或权限）" : "")
    notify(summary + (count > 0 ? " · 跳过 \(count) 个" : ""), false)
  }
}
