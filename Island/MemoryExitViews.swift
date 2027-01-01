import SwiftUI

struct MemorySelectionBar: View {
  let model: Model
  @State private var reviewing = false

  var body: some View {
    let browser = model.memoryBrowser
    let bytes = browser.selectedBytes
    let usage = bytes >= 1_073_741_824 ? SystemMemory.gigabytes(bytes) : MemoryCleanup.size(bytes)
    Button {
      reviewing.toggle()
    } label: {
      HStack(spacing: 4) {
        Text("已选 \(browser.selected.count) 项 · 占用 \(usage)").monospacedDigit()
        Image(systemName: "chevron.up").font(.caption2)
      }
    }.buttonStyle(.plain).foregroundStyle(.primary)
      .help("查看已选应用。当前占用包含可核实的辅助进程，释放量以退出后的测量为准。")
      .popover(isPresented: $reviewing, arrowEdge: .top) {
        VStack(alignment: .leading, spacing: 8) {
          Text("已选 \(browser.selected.count) 个应用").font(.headline)
          ScrollView {
            VStack(spacing: 0) {
              ForEach(browser.selected, id: \.pid) { target in
                HStack {
                  Text(verbatim: target.name).lineLimit(1).truncationMode(.middle)
                  Spacer()
                  Button {
                    if browser.isSelected(target) { browser.toggle(target) }
                  } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.plain).accessibilityLabel("取消选择 " + target.name)
                }.frame(height: 25)
              }
            }
          }.frame(height: CGFloat(min(8, browser.selected.count)) * 25)
          Text("只请求正常退出。遇到未保存的内容，请在对应应用中处理。")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.lineLimit(nil).frame(width: 252).padding(14)
      }
    Spacer(minLength: 0)
    Button("取消选择") { browser.clearSelection() }.isletLink().help("取消全部勾选  Esc")
    Button("退出所选") { model.memoryExits.start(model) }
      .buttonStyle(.borderedProminent).controlSize(.small)
      .disabled(!model.canCleanMemory || !model.canOpenMemoryOverview)
      .help("正常退出所选的 \(browser.selected.count) 个应用，不自动强制退出")
      .accessibilityLabel("退出所选 \(browser.selected.count) 个应用")
  }
}

struct MemoryExitDetails: View {
  let result: MemoryExitSummary
  let title: String
  @State private var expanded = false

  var body: some View {
    Button(title) { expanded.toggle() }.isletLink()
      .popover(isPresented: $expanded, arrowEdge: .top) {
        VStack(alignment: .leading, spacing: 9) {
          Text(result.status + " 个应用").font(.headline)
          if let comparison = result.comparison {
            Text("全机可用内存").font(.callout).foregroundStyle(.secondary)
            Text(comparison).font(.system(size: 16, weight: .medium)).monospacedDigit()
          }
          Text(result.change).fontWeight(.medium).monospacedDigit()
          if !result.items.isEmpty {
            Divider()
            ScrollView {
              VStack(spacing: 0) {
                ForEach(result.items) { item in
                  HStack(spacing: 8) {
                    Text(verbatim: item.name).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(item.status).foregroundStyle(.secondary).fixedSize()
                  }.lineLimit(1).frame(height: 24)
                }
              }
            }.frame(height: CGFloat(min(6, result.items.count)) * 24)
          } else if result.exited < result.total {
            Text("仍在运行 \(result.pending) · 被拒绝 \(result.refused) · 已跳过 \(result.skipped)")
          }
          if result.pending > 0 {
            Text("请在仍运行的应用中检查保存或退出提示。轻屿不会自动强退。")
              .fixedSize(horizontal: false, vertical: true)
          }
          if result.comparison != nil {
            Text("按退出前后全机可用内存的差值计算。其他应用的活动也会影响结果。")
              .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }
        }.lineLimit(nil).frame(width: 272, alignment: .leading).padding(15)
      }
  }
}
