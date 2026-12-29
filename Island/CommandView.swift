import SwiftUI

struct CommandView: View {
  @ObservedObject var state: CommandPalette
  @ObservedObject var recorder: ScreenRecorder
  @FocusState private var focus: Bool
  @State private var hovered: String?

  private enum Layout {
    static let header: CGFloat = 56
    static let scopes: CGFloat = 38
    static let input: CGFloat = 42
    static let heading: CGFloat = 30
    static let row: CGFloat = 40
    static let footer: CGFloat = 36
    static let bottomInset: CGFloat = 6
    static let empty: CGFloat = 96
  }

  static func height(rows: Int, hasInput: Bool) -> CGFloat {
    let results = rows == 0 ? Layout.empty : CGFloat(min(rows, 8)) * Layout.row
    return Layout.header + (hasInput ? Layout.input : Layout.scopes) + Layout.heading
      + results + Layout.bottomInset + Layout.footer + 2
  }

  var body: some View {
    VStack(spacing: 0) {
      if let task = state.aiTask {
        ai(task)
      } else {
        searchBar
        if let input = state.input { attachment(input) } else { scopes }
        Divider()
        HStack(spacing: 6) {
          Text(state.heading).fontWeight(.medium).lineLimit(1)
          if state.searching {
            ProgressView().controlSize(.mini)
          }
          Spacer()
          if state.scope == .assistant {
            Text("回车直接发送")
          } else if state.input == nil {
            Text("⌘V  粘贴内容")
          } else {
            Text("Esc  返回")
          }
        }
        .font(.system(size: 12)).foregroundStyle(.secondary)
        .padding(.horizontal, 20).frame(height: Layout.heading)
        ZStack { list.id(state.input != nil) }
          .tabTransition(SearchScope.allCases.firstIndex(of: state.scope) ?? 0,
                         duration: state.model.profile.pageDuration)
          .padding(.bottom, Layout.bottomInset)
        Divider()
        footer
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
  }

  private func settings() {
    state.close()
    state.desktop.preferences.show(pane: .commands)
  }

  private var searchBar: some View {
    HStack(spacing: 10) {
      Image(systemName: state.scope == .assistant ? "sparkles" : "magnifyingglass")
        .font(.system(size: 18, weight: .medium)).foregroundStyle(.secondary)
      TextField(
        state.scope == .assistant ? "输入问题或粘贴原文…"
          : state.input == nil ? "搜索功能、剪贴板、暂存、截图文字和贴图" : "搜索可用操作",
        text: $state.query
      )
      .textFieldStyle(.plain).font(.system(size: 17)).focused($focus)
      .accessibilityLabel("统一搜索")
      .onAppear { DispatchQueue.main.async { focus = true } }
      if !state.query.isEmpty {
        Button {
          state.query = ""
          focus = true
        } label: {
          IslandToolGlyph(symbol: "xmark.circle.fill")
        }.help("清除搜索").accessibilityLabel("清除搜索")
      }
      Button(action: settings) { IslandToolGlyph(symbol: "slider.horizontal.3") }
        .help("统一搜索设置  ⌘,").accessibilityLabel("统一搜索设置")
    }
    .buttonStyle(.plain).padding(.leading, 20).padding(.trailing, 14).frame(height: Layout.header)
  }

  private var scopes: some View {
    let options = SearchScope.allCases.filter { $0 != .assistant || state.service != nil }
    return HStack(spacing: 10) {
      SlidingPicker(title: "搜索范围", options: options, label: \.rawValue,
                    selection: state.scope, duration: state.model.profile.pageDuration) { scope in
        state.scope = scope
        focus = true
      }
      .help("点按或拖动切换范围。「全部」只查已有的识别文字。要识别新图片，请选择「截图文字」或「贴图」。")
      if state.service == nil {
        Button("配置 AI 服务") {
          state.close()
          state.desktop.preferences.show(pane: .aiService)
        }.isletLink().fixedSize()
      }
    }
    .padding(.horizontal, 16).frame(height: Layout.scopes, alignment: .top)
  }

  private func attachment(_ input: CommandInput) -> some View {
    HStack(spacing: 8) {
      if let thumbnail = state.thumbnail {
        Image(nsImage: thumbnail).resizable().scaledToFit().frame(width: 28, height: 24)
          .clipShape(RoundedRectangle(cornerRadius: 4))
      } else {
        Image(systemName: input.text == nil ? "doc.on.doc" : "text.alignleft")
          .foregroundStyle(.secondary)
      }
      Text(input.preview).lineLimit(1).truncationMode(.middle)
      Spacer()
      Button {
        state.load(nil)
        focus = true
      } label: {
        IslandToolGlyph(symbol: "xmark")
      }.buttonStyle(.plain).accessibilityLabel("移除待处理内容").help("移除内容并返回搜索")
    }
    .padding(.leading, 10).padding(.trailing, 2).frame(height: 32)
    .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
    .padding(.horizontal, 16).frame(height: Layout.input, alignment: .top)
  }

  private var footer: some View {
    HStack(spacing: 15) {
      if state.fileAction != nil {
        Text("正在核对原图…")
        Spacer(minLength: 0)
        Button("取消") { state.back() }.isletLink().help("取消核对  Esc")
      } else if !state.feedback.isEmpty {
        Text(state.feedback).lineLimit(1).help(state.feedback)
      } else {
        if state.searching {
          Text("正在搜索…")
        } else if state.scope == .assistant {
          Text("⌘J  AI")
        } else if state.input == nil && state.scope == .all && state.query.isEmpty {
          Text("统一搜索")
        } else {
          Text("\(state.rows.count) 项结果").monospacedDigit()
        }
        Spacer(minLength: 0)
        if state.rows.indices.contains(state.index) {
          let row = state.rows[state.index]
          if state.input == nil && row.canStar {
            Text(state.favorites.contains(row.id) ? "⌘D  取消收藏" : "⌘D  收藏")
          } else if case .local = row.route {
            Text("⌘↩  处理")
          }
          Text("↑↓  选择")
          if canExecute(row) {
            Text(state.scope == .assistant ? "↩  发送" : "↩  执行")
          }
        }
      }
    }
    .font(.system(size: 12)).foregroundStyle(.secondary)
    .padding(.horizontal, 20).frame(maxWidth: .infinity, alignment: .leading)
    .frame(height: Layout.footer).background(.primary.opacity(0.035))
  }

  private var list: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 0) {
          if state.rows.isEmpty {
            VStack(spacing: 8) {
              if state.searching {
                ProgressView().controlSize(.small)
              } else {
                Image(systemName: "magnifyingglass").font(.title2)
                  .symbolRenderingMode(.hierarchical).foregroundStyle(ButtonTheme.current.color)
                Text(state.query.isEmpty ? "暂无" + state.scope.rawValue + "内容" : "没有匹配的结果")
              }
            }.foregroundStyle(.secondary).frame(maxWidth: .infinity).frame(height: Layout.empty)
          }
          ForEach(Array(state.rows.enumerated()), id: \.element.id) { index, item in
            row(item, index).id(item.id)
          }
        }
      }.scrollBounceBehavior(.basedOnSize)
        .onChange(of: state.index) {
          if state.rows.indices.contains(state.index) { proxy.scrollTo(state.rows[state.index].id) }
        }
        .onChange(of: state.rows.map(\.id), initial: true) {
          if state.rows.indices.contains(state.index) {
            proxy.scrollTo(state.rows[state.index].id, anchor: .top)
          }
        }
    }
  }

  private func canExecute(_ item: PaletteItem) -> Bool {
    if state.fileAction != nil { return false }
    if item.route == .cleanMemory { return !state.model.memoryCleanup.running }
    if item.route == .memoryOverview { return state.model.canOpenMemoryOverview }
    return item.route != .record || StatusAction.recording.enabled(recorder.phase)
  }

  private func row(_ item: PaletteItem, _ index: Int) -> some View {
    let active = index == state.index
    let hover = hovered == item.id
    let saved = state.favorites.contains(item.id)
    return HStack(spacing: 4) {
      Button {
        state.execute(item)
      } label: {
        HStack(spacing: 10) {
          Image(systemName: item.icon).font(.system(size: 14, weight: .medium))
            .foregroundStyle(active ? ButtonTheme.current.color : Color.secondary).frame(width: 20)
          if let location = item.location {
            VStack(alignment: .leading, spacing: 1) {
              Text(verbatim: item.title).font(.system(size: 14)).truncationMode(.middle)
              HStack(spacing: 4) {
                Text(verbatim: location.group).layoutPriority(1)
                Text("·")
                Text(verbatim: location.folder).truncationMode(.head)
              }.font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .help(location.group + " · " + location.folder)
          } else {
            Text(verbatim: item.title).lineLimit(1).font(.system(size: 14))
          }
          Spacer(minLength: 8)
          Text(hint(item)).lineLimit(1).foregroundStyle(.secondary).font(.system(size: 12))
            .layoutPriority(1)
        }.frame(height: Layout.row - 2).contentShape(Rectangle())
      }
      .disabled(!canExecute(item))
      .accessibilityAddTraits(active ? .isSelected : [])
      .contextMenu {
        if state.hasTextActions(item) {
          ForEach(["翻译为中文", "润色"], id: \.self) { task in
            Button("AI " + task) { state.processTextResult(item, task: task) }
          }
        }
      }
      if state.input == nil && item.canStar {
        Button {
          state.star(item)
        } label: {
          Image(systemName: saved ? "star.fill" : "star")
            .foregroundStyle(saved ? ButtonTheme.current.color : Color.secondary)
            .opacity(saved || active || hover ? 1 : 0)
            .frame(width: 28, height: 32).contentShape(Rectangle())
        }
        .help(saved ? "取消收藏" : "收藏")
        .accessibilityLabel((saved ? "取消收藏" : "收藏") + item.title)
      }
      Text(index < 9 && canExecute(item) ? "⌘\(index+1)" : "").font(.system(size: 12)).monospacedDigit()
        .foregroundStyle(.secondary).frame(width: 28)
    }
    .buttonStyle(.plain).padding(.horizontal, 10)
    .background(
      active ? ButtonTheme.current.color.opacity(0.14) : .primary.opacity(hover ? 0.055 : 0),
      in: RoundedRectangle(cornerRadius: 8, style: .continuous)
    )
    .onHover { inside in
      if inside { hovered = item.id } else if hovered == item.id { hovered = nil }
    }
    .padding(.horizontal, 10).frame(height: Layout.row)
  }

  private func hint(_ item: PaletteItem) -> String {
    switch item.route {
    case .local(let scope, _):
      let action = scope == .files ? "定位" : scope == .pins ? "显示" : "复制"
      return scope.rawValue + " · " + action
    case .record: return recorder.phase == .idle ? "录屏设置" : StatusAction.recording.title(recorder.phase)
    case .cleanMemory: return state.model.memoryCleanup.running ? "正在清理…" : "仅清理轻屿缓存和空闲内存"
    case .memoryOverview: return "全机用量与高占用应用"
    case .split(nil): return state.model.profile.splitWithOption ? "按住 Option（⌥）" : "打开轮盘"
    case .ai: return state.scope == .assistant ? "" : "直接发送"
    case .process(.jpg):
      let size = state.model.limit == 0 ? "不限大小" : "每张 ≤ \(state.model.limit/1000) KB"
      return state.input == nil ? fileHint + " · " + size : size
    case .useText: return "识别内容"
    case .process(let action) where state.input == nil:
      if [.translate, .qr, .note].contains(action) {
        return state.model.draft.isEmpty ? "请先粘贴文字" : "当前草稿"
      }
      fallthrough
    case .ocr, .rename, .share:
      if state.input != nil { return "" }
      return fileHint
    default: return state.favorites.contains(item.id) ? "" : state.section(item)
    }
  }

  private var fileHint: String {
    let count = state.model.activeEntries.count
    if count == 0 { return "选择文件…" }
    return state.model.selectionIDs.isEmpty ? "当前暂存 · \(count) 项" : "已选 \(count) 项"
  }

  private func ai(_ name: String) -> some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Image(systemName: "sparkles").font(.system(size: 18, weight: .medium))
          .foregroundStyle(ButtonTheme.current.color).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 3) {
          Text("AI " + name).font(.headline)
          if let service = state.service {
            Text(verbatim: service.model + " · " + service.endpoint.absoluteString)
              .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
              .help(service.endpoint.absoluteString)
          }
        }
        Spacer(minLength: 8)
        Button("返回  Esc") { state.back() }.fixedSize()
      }
      .padding(.horizontal, 20).frame(height: Layout.header)
      Divider()
      ScrollView {
        Text(verbatim: state.answer.isEmpty ? state.input?.text ?? "" : state.answer)
          .textSelection(.enabled).font(.system(size: 14)).lineSpacing(3)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 20).padding(.vertical, 14)
      }
      .scrollBounceBehavior(.basedOnSize)
      .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
      Divider()
      aiActions
    }
  }

  private var aiActions: some View {
    HStack(spacing: 10) {
      if state.sending {
        ProgressView().controlSize(.small)
        Text("正在处理…").foregroundStyle(.secondary)
        Spacer()
        Button("取消") { state.back() }
      } else if state.answer.isEmpty {
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        Text(verbatim: state.feedback.isEmpty ? "发送失败，可重新尝试。" : state.feedback)
          .font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        Button("重试") { state.send() }.buttonStyle(.borderedProminent).fixedSize()
      } else {
        Button("继续处理") {
          let text = state.answer
          state.back()
          state.load(.text(text))
        }
        Spacer()
        if !state.feedback.isEmpty { Text(state.feedback).font(.callout) }
        Button("复制结果") { state.copy(state.answer) }
          .buttonStyle(.borderedProminent).help("复制结果  ↩")
      }
    }
    .padding(.horizontal, 20).padding(.vertical, 12).background(.primary.opacity(0.035))
  }
}
