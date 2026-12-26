import SwiftUI

struct ActivityFooter: View {
  @ObservedObject var live: IslandLive
  @State private var copied = false

  private func copyFunction() {
    guard let url = Bundle.main.url(forResource: "island-run", withExtension: nil) else {
      NSSound.beep()
      return
    }
    // Quote even a bundle path that contains shell metacharacters.
    let path = url.path.replacingOccurrences(of: "'", with: "'\\''")
    let function = #"island() { '\#(path)' "$@"; }"#
    NSPasteboard.general.clearContents()
    copied = NSPasteboard.general.setString(function, forType: .string)
  }

  var body: some View {
    HStack {
      if copied {
        Label("终端函数已复制", systemImage: "checkmark")
      } else {
        Text("动态中心").fontWeight(.medium)
      }
      Spacer()
      Menu {
        Button("复制终端函数") { copyFunction() }
        IslandAIMenu()
        Divider()
        Button("清除待处理和异常提示") { live.clearResults() }
          .disabled(live.attention == nil && live.failures.isEmpty)
        Button("清空最近完成") { live.removeHistory() }.disabled(live.recent.isEmpty)
      } label: {
        Label("管理", systemImage: "slider.horizontal.3")
      }.fixedSize().menuStyle(.borderlessButton).controlSize(.small)
    }.task(id: copied) {
      if copied {
        try? await Task.sleep(for: .seconds(2))
        copied = false
      }
    }
  }
}

struct IslandJobsView: View {
  @ObservedObject var model: Model
  @ObservedObject var live: IslandLive
  @State private var feedback = ""

  private func heading(_ label: String) -> some View {
    Text(label).font(.system(size: 13, weight: .semibold))
      .frame(height: 20).padding(.top, 2)
  }
  private func task(_ row: IslandLive.Row, at now: Date) -> some View {
    HStack(spacing: 7) {
      Image(
        systemName: [
          "bell.badge.fill", "exclamationmark.triangle.fill", "circle.fill",
          "checkmark.circle.fill",
        ][row.phase.rawValue]
      )
      .foregroundStyle([Color.orange, .red, ButtonTheme.current.color, .green][row.phase.rawValue]).frame(width: 16)
      if let page = row.page {
        Button {
          model.openWebReminder(row)
        } label: {
          HStack(spacing: 5) {
            Text(row.message).lineLimit(1).truncationMode(.middle)
            Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
            Spacer(minLength: 0)
          }.contentShape(Rectangle())
        }.buttonStyle(.plain).help("打开网页 · " + (page.host ?? "") + page.path)
      } else if let file = row.result {
        Button {
          guard FileManager.default.fileExists(atPath: file.path) else {
            feedback = "结果已移动或删除"
            return
          }
          NSWorkspace.shared.activateFileViewerSelecting([file])
          if !model.pinned { model.hide() }
        } label: {
          HStack(spacing: 6) {
            Text(row.message).lineLimit(1)
            Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle).foregroundStyle(
              .secondary)
            Spacer(minLength: 0)
          }.contentShape(Rectangle())
        }.buttonStyle(.plain).help("在访达中显示 " + file.path)
      } else {
        Text(row.message).lineLimit(1).truncationMode(.middle).help(row.message)
      }
      if !row.detail.isEmpty {
        Text(row.detail).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
      if row.phase != .completed, let origin = row.origin, origin.app != nil {
        Button(origin.title) { feedback = origin.open() ?? "" }.isletLink().lineLimit(1)
      }
      if row.phase == .completed {
        Text(row.age(at: now)).foregroundStyle(.secondary).monospacedDigit().fixedSize()
      }
      if row.phase != .running {
        Button {
          if row.phase == .completed {
            live.removeHistory(row.generation)
          } else {
            live.dismiss(row.id)
          }
        } label: {
          Image(systemName: "xmark").font(.system(size: 10)).foregroundStyle(.secondary)
            .frame(width: 20, height: 20).contentShape(Rectangle())
        }.buttonStyle(.plain).help("移除此条记录").accessibilityLabel("移除此条记录")
      }
    }.frame(height: 25)
  }

  var body: some View {
    let pending = live.rows.filter { $0.phase == .attention || $0.phase == .failed }
    let running = live.rows.filter { $0.phase == .running }
    TimelineView(.periodic(from: .now, by: 30)) { context in
      if pending.isEmpty && running.isEmpty && !model.busy && live.recent.isEmpty {
        VStack(spacing: 7) {
          Image(systemName: "checklist")
            .font(.system(size: 27, weight: .regular)).foregroundStyle(.secondary)
            .accessibilityHidden(true)
          Text("暂无任务").font(.system(size: 14, weight: .medium))
          Button("搜索功能  ⌘K") { model.openCommands(nil) }
            .isletLink().font(.system(size: 12))
        }
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 1) {
            if !feedback.isEmpty { Text(feedback).foregroundStyle(.orange) }
            if !pending.isEmpty {
              heading("待处理")
              ForEach(pending) { row in task(row, at: context.date) }
            }
            if model.busy || !running.isEmpty {
              heading("正在进行")
              if let action = model.operation {
                Button {
                  model.showingLive = false
                } label: {
                  HStack(spacing: 10) {
                    Image(systemName: action.info.1).foregroundStyle(ButtonTheme.current.color).frame(width: 16)
                    Text(action.info.0).lineLimit(1)
                    ProgressView(value: model.progress).progressViewStyle(.linear).tint(ButtonTheme.current.color)
                    Text("\(Int(model.progress * 100))%").monospacedDigit().frame(
                      width: 42, alignment: .trailing)
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                  }.frame(height: 25).contentShape(Rectangle())
                }.buttonStyle(.plain).help("查看进度")
              }
              ForEach(running) { row in task(row, at: context.date) }
            }
            if !live.recent.isEmpty {
              heading("最近完成").padding(.top, model.busy || !running.isEmpty ? 5 : 0)
              ForEach(live.recent, id: \.generation) { row in task(row, at: context.date) }
            }
          }.padding(.horizontal, 4)
        }.scrollHint().scrollBounceBehavior(.basedOnSize)
      }
    }.font(.system(size: 12)).frame(maxWidth: .infinity, maxHeight: .infinity)
      .task(id: feedback) {
        guard !feedback.isEmpty else { return }
        do { try await Task.sleep(for: .seconds(3)) } catch { return }
        feedback = ""
      }
  }
}
