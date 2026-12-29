import SwiftUI

/// The drag stays inside this view. Never use the system pasteboard or persist
/// intermediate positions while a pointer moves over adjacent rows.
struct ToolbarMove {
  static let rowHeight: CGFloat = 34
  let source: Int
  let destination: Int
  let distance: CGFloat

  init?(source: Int, count: Int, translation: CGFloat) {
    guard source >= 0, source < count, translation.isFinite else { return nil }
    self.source = source
    let height = Self.rowHeight
    distance = min(max(translation, -CGFloat(source) * height), CGFloat(count - 1 - source) * height)
    destination = source + Int((distance / height).rounded())
  }

  func offset(at index: Int) -> CGFloat {
    if index == source { return distance }
    if source < index && index <= destination { return -Self.rowHeight }
    if destination <= index && index < source { return Self.rowHeight }
    return 0
  }
}

struct ToolbarSettings: View {
  @ObservedObject var model: Model
  @GestureState private var drag: ToolbarMove?

  var body: some View {
    Section {
      Toggle("显示顶部工具栏", isOn: $model.profile.showToolbar)
      VStack(spacing: 0) {
        ForEach(Array(model.profile.order.enumerated()), id: \.element) { index, tool in
          row(tool, index: index)
        }
      }
      .disabled(!model.profile.showToolbar)
    } footer: {
      Text("拖动左侧把手调整顺序，也可右键上移或下移。隐藏后，右键点按面板顶部仍可使用这些操作。")
    }
  }

  private func move(_ tool: ToolItem, to index: Int) {
    guard let order = model.profile.reordering(tool, to: index) else { return }
    model.profile.order = order
  }

  private func row(_ tool: ToolItem, index: Int) -> some View {
    let active = drag?.source == index
    let count = model.profile.order.count
    return HStack(spacing: 8) {
      HStack(spacing: 8) {
        Image(systemName: "line.3.horizontal").foregroundStyle(.secondary).frame(width: 20)
        Text(tool.rawValue)
        Spacer()
      }
      .frame(height: ToolbarMove.rowHeight)
      .contentShape(Rectangle())
      .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
        .updating($drag) { value, state, _ in
          state = ToolbarMove(source: index, count: count, translation: value.translation.height)
        }
        .onEnded { value in
          if let change = ToolbarMove(source: index, count: count, translation: value.translation.height) {
            move(tool, to: change.destination)
          }
        })
      .focusable()
      .onKeyPress(.upArrow) { move(tool, to: index - 1); return .handled }
      .onKeyPress(.downArrow) { move(tool, to: index + 1); return .handled }
      .help("拖动或用上下方向键调整位置")
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(tool.rawValue + "排序")
      .accessibilityValue("第 \(index + 1) 项，共 \(count) 项")
      .accessibilityAdjustableAction { direction in
        move(tool, to: index + (direction == .increment ? 1 : -1))
      }
      Toggle("显示" + tool.rawValue, isOn: Binding(
        get: { model.profile.toolEnabled(tool) },
        set: { model.profile.setTool(tool, enabled: $0) }
      )).labelsHidden()
    }
    .contextMenu {
      Button("上移") { move(tool, to: index - 1) }.disabled(index == 0)
      Button("下移") { move(tool, to: index + 1) }.disabled(index == count - 1)
    }
    .background {
      if active {
        RoundedRectangle(cornerRadius: 6).fill(ButtonTheme.current.color.opacity(0.14))
      }
    }
    .offset(y: drag?.offset(at: index) ?? 0)
    .zIndex(active ? 1 : 0)
  }
}
