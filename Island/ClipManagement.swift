import SwiftUI

struct ClipUndoCountdown: View {
  let deadline: Date
  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { time in
      let seconds = max(0, Int(ceil(deadline.timeIntervalSince(time.date))))
      Text("\(seconds) 秒").monospacedDigit().foregroundStyle(.secondary)
    }
  }
}

extension ClipItem {
  var isColor: Bool {
    if case .color = suggestion { return true }
    return false
  }
}

struct ClipManagement: View {
  @ObservedObject var model: Model
  @ObservedObject var state: ClipState
  @State private var age = 0
  @State private var size = 0
  @State private var kind = "全部"
  @State private var pending = Set<UUID>()
  @State private var limit: Int?
  @State private var confirm = false
  @State private var feedback = ""
  private var candidates: [ClipItem] {
    let cutoff = Date().addingTimeInterval(-Double(age))
    return state.history.items.filter { item in
      guard !item.pinned, item.date <= cutoff, item.byteCount >= size else { return false }
      switch kind {
      case "文字": return item.kind == .text
      case "图片": return item.hasImageCard
      case "链接": return item.kind == .link
      case "文件": return item.kind == .files
      case "颜色": return item.isColor
      default: return true
      }
    }
  }

  var body: some View {
    let items = state.history.items
    let matches = candidates
    Section("容量与备份") {
      Picker(
        "历史上限",
        selection: Binding(
          get: { model.clipCapacity },
          set: { value in
            if items.count > value {
              limit = value
              confirm = true
            } else {
              model.clipCapacity = value
            }
          })
      ) {
        ForEach([50, 100, 200, 500], id: \.self) { number in
          Text("\(number) 条").tag(number).disabled(number < items.filter(\.pinned).count)
        }
      }
      LabeledContent("当前记录", value: "\(items.count) 条，已固定 \(items.filter(\.pinned).count) 条")
      LabeledContent("文字与链接", value: bytes(items.filter { $0.kind == .text || $0.kind == .link }))
      LabeledContent("图片数据", value: bytes(items.filter { $0.kind == .image }))
      if model.backupClips {
        LabeledContent("最近成功备份", value: model.lastBackup?.formatted() ?? "本次启动尚未写入")
        Button("立即备份") {
          if model.backupNow() {
            feedback = model.lastBackup == nil ? "没有需要备份的内容" : "备份已完成"
          } else {
            feedback = "无法完成备份"
          }
        }
        if !feedback.isEmpty { Text(feedback) }
      }
    }
    Section("清理未固定记录") {
      Picker("类型", selection: $kind) {
        ForEach(["全部", "文字", "图片", "链接", "文件", "颜色"], id: \.self) { Text($0) }
      }
      Picker("复制时间", selection: $age) {
        Text("不限").tag(0)
        Text("1 小时前").tag(3600)
        Text("24 小时前").tag(86400)
        Text("7 天前").tag(604800)
      }
      Picker("记录大小", selection: $size) {
        Text("不限").tag(0)
        Text("至少 100 KB").tag(100000)
        Text("至少 1 MB").tag(1_000_000)
        Text("至少 5 MB").tag(5_000_000)
      }
      Button("清理 \(matches.count) 条记录（\(bytes(matches))）…") {
        limit = nil
        pending = Set(matches.map(\.searchRevision))
        confirm = true
      }.disabled(matches.isEmpty)
      if let deadline = state.undoDeadline {
        HStack {
          Button("撤销最近一次删除") { state.undoRemoval() }
          ClipUndoCountdown(deadline: deadline)
        }
      }
    }
    .alert(limit == nil ? "清理匹配的记录？" : "缩小历史上限？", isPresented: $confirm) {
      Button("取消", role: .cancel) {}
      Button("确认清理", role: .destructive) {
        if let limit {
          if state.history.items.filter(\.pinned).count <= limit { model.clipCapacity = limit }
        } else {
          state.clean(Set(candidates.filter { pending.contains($0.searchRevision) }.map(\.id)))
        }
      }
    } message: {
      Text(limit == nil ? "保留固定记录、系统剪贴板与原件。10 秒内可以撤销。" : "超出上限的未固定记录会从最早的开始移除，无法撤销。")
    }
  }
  private func bytes(_ cards: [ClipItem]) -> String {
    ByteCountFormatter.string(
      fromByteCount: cards.reduce(Int64(0)) { $0 + Int64($1.byteCount) }, countStyle: .file)
  }
}
