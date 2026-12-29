import Foundation

/// In-memory undo steps share a single expiry timer. A group switch changes
/// which step is offered, never the deadline or ownership of a temporary file.
@MainActor
final class ShelfUndo {
  enum Content {
    case text(String)
    case files([Entry], positions: [Int]?, cursor: UUID?, selection: Set<UUID>, image: URL?)
    var files: [Entry] {
      if case .files(let entries, _, _, _, _) = self { return entries }
      return []
    }
    var title: String {
      if case .text = self { return "已清空草稿" }
      return "已移出 \(files.count) 项"
    }
  }
  struct Step {
    let group: String
    let content: Content
    let deadline: Date
  }
  private var steps = [Step]()
  private var expiry: Task<Void, Never>?
  var retained: [Entry] { steps.flatMap { $0.content.files } }

  func record(_ content: Content, for model: Model) {
    steps.append(Step(group: model.groupName, content: content, deadline: Date().addingTimeInterval(10)))
    refresh(model)
  }

  func finish(_ model: Model) {
    let removed = steps.filter { $0.group == model.groupName }
    steps.removeAll { $0.group == model.groupName }
    refresh(model, released: removed)
  }

  func pop(_ model: Model) -> Content? {
    refresh(model)
    guard let index = steps.lastIndex(where: { $0.group == model.groupName }) else { return nil }
    let content = steps.remove(at: index).content
    refresh(model)
    return content
  }

  func refresh(_ model: Model, released: [Step] = []) {
    expiry?.cancel()
    expiry = nil
    let now = Date()
    let expired = steps.prefix { $0.deadline <= now }
    steps.removeFirst(expired.count)
    let removed = (released + expired).flatMap { $0.content.files }
    if !removed.isEmpty {
      let scratch = model.scratch.standardizedFileURL.path
      let temporary = removed.filter { $0.url.deletingLastPathComponent().standardizedFileURL.path == scratch }
      if !temporary.isEmpty {
        let keep = Set(model.referencedFiles.map { $0.standardizedFileURL })
        for entry in temporary where !keep.contains(entry.url.standardizedFileURL) {
          try? FileManager.default.removeItem(at: entry.url)
        }
      }
    }
    let local = steps.filter { $0.group == model.groupName }
    model.updateUndoNotice(local.last, count: local.count)
    guard let first = steps.first else { return }
    expiry = Task { [weak self, weak model] in
      do { try await Task.sleep(for: .seconds(max(0, first.deadline.timeIntervalSinceNow))) }
      catch { return }
      guard let model, !Task.isCancelled else { return }
      self?.refresh(model)
    }
  }
}
