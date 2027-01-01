import SwiftUI

private typealias ViewState<Value> = SwiftUI.State<Value>

extension ClipKind {
  fileprivate var appearance: (label: String, symbol: String) {
    switch self {
    case .text: return ("文本", "text.alignleft")
    case .link: return ("链接", "globe")
    case .image: return ("图片", "photo.fill")
    case .files: return ("文件", "folder.fill")
    }
  }
}

struct ClipStrip: View {
  static func highlight(_ title: String, matching term: String) -> AttributedString {
    var output = AttributedString()
    let highlight = ButtonTheme.current.color.opacity(0.22)
    var value = title[...]
    while let range = value.localizedStandardRange(of: term), !range.isEmpty {
      output += AttributedString(value[..<range.lowerBound])
      var marked = AttributedString(value[range])
      marked[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = highlight
      output += marked
      value = value[range.upperBound...]
    }
    output += AttributedString(value)
    return output
  }

  @ObservedObject var state: ClipState
  let session: UUID
  @AppStorage("commands.smart") private var smart = true
  @ViewState private var position = ScrollPosition()
  @ViewState private var offset: CGFloat = 0
  @ViewState private var maxOffset: CGFloat = 0
  @FocusState private var searching: Bool
  @FocusState private var naming: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var searchOpen: Bool { state.searchEditing || !state.query.isEmpty }
  private var searchAnimation: Animation? { reduceMotion ? nil : .smooth(duration: 0.24) }

  private var pageIndex: Int {
    if let id = state.group, let index = state.groups.firstIndex(where: { $0.id == id }) { return index + 2 }
    return state.pinnedOnly ? 1 : 0
  }

  var body: some View {
    let items = state.filtered
    GeometryReader { bounds in
      let width = bounds.size.width
      VStack(spacing: 0) {
        header(width)
          .frame(height: 56).padding(.horizontal, 20)
        ZStack {
          if items.isEmpty {
            placeholder.frame(maxWidth: .infinity, maxHeight: .infinity)
          } else {
            cards(items)
          }
        }
        .tabTransition(pageIndex, duration: state.pageDuration())
      }
      .frame(width: width, height: bounds.size.height)
    }
    .foregroundStyle(Color(nsColor: .labelColor))
    .isletButtonTheme()
    .overlay(alignment: .top) { Divider() }
    .onChange(of: state.searchToken) { focusSearch() }
    .disabled(state.pendingLinkPrompt != nil)
    .accessibilityHidden(state.pendingLinkPrompt != nil)
    .overlay {
      if let prompt = state.pendingLinkPrompt, let item = state.pendingLinkItem,
        let address = CommandInput(item.payload).text
      {
        linkConfirmation(address, task: prompt.task)
      }
    }
  }

  // The matching title may be unrelated to the URL, and a card preview can
  // truncate its query. Show the entire address before submitting a link.
  private func linkConfirmation(_ address: String, task: String) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      Label("AI " + task, systemImage: "sparkles").font(.headline)
      Text("将完整链接及其参数发送给 AI 服务？")
      ScrollView {
        Text(verbatim: address)
          .font(.system(size: 13, design: .monospaced))
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(10)
      }
      .background(.background, in: RoundedRectangle(cornerRadius: 8))
      HStack {
        Spacer()
        Button("取消") { state.pendingLinkPrompt = nil }
        Button("发送链接") { state.confirmLinkAI() }.buttonStyle(.borderedProminent)
      }
    }
    .padding(20)
    .frame(maxWidth: 600, maxHeight: 270)
    .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 15))
    .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.thinMaterial)
    .isletButtonTheme()
  }

  @ViewBuilder private func header(_ width: CGFloat) -> some View {
    if state.confirmingClear {
      let count = state.pendingDeletionCount
      HStack(spacing: 12) {
        Text(count > 0 ? "从剪贴板历史删除选中的 \(count) 条记录？" : "清空所有历史、固定项目和分组？")
        Button("取消") { state.cancelRemoval() }
        Button(count > 0 ? "删除 \(count) 条" : "确认清空", role: .destructive) { state.confirmRemoval() }
          .buttonStyle(.borderedProminent).tint(.red)
      }
    } else if state.creating {
      HStack {
        TextField("分组名称", text: $state.groupName)
          .textFieldStyle(.roundedBorder).frame(width: 185).focused($naming)
          .task {
            // Wait for the search field to release the window's field editor.
            await Task.yield()
            guard !Task.isCancelled, state.creating else { return }
            naming = true
          }
        Button("取消") {
          state.creating = false
          state.focusToken += 1
        }
        Button("创建") { state.addGroup() }
          .buttonStyle(.borderedProminent)
          .disabled(state.groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    } else {
      let multi = !state.marked.isEmpty
      let room = width - (multi ? 235 : 0)
      HStack(spacing: 8) {
        if multi {
          Button { state.island() } label: {
            Label("送到暂存区 \(state.marked.count) 项", systemImage: "tray.and.arrow.down")
          }.buttonStyle(.borderedProminent).help("按选择顺序送到暂存区  ⌘↩")
          let canMerge = state.canMergeSelection
          Button(state.canPaste ? "合并粘贴" : "合并复制") { state.useSelection() }
            .disabled(!canMerge)
            .help(canMerge ? "按选择顺序合并  ↩" : ClipState.mixedSelectionHint)
          Divider().frame(height: 18)
        } else if width >= 880 {
          Label("剪贴板历史", systemImage: "clock.arrow.circlepath")
            .font(.system(size: 14, weight: .semibold))
          Text("\(state.filtered.count) 条").monospacedDigit().foregroundStyle(.secondary)
            .padding(.trailing, 8)
        }
        if !state.enabled && room >= 780 {
          Label("已暂停记录", systemImage: "pause.circle").foregroundStyle(.secondary)
        }
        search(expanded: room >= 730 || searchOpen)
        typeFilter
        if room > 520 || !searchOpen {
          Divider().frame(height: 18)
          if state.groups.isEmpty {
            Picker("历史范围", selection: Binding(get: { state.pinnedOnly }, set: {
              state.showGroup(pins: $0)
            })) {
              Text("全部").tag(false)
              Text("已固定").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 138)
            .contextMenu { historyActions }
          } else {
            tab("全部", symbol: "clock.arrow.circlepath",
                active: !state.pinnedOnly && state.group == nil) { state.showGroup() }
              .contextMenu { historyActions }
            tab("已固定", symbol: "pin.fill", active: state.pinnedOnly) { state.showGroup(pins: true) }
            groups(expanded: room >= 940 + 142 * CGFloat(state.groups.count))
          }
        }
        Spacer(minLength: 0)
        if room > 580 {
          Button { newGroup() } label: { IslandToolGlyph(symbol: "plus") }
            .buttonStyle(.plain).accessibilityLabel("新建分组").help("新建分组")
        }
        Menu {
          if room <= 580 { Button("新建分组…") { newGroup() } }
          if room <= 520 && searchOpen {
            Button("全部") { state.showGroup() }
            Button("已固定") { state.showGroup(pins: true) }
            ForEach(state.groups) { group in Button(group.name) { state.showGroup(group.id) } }
            Divider()
          }
          historyActions
        } label: { IslandToolGlyph(symbol: "ellipsis") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("管理剪贴板").help("管理剪贴板")
        Button { state.close() } label: { IslandToolGlyph(symbol: "xmark") }
          .buttonStyle(.plain).accessibilityLabel("关闭剪贴板历史").help("关闭剪贴板历史  Esc")
      }
      .lineLimit(1).animation(searchAnimation, value: searchOpen)
    }
  }

  private func newGroup() {
    state.groupName = ""
    state.creating = true
  }

  @ViewBuilder private func groups(expanded: Bool) -> some View {
    if state.groups.count <= 3 && expanded {
      ForEach(state.groups) { group in
        tab(group.name, symbol: "folder", active: group.id == state.group) {
          state.showGroup(group.id)
        }.draggable("islet-group-" + group.id.uuidString)
          .dropDestination(for: String.self) { strings, _ in
            guard let value = strings.first, value.hasPrefix("islet-group-"),
                  let from = state.groups.firstIndex(where: { "islet-group-" + $0.id.uuidString == value }),
                  let to = state.groups.firstIndex(where: { $0.id == group.id }) else { return false }
            var groups = state.groups
            groups.insert(groups.remove(at: from), at: to)
            state.groups = groups
            return true
          }.contextMenu {
            Button("移除分组，保留历史") { state.deleteGroup(group.id) }
          }
      }
    } else {
      Menu(state.groups.first { $0.id == state.group }?.name ?? "分组") {
        ForEach(state.groups) { group in Button(group.name) { state.showGroup(group.id) } }
        if let group = state.group {
          Divider()
          Button("移除分组，保留历史") { state.deleteGroup(group) }
        }
      }.lineLimit(1).frame(maxWidth: 110)
    }
  }

  private var typeFilter: some View {
    Menu {
      Picker("筛选类型", selection: Binding(get: { state.colorsOnly ? "颜色" : state.filter?.appearance.label ?? "全部类型" },
        set: { label in
          let colors = label == "颜色"
          let filter = [ClipKind.text, .link, .image, .files].first { $0.appearance.label == label }
          state.selectType(filter, colorsOnly: colors)
        })) {
        Text("全部类型").tag("全部类型")
        Text("颜色").tag("颜色")
        ForEach([ClipKind.text, .link, .image, .files], id: \.self) { type in
          Text(type.appearance.label).tag(type.appearance.label)
        }
      }.pickerStyle(.inline)
    } label: {
      IslandToolGlyph(symbol: "line.3.horizontal.decrease", selected: state.filter != nil || state.colorsOnly)
    }
    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    .accessibilityLabel("筛选类型")
    .accessibilityValue(state.colorsOnly ? "颜色" : state.filter?.appearance.label ?? "全部类型")
    .help(state.colorsOnly ? "仅显示颜色" : state.filter.map { "仅显示" + $0.appearance.label } ?? "按类型筛选")
  }

  @ViewBuilder private var historyActions: some View {
    if !state.canPaste {
      Text("选中后按 ⌘V 粘贴")
      Divider()
    }
    Button(state.enabled ? "暂停记录" : "恢复记录") { state.toggleRecording() }
    if state.enabled {
      Button("暂停 10 分钟") { state.pause(600) }
      Button("暂停 1 小时") { state.pause(3600) }
    }
    Divider()
    Button("剪贴板设置…") { state.settings() }
    Button("清空全部历史…") { state.requestClear() }
    Button("关闭    Esc") { state.close() }
  }

  private func tab(_ label: String, symbol: String, active: Bool,
                   action: @escaping () -> Void)
    -> some View
  {
    Button(action: action) {
      HStack(spacing: 7) {
        Image(systemName: symbol).font(.system(size: symbol == "clock.arrow.circlepath" ? 16 : 12))
          .foregroundStyle(active ? ButtonTheme.current.color : Color.secondary)
        Text(label).font(.system(size: 13, weight: active ? .semibold : .regular))
          .lineLimit(1).frame(maxWidth: 100).fixedSize(horizontal: true, vertical: false)
      }
      .padding(.horizontal, 10).frame(height: 30)
      .background(ButtonTheme.current.color.opacity(active ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 8))
    }.buttonStyle(.plain)
      .accessibilityLabel(Text(label))
      .accessibilityAddTraits(active ? .isSelected : [])
  }

  private func setSearch(open: Bool) {
    state.searchEditing = open
    focusSearch()
  }

  private func focusSearch() {
    // Keep one field editor alive at all widths, so clicking search or typing
    // directly never replaces the editor or interrupts text composition.
    if !state.creating && !state.confirmingClear { searching = true }
  }

  private func search(expanded open: Bool) -> some View {
    return HStack(spacing: 0) {
      Button {
        setSearch(open: !state.searchEditing || !state.query.isEmpty)
      } label: {
        Image(systemName: "magnifyingglass").font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
          .frame(width: 28, height: 28)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("搜索剪贴板")
      .accessibilityValue(open ? "已展开" : "已收起")
      .help("搜索剪贴板  ⌘F")

      TextField("搜索内容或来源应用", text: $state.query)
        .textFieldStyle(.plain)
        .focused($searching)
        .task(id: state.focusToken) {
          // Request focus after the group field has left the window. Removing
          // this field cancels pending requests, including on panel dismissal.
          await Task.yield()
          guard !Task.isCancelled else { return }
          focusSearch()
        }
        .simultaneousGesture(TapGesture().onEnded { state.searchEditing = true })
        .frame(width: 166, alignment: .leading)
        .frame(width: open ? 166 : 1, alignment: .leading)
        .clipped()
        .opacity(open ? 1 : 0.01)
        .accessibilityHidden(!open)
        .padding(.leading, open ? 7 : 0)

      Button {
        state.query = ""
        setSearch(open: false)
      } label: {
        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
          .frame(width: 22, height: 28)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("清除搜索")
      .opacity(searchOpen ? 1 : 0)
      .frame(width: open ? 22 : 0, alignment: .leading)
      .clipped()
      .allowsHitTesting(searchOpen)
      .accessibilityHidden(!searchOpen)
    }
    .padding(.leading, 4).padding(.trailing, open ? 8 : 0).frame(height: 32)
    .background(Color.primary.opacity(open ? 0.055 : 0), in: RoundedRectangle(cornerRadius: 8))
    .overlay {
      if state.searchEditing && searching {
        RoundedRectangle(cornerRadius: 8).strokeBorder(ButtonTheme.current.color, lineWidth: 1.5)
          .allowsHitTesting(false)
      }
    }
  }

  private var undoButton: some View {
    HStack(spacing: 8) {
      Text("已删除 \(state.deletedCount) 条记录")
      if let deadline = state.undoDeadline { ClipUndoCountdown(deadline: deadline) }
      Button(state.searchEditing ? "撤销删除" : "撤销  ⌘Z") { state.undoRemoval() }.isletLink()
        .help("撤销最近一次删除，可连续撤销")
    }
  }

  private var placeholder: some View {
    VStack(spacing: 10) {
      Image(systemName: state.query.isEmpty ? "doc.on.clipboard" : "magnifyingglass")
        .font(.system(size: 32)).symbolRenderingMode(.hierarchical).foregroundStyle(ButtonTheme.current.color).frame(height: 44)
      if state.searchingHistory {
        ProgressView("正在搜索…").controlSize(.small)
      } else if state.canUndoRemoval {
        undoButton
        if !state.feedback.isEmpty { Text(state.feedback).foregroundStyle(.secondary) }
      } else if !state.feedback.isEmpty {
        Text(state.feedback)
        HStack {
          Button("查看全部") { state.feedback = ""; state.showGroup() }
          Button("剪贴板设置") { state.settings() }
        }
      } else if state.filter != nil || state.colorsOnly || !state.query.isEmpty {
        Text("没有匹配的内容").font(.headline)
        Button("查看全部") { state.showGroup() }
      } else if state.group != nil {
        Text("右键点击剪贴板里的卡片，即可加入这个分组。")
        Button("返回剪贴板") { state.showGroup() }
      } else if state.pinnedOnly {
        Text("在卡片上点图钉，就能把常用内容放在这里。")
      } else if !state.enabled {
        Text("已暂停记录，新复制的内容不会加入历史。")
        Button("恢复记录") { state.toggleRecording() }
      } else {
        Text("复制的内容会出现在这里").font(.system(size: 16, weight: .semibold))
        Text("最多保留 \(state.history.capacity) 条，可在剪贴板设置中管理备份").foregroundStyle(.secondary)
      }
    }.padding(.bottom, 34)
  }

  private struct ScrollTarget: Equatable {
    let ids: [UUID]
    let selected: UUID?
  }

  private func cards(_ items: [ClipItem]) -> some View {
    ScrollViewReader { scroller in
      ScrollView(.horizontal) {
        LazyHStack(spacing: 14) {
          ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
            ClipCard(state: state, session: session, item: item, number: index + 1, smart: smart)
              .frame(width: 244, height: 236).id(item.id)
          }
        }
        .padding(.top, 5)
        .frame(height: 244, alignment: .topLeading)
      }
      .scrollIndicators(.never, axes: .horizontal)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .defaultScrollAnchor(.leading, for: .alignment)
      .contentMargins(.horizontal, 20, for: .scrollContent)
      .scrollPosition($position)
      .onScrollGeometryChange(for: CGPoint.self) { geometry in
        let insets = geometry.contentInsets
        let travel = geometry.contentSize.width + insets.leading + insets.trailing - geometry.containerSize.width
        return CGPoint(x: geometry.contentOffset.x + insets.leading, y: max(0, travel))
      } action: { _, metrics in
        offset = metrics.x
        maxOffset = metrics.y
      }
      .onReceive(state.wheelScroll) { delta in
        offset = min(maxOffset, max(0, offset + delta))
        position.scrollTo(x: offset)
      }
      .onChange(of: ScrollTarget(ids: items.map(\.id), selected: state.selectedID), initial: true) { old, new in
        guard let id = new.selected else { return }
        if old.ids != new.ids || old == new {
          // Filtering changes the entire list. Jump once to its new selection;
          // animate only keyboard navigation within an unchanged list.
          scroller.scrollTo(id)
        } else {
          withAnimation(reduceMotion ? nil : .easeOut(duration: 0.13)) { scroller.scrollTo(id) }
        }
      }
    }
    .id(state.focusToken)
    .overlay(alignment: .bottomLeading) {
      if state.creating || state.confirmingClear {
        // While the header owns the keyboard, Return acts on the dialog.
        EmptyView()
      } else if !state.canMergeSelection {
        HStack(spacing: 18) {
          if state.canUndoRemoval { undoButton }
          if !state.feedback.isEmpty { Text(state.feedback).help(state.feedback).layoutPriority(1) }
          Text(ClipState.mixedSelectionHint).help(ClipState.mixedSelectionHint)
        }
        .font(.caption).lineLimit(1).padding(.horizontal, 22).padding(.bottom, 6)
      } else if state.canUndoRemoval || !state.feedback.isEmpty {
        HStack(spacing: 18) {
          if state.canUndoRemoval { undoButton }
          if !state.feedback.isEmpty { Text(state.feedback).help(state.feedback) }
          if let hint = state.spaceHint {
            Text(hint).foregroundStyle(.secondary).layoutPriority(1)
          }
        }
        .font(.caption).lineLimit(1).padding(.horizontal, 22).padding(.bottom, 6)
      } else {
        HStack(spacing: 18) {
          if state.searchEditing {
            Text("↑ ↓  选择")
            Text("Esc  结束输入")
          } else {
            Text("← →  选择")
            if let hint = state.spaceHint { Text(hint) }
          }
          Text(state.canPaste ? "↩  粘贴" : "↩  复制")
          Text("⌘↩  送到暂存区")
        }
        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        .padding(.horizontal, 22).padding(.bottom, 6).allowsHitTesting(false)
      }
    }
  }
}

private extension ClipItem {
  // History limits URL parsing to 8 KB. A longer plain-text address (or
  // one copied with a trailing newline) still deserves the same review.
  var needsLinkReview: Bool {
    if kind == .link { return true }
    guard case .text(let text, let url, _) = payload else { return false }
    return url != nil || ClipPayload.hasAddressPrefix(text)
  }
}

extension ClipState {
  // Keep only the revision in the prompt. Removed or recopied entries must
  // never substitute a different URL after the user has reviewed it.
  var pendingLinkItem: ClipItem? {
    guard let prompt = pendingLinkPrompt else { return nil }
    return history.items.first {
      $0.id == prompt.id && $0.searchRevision == prompt.revision && allowsPreview($0)
    }
  }

  func requestQuickAI(_ item: ClipItem, task: String) {
    guard item.needsLinkReview else {
      quickAI(item, task)
      return
    }
    history.expire(after: lifetime())
    guard let current = history.items.first(where: { $0.id == item.id && $0.searchRevision == item.searchRevision }),
      allowsPreview(current), let address = CommandInput(current.payload).text
    else {
      feedback = "链接已过期、变化或移除，请重新选择。"
      return
    }
    do {
      _ = try CommandAI.Input(address)
      _ = cancelPreview()
      pendingLinkPrompt = LinkPrompt(id: current.id, revision: current.searchRevision, task: task)
    } catch {
      feedback = error.localizedDescription
    }
  }

  func confirmLinkAI() {
    guard let prompt = pendingLinkPrompt else { return }
    let item = pendingLinkItem
    pendingLinkPrompt = nil
    guard let item else {
      history.expire(after: lifetime())
      feedback = "链接已过期、变化或移除，请重新选择。"
      return
    }
    quickAI(item, prompt.task)
  }
}

private struct ClipCard: View {
  @ObservedObject var state: ClipState
  let session: UUID
  let item: ClipItem
  let number: Int
  let smart: Bool
  @ViewState private var hovered = false
  private let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
  private let surface = Color(nsColor: .controlBackgroundColor).opacity(0.60)

  var body: some View {
    let image = item.isImagePreview ? item.thumbnail : nil
    let rank = state.marked.firstIndex(of: item.id).map { $0 + 1 }
    let focused = state.selectedID == item.id
    let selected = state.marked.isEmpty ? focused : rank != nil
    let showNumber = state.showNumbers && number <= 9
    let pinTitle = item.pinned ? "取消固定" : "固定到最前"
    let source = item.sourceName.map { "来源应用，\($0)" }
    let status = [source, item.pinned ? "已固定" : nil, rank.map { "已选第 \($0) 项" }]
      .compactMap { $0 }.joined(separator: "，")
    Button {
      state.choose(item)
    } label: {
      card(image: image, showSuggestion: smart && (item.suggestion != nil || hovered || selected) && !showNumber && rank == nil)
    }
    .buttonStyle(.plain)
    .help(item.sourceName ?? "")
    // After a cleanup only the cards requested by the lazy stack need pixels.
    .task(id: item.needsThumbnail ? session : nil) {
      if !Task.isCancelled, item.needsThumbnail, state.historySession == session {
        state.history.rebuildThumbnail(item.id)
      }
    }
    .accessibilityHint(state.canPaste ? "粘贴到原应用" : "复制到剪贴板")
    .accessibilityValue(Text(status))
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityActions { cardActions(pinTitle, shortcuts: false) }
    .overlay(alignment: .topTrailing) {
      HStack(spacing: 2) {
        if hovered {
          Button {
            state.remove(item)
          } label: {
            Image(systemName: "xmark").frame(width: 24, height: 24)
          }.help("从历史移除").accessibilityLabel("从历史移除")
          Button {
            state.island(item)
          } label: {
            Image(systemName: "tray.and.arrow.down").frame(width: 24, height: 24)
          }.help("送到暂存区  ⌘↩").accessibilityLabel("送到暂存区")
          if let title = item.previewTitle {
            Button {
              state.requestPreview(item)
            } label: {
              Image(systemName: "eye").frame(width: 24, height: 24)
            }.help(focused ? title + "  空格" : title).accessibilityLabel(title)
          }
        }
        if hovered || item.pinned {
          Button {
            state.pin(item)
          } label: {
            Image(systemName: item.pinned ? "pin.fill" : "pin").frame(width: 24, height: 24)
          }.foregroundStyle(item.pinned ? ButtonTheme.current.color : Color.secondary)
            .help(item.pinned ? "拖动图钉到其他固定卡片排序，点按取消固定" : pinTitle)
            .accessibilityLabel(pinTitle).draggable(item.id.uuidString)
        }
      }.foregroundStyle(.secondary).buttonStyle(.plain).font(.system(size: 12, weight: .medium))
        .padding(.top, 13).padding(.trailing, 9)
    }
    .overlay(alignment: .bottom) {
      if let tip = item.suggestion, smart, !showNumber, rank == nil {
        Button { state.useSuggestion(item) } label: {
          HStack(spacing:5) {
            if case let .color(r,g,b) = tip {
              Circle().fill(Color(red:Double(r)/255,green:Double(g)/255,blue:Double(b)/255))
                .overlay(Circle().stroke(.secondary.opacity(0.3))).frame(width:13,height:13)
            } else { Image(systemName: tip.category == "网址" ? "arrow.up.right" : "doc.on.doc") }
            Text(tip.title)
          }.font(.system(size:12,weight:.medium)).foregroundStyle(ButtonTheme.current.color)
            .lineLimit(1).truncationMode(.middle).padding(.horizontal, 8).frame(maxWidth: 180).frame(height: 24)
        }.buttonStyle(.plain).padding(.bottom, 5)
      } else if smart, !showNumber, rank == nil, hovered || selected {
        Button { state.commands(item) } label: {
          Label("推荐操作", systemImage: "sparkles").font(.system(size:12,weight:.medium))
            .foregroundStyle(ButtonTheme.current.color).padding(.horizontal, 8).frame(height: 24)
        }.buttonStyle(.plain).padding(.bottom, 5)
      }
    }
    .overlay(alignment: .bottomLeading) {
      if showNumber {
        Text("⌘\(number)").font(.system(size: 11, weight: .medium)).monospacedDigit()
          .padding(.horizontal, 5).frame(height: 19)
          .foregroundStyle(Color.primary)
          .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
          .padding(.leading, 12).padding(.bottom, 6).allowsHitTesting(false)
      }
    }
    .overlay(alignment: .bottomTrailing) {
      if let rank {
        Text("\(rank)").font(.system(size: 11, weight: .semibold)).monospacedDigit()
          .foregroundStyle(.primary).padding(.horizontal, 4)
          .frame(minWidth: 21, minHeight: 21)
          .background(ButtonTheme.current.color.opacity(0.22), in: Capsule())
          .padding(.trailing, 10).padding(.bottom, 5).allowsHitTesting(false)
      } else {
        Text("\(number)")
          .font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
          .padding(.trailing, 10).padding(.bottom, 9)
          .accessibilityHidden(true).allowsHitTesting(false)
      }
    }
    .background(surface)
    .clipShape(shape)
    .overlay {
      shape.strokeBorder(focused || selected ? ButtonTheme.current.color : Color(nsColor: .separatorColor),
                         lineWidth: focused ? 2 : selected ? 1 : 0.5)
        .allowsHitTesting(false)
    }
    .shadow(color: .black.opacity(hovered ? 0.10 : 0.045), radius: 3, y: 1)
    .onHover { hovered = $0 }
    .dropDestination(for: String.self) { payloads, _ in
      guard let id = payloads.first.flatMap(UUID.init(uuidString:)) else { return false }
      return state.history.reorderPinned(id, before: item.id)
    }
    .contextMenu { cardActions(pinTitle, shortcuts: true) }
  }

  @ViewBuilder private func cardActions(_ pinTitle: String, shortcuts: Bool) -> some View {
    if let title = item.previewTitle {
      let space = shortcuts && state.selectedID == item.id ? "    空格" : ""
      Button(title + space) { state.requestPreview(item) }
    }
    if let tip = item.suggestion {
      Button(tip.title) { state.useSuggestion(item) }
    }
    if case .text = item.payload, CommandAI.saved != nil {
      // Only inspect the full text on invocation, never on a menu redraw.
      let review = item.needsLinkReview
      Button(review ? "AI 翻译链接地址…" : "AI 翻译为中文") {
        state.requestQuickAI(item, task: "翻译为中文")
      }
      Button(review ? "AI 润色链接地址…" : "AI 润色") {
        state.requestQuickAI(item, task: "润色")
      }
    }
    Button("用统一搜索处理…") { state.commands(item) }
    Button(shortcuts ? "送到暂存区    ⌘↩" : "送到暂存区") { state.island(item) }
    Button(pinTitle) { state.pin(item) }
    ForEach(state.groups) { group in
      Button(group.members.contains(item.id) ? "移出「\(group.name)」" : "加入「\(group.name)」") {
        state.toggleMembership(item, in: group.id)
      }
    }
    if shortcuts { Divider() }
    Button("从历史移除") { state.remove(item) }
  }

  private func imageBody(_ image: NSImage?) -> some View {
    ZStack {
      surface
      Canvas { context, size in
        let tile: CGFloat = 8
        var checks = Path()
        for row in 0..<Int(ceil(size.height / tile)) {
          for column in 0..<Int(ceil(size.width / tile)) where (row + column).isMultiple(of: 2) {
            let cell = CGRect(x: CGFloat(column) * tile, y: CGFloat(row) * tile,
                              width: tile, height: tile)
            checks.addRect(cell)
          }
        }
        context.fill(checks, with: .color(Color.primary.opacity(0.055)))
      }.accessibilityHidden(true)
      if let image {
        Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
      } else if item.isPreviewPending {
        ProgressView().controlSize(.small).accessibilityLabel("正在载入图片")
      } else {
        Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .clipped()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(item.isPreviewPending ? "\(item.title)，正在载入" : item.title)
  }

  private var highlightedTitle: Text { highlighted(state.cardTitle(item)) }

  private func highlighted(_ title: String) -> Text {
    let term = state.searchTerm
    guard !term.isEmpty else { return Text(title) }
    return Text(ClipStrip.highlight(title, matching: term))
  }

  private func card(image: NSImage?, showSuggestion: Bool) -> some View {
    let type = item.hasImageCard ? ClipKind.image.appearance : item.kind.appearance
    return VStack(spacing: 0) {
      HStack(spacing: 8) {
        Group {
          if let icon = item.sourceIcon {
            Image(nsImage: icon).resizable().interpolation(.high).scaledToFit()
          } else {
            Image(systemName: type.symbol).font(.system(size: 16, weight: .medium))
              .foregroundStyle(.secondary)
          }
        }.frame(width: 27, height: 27).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(item.hasImageCard && item.kind == .files ? "图片文件" : (item.suggestion?.category ?? type.label))
            .font(.system(size: 13, weight: .semibold)).lineLimit(1)
          TimelineView(.periodic(from: item.date, by: 60)) { time in
            let minutes = max(0, Int(time.date.timeIntervalSince(item.date) / 60))
            Group {
              if minutes == 0 { Text("现在") }
              else if minutes < 60 { Text("\(minutes) 分钟前") }
              else if minutes < 1440 { Text("\(minutes / 60) 小时前") }
              else { Text(item.date, style: .date) }
            }.font(.system(size: 11)).foregroundStyle(.secondary)
          }.lineLimit(1)
        }
        Spacer(minLength: hovered ? (item.previewTitle != nil ? 98 : 72) : 26)
      }
      .padding(.horizontal, 12).frame(height: 50)
      Divider().padding(.horizontal, 12)
      if item.hasImageCard {
        imageBody(image).clipShape(RoundedRectangle(cornerRadius: 7))
          .padding(.horizontal, 10).padding(.top, 8)
      } else {
        preview.frame(maxWidth: .infinity, maxHeight: .infinity,
                      alignment: item.kind == .text ? .topLeading : .center)
          .padding(.horizontal, 13).padding(.top, 10)
      }
      Text(showSuggestion ? "" : item.detail)
        .font(.system(size: 11)).monospacedDigit().lineLimit(1).truncationMode(.middle)
        .foregroundStyle(.secondary).frame(height: 34).padding(.horizontal, 43)
    }
    .frame(width: 244, height: 236).contentShape(shape)
  }

  @ViewBuilder private var preview: some View {
    switch item.kind {
    case .text:
      highlightedTitle.font(.system(size: 13)).lineSpacing(1.5).lineLimit(8)
        .multilineTextAlignment(.leading).truncationMode(.tail)
    case .link:
      VStack(spacing: 7) {
        Image(systemName: "globe").foregroundStyle(ButtonTheme.current.color).font(.system(size: 29))
        highlightedTitle.lineLimit(3).truncationMode(.middle).font(.callout)
        let match = state.matchedExcerpt(item)
        if match != item.title {
          (Text("匹配内容 · ") + highlighted(match))
            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
      }.multilineTextAlignment(.center)
    case .image:
      if let image = item.thumbnail {
        Image(nsImage: image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 8))
      } else {
        Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary)
      }
    case .files:
      VStack(spacing: 7) {
        if let image = item.thumbnail {
          Image(nsImage: image).resizable().scaledToFit().frame(width: 60, height: 60)
        } else {
          Image(systemName: "doc").font(.largeTitle).foregroundStyle(.secondary)
        }
        highlightedTitle.fontWeight(.medium).lineLimit(2)
          .truncationMode(.middle).multilineTextAlignment(.center)
      }
    }
  }
}

struct ClipImagePreview: View {
  let item: ClipItem
  @Environment(\.displayScale) private var displayScale
  @ViewState private var loaded: (id: UUID, image: NSImage)? = nil

  var body: some View {
    let image = loaded?.id == item.id ? loaded?.image : item.thumbnail
    let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
    VStack(spacing: 10) {
      HStack(spacing: 9) {
        if let source = item.sourceIcon {
          Image(nsImage: source).resizable().scaledToFit().frame(width: 24, height: 24)
        } else {
          Image(systemName: "photo").foregroundStyle(.secondary)
        }
        Text(item.title).font(.headline).truncationMode(.middle)
        Spacer(minLength: 0)
        Text(item.detail).font(.callout).monospacedDigit().foregroundStyle(.secondary)
      }.lineLimit(1).frame(height: 26).padding(.horizontal, 4)
      ZStack {
        Color.primary.opacity(0.05)
        if let image, item.isLongImagePreview, loaded?.id == item.id {
          ScrollView([.vertical, .horizontal]) {
            Image(nsImage: image).resizable().interpolation(.none)
              .frame(width: max(1, image.size.width / displayScale),
                     height: max(1, image.size.height / displayScale))
              .accessibilityLabel(item.title)
          }
        } else if let image {
          Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            .accessibilityLabel(item.title)
        } else {
          Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
    .padding(13)
    .background(.regularMaterial, in: shape)
    .task(id: item.id) {
      loaded = nil
      guard let image = await item.enlargedImage(), !Task.isCancelled else { return }
      loaded = (item.id, image)
    }
  }
}
