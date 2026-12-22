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
  @ObservedObject var state: ClipState
  @FocusState private var searching: Bool
  @FocusState private var naming: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private let groupColors: [Color] = [.red, .orange, .yellow, .teal, .indigo, .pink]
  private var searchOpen: Bool { state.searchEditing || !state.query.isEmpty }
  private var searchAnimation: Animation? { reduceMotion ? nil : .smooth(duration: 0.24) }

  var body: some View {
    let items = state.filtered
    GeometryReader { bounds in
      let width = bounds.size.width
      VStack(spacing: 0) {
        header(width)
          .frame(height: 60).padding(.horizontal, 16)
        if items.isEmpty {
          placeholder.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          cards(items, width: width)
        }
      }
      .frame(width: width, height: bounds.size.height)
    }
    .foregroundStyle(Color(nsColor: .labelColor))
    .tint(Mono.ink)
    // A delayed focus request must not reopen search after navigating or reopening the panel.
    .onChange(of: state.focusToken, initial: true) { focusSearch() }
    .onChange(of: state.searchToken) { focusSearch() }
    .onChange(of: state.creating) { naming = state.creating }
    .onChange(of: state.confirmingClear) {
      if !state.confirmingClear && !state.creating { searching = true }
    }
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
        Button("取消") {
          state.creating = false
          state.focusToken += 1
        }
        Button("创建") { state.addGroup() }
          .buttonStyle(.borderedProminent)
          .disabled(state.groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    } else {
      // Keep the tabs centered when both margins fit. Give the search field
      // priority over secondary controls on smaller displays.
      let left: CGFloat = !state.marked.isEmpty ? 256 : state.enabled ? 0 : 114
      let right: CGFloat = 0
      let side = max(left, right)
      let reserved: CGFloat = searchOpen ? 271 : 68
      let centered = width - 32 - side * 2 > reserved + 360
      let available = width - 32 - (centered ? side * 2 : left + right) - reserved
      HStack(spacing: 0) {
        leading.frame(width: centered ? side : nil, alignment: .leading)
        Spacer(minLength: 0)
        HStack(spacing: 6) {
          search
          typeFilter
          if available > 350 || (available > 230 && state.groups.isEmpty) {
            tab(
              "剪贴板", symbol: "clock.arrow.circlepath",
              active: !state.pinnedOnly && state.group == nil
            ) {
              state.showGroup()
            }.contextMenu { historyActions }
              .help("右键可管理剪贴板历史")
            tab("已固定", symbol: "pin.fill", active: state.pinnedOnly, tint: .orange) {
              state.showGroup(pins: true)
            }
          }
          if !state.groups.isEmpty && available > 150 {
            if state.groups.count <= 3 && available > 240 + CGFloat(state.groups.count) * 150 {
              ForEach(Array(state.groups.enumerated()), id: \.element.id) { index, group in
                tab(group.name, symbol: "circle.fill", active: group.id == state.group,
                    tint: groupColors[index % groupColors.count]) {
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
                ForEach(state.groups) { group in
                  Button(group.name) { state.showGroup(group.id) }
                }
                if let group = state.group {
                  Divider()
                  Button("移除分组，保留历史") { state.deleteGroup(group) }
                }
              }.lineLimit(1).frame(maxWidth: 110)
            }
          }
          if available > 42 {
            Button {
              state.groupName = ""
              state.creating = true
            } label: {
              Image(systemName: "plus").font(.system(size: 17, weight: .medium)).frame(
                width: 30, height: 30)
            }.buttonStyle(.plain).accessibilityLabel("新建分组").help("新建分组")
          }
        }
        Spacer(minLength: 0)
        Color.clear.frame(width: centered ? side : 0, height: 1).accessibilityHidden(true)
      }
      .animation(searchAnimation, value: searchOpen)
    }
  }

  private var leading: some View {
    HStack(spacing: 8) {
      if !state.marked.isEmpty {
        Button {
          state.island()
        } label: {
          Label { Text("送到Islet \(state.marked.count) 项") } icon: { Image(nsImage: IslandMark.template) }
            .padding(.horizontal, 12).frame(height: 30)
            .foregroundStyle(Mono.inverse).background(Mono.ink, in: Capsule())
        }.help("按选择顺序送到Islet  ⌘↩")
        Button {
          state.useSelection()
        } label: {
          Text(state.canPaste ? "合并粘贴" : "合并复制")
            .padding(.horizontal, 12).frame(height: 30)
            .background(Color.primary.opacity(0.08), in: Capsule())
        }
      } else if !state.enabled {
        Label("已暂停记录", systemImage: "pause.circle").foregroundStyle(.secondary)
      }
    }
    .buttonStyle(.plain).font(.system(size: 13, weight: .medium)).lineLimit(1)
  }

  private var typeFilter: some View {
    Menu {
      Picker("筛选类型", selection: Binding(get: { state.colorsOnly ? "颜色" : state.filter?.appearance.label ?? "全部类型" },
        set: { label in
          state.colorsOnly = label == "颜色"
          state.filter = [ClipKind.text, .link, .image, .files].first { $0.appearance.label == label }
        })) {
        Text("全部类型").tag("全部类型")
        Text("颜色").tag("颜色")
        ForEach([ClipKind.text, .link, .image, .files], id: \.self) { type in
          Text(type.appearance.label).tag(type.appearance.label)
        }
      }.pickerStyle(.inline)
    } label: {
      Image(systemName: "line.3.horizontal.decrease")
        .font(.system(size: 15, weight: .medium))
        .foregroundStyle(state.filter == nil && !state.colorsOnly ? Color.secondary : Color.accentColor)
        .frame(width: 26, height: 30)
    }
    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().tint(.primary)
    .accessibilityLabel("筛选类型").help(state.filter.map { "筛选：\($0.appearance.label)" } ?? "按类型筛选")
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
    Button("剪贴板设置…") { state.settings() }
    Button("清空全部历史…") { state.requestClear() }
    Button("关闭    Esc") { state.close() }
  }

  private func tab(_ label: String, symbol: String, active: Bool, tint: Color = .secondary,
                   action: @escaping () -> Void)
    -> some View
  {
    Button(action: action) {
      HStack(spacing: 7) {
        Image(systemName: symbol).font(.system(size: symbol == "clock.arrow.circlepath" ? 16 : 12))
          .foregroundStyle(tint)
        Text(label).font(.system(size: 13, weight: active ? .semibold : .regular))
          .lineLimit(1).frame(maxWidth: 100).fixedSize(horizontal: true, vertical: false)
      }
      .padding(.horizontal, 10).frame(height: 30)
      .background(Color.primary.opacity(active ? 0.11 : 0), in: RoundedRectangle(cornerRadius: 8))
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

  private var search: some View {
    let open = searchOpen
    return HStack(spacing: 0) {
      Button {
        setSearch(open: !open || !state.query.isEmpty)
      } label: {
        Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .medium))
          .frame(width: 28, height: 28)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("搜索剪贴板")
      .accessibilityValue(open ? "已展开" : "已收起")
      .help("搜索剪贴板  ⌘F")

      TextField("搜索内容或来源应用", text: $state.query)
        .textFieldStyle(.plain)
        .focused($searching)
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
      .accessibilityLabel("清除搜索并收起")
      .opacity(open ? 1 : 0)
      .frame(width: open ? 22 : 0, alignment: .leading)
      .clipped()
      .allowsHitTesting(open)
      .accessibilityHidden(!open)
    }
    .padding(.leading, 4).padding(.trailing, open ? 8 : 0).frame(height: 32)
    .background(Color.primary.opacity(open ? 0.07 : 0), in: Capsule())
  }

  private var undoButton: some View {
    HStack(spacing: 8) {
      Text(state.feedback.isEmpty ? "已删除 \(state.deletedCount) 条记录" : state.feedback)
      Button(state.searchEditing ? "撤销删除" : "撤销  ⌘Z") { state.undoRemoval() }.buttonStyle(.link)
    }
  }

  private var placeholder: some View {
    VStack(spacing: 10) {
      Image(systemName: "doc.on.clipboard").font(.system(size: 32))
        .foregroundStyle(.secondary).frame(height: 44)
      if state.searchingHistory {
        ProgressView("正在搜索…").controlSize(.small)
      } else if state.canUndoRemoval {
        undoButton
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

  private func cards(_ items: [ClipItem], width: CGFloat) -> some View {
    ScrollViewReader { scroller in
      ScrollView(.horizontal) {
        LazyHStack(spacing: 19) {
          ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
            ClipCard(state: state, item: item, number: index + 1)
              .frame(width: 244, height: 246).id(item.id)
          }
        }
        .padding(.top, 5)
        .frame(height: 254, alignment: .topLeading)
      }
      .scrollIndicators(.never, axes: .horizontal)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .defaultScrollAnchor(.leading, for: .alignment)
      .contentMargins(.horizontal, 20, for: .scrollContent)
      .onChange(of: state.selectedID, initial: true) {
        guard let id = state.selectedID else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.13)) { scroller.scrollTo(id) }
      }
      .onChange(of: items.map(\.id)) {
        if let id = state.selectedID { scroller.scrollTo(id) }
      }
    }
    .id(state.focusToken)
    .overlay(alignment: .bottomTrailing) {
      if state.canUndoRemoval {
        undoButton.font(.caption).padding(.trailing, 24).padding(.bottom, 2)
      } else if !state.feedback.isEmpty {
        Text(state.feedback).font(.caption).padding(.trailing, 24).padding(.bottom, 2)
      }
    }
  }
}

private struct ClipCard: View {
  @ObservedObject var state: ClipState
  let item: ClipItem
  let number: Int
  @ViewState private var hovered = false
  @Environment(\.colorScheme) private var scheme
  private let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
  private let selectedBlue = Color(red: 0.08, green: 0.51, blue: 1)
  private var surface: Color {
    scheme == .dark ? Color(red: 0.125, green: 0.14, blue: 0.17) : Color.white
  }

  private var headerColor: Color {
    let name = item.sourceName?.lowercased() ?? ""
    if name.contains("chatgpt") || name.contains("codex") {
      return Color(red: 0.055, green: 0.10, blue: 0.22)
    }
    if name.contains("chrome") || name.contains("safari") {
      return Color(red: 0.16, green: 0.39, blue: 0.77)
    }
    switch item.kind {
    case .text, .link: return Color(red: 0.16, green: 0.39, blue: 0.77)
    case .image: return Color(red: 0.20, green: 0.32, blue: 0.60)
    case .files: return Color(red: 0.14, green: 0.30, blue: 0.39)
    }
  }

  var body: some View {
    let image = item.isImagePreview ? item.thumbnail : nil
    let rank = state.marked.firstIndex(of: item.id).map { $0 + 1 }
    let selected = state.marked.isEmpty ? state.selectedID == item.id : rank != nil
    let showNumber = state.showNumbers && number <= 9
    let pinTitle = item.pinned ? "取消固定" : "固定到最前"
    let source = item.sourceName.map { "来源应用，\($0)" }
    let status = [source, item.pinned ? "已固定" : nil, rank.map { "已选第 \($0) 项" }]
      .compactMap { $0 }.joined(separator: "，")
    Button {
      state.choose(item)
    } label: {
      card(image: image, showSuggestion: item.suggestion != nil && !showNumber && rank == nil)
    }
    .buttonStyle(.plain)
    .help(item.sourceName ?? "")
    .accessibilityHint(state.canPaste ? "粘贴到原应用" : "复制到剪贴板")
    .accessibilityValue(Text(status))
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityActions { cardActions(pinTitle, shortcuts: false) }
    .overlay(alignment: .topTrailing) {
      HStack(spacing: 4) {
        if hovered {
          Button {
            state.remove(item)
          } label: {
            Image(systemName: "xmark").frame(width: 24, height: 24)
          }.help("从历史移除").accessibilityLabel("从历史移除")
          Button {
            state.island(item)
          } label: {
            Image(nsImage: IslandMark.template).frame(width: 24, height: 24)
          }.help("送到Islet  ⌘↩").accessibilityLabel("送到Islet")
          if item.canPreview || item.isPreviewPending {
            Button {
              state.requestPreview(item)
            } label: {
              Image(systemName: "eye").frame(width: 24, height: 24)
            }.help("快速查看  空格").accessibilityLabel("快速查看")
          }
        }
        if hovered || item.pinned {
          Button {
            state.pin(item)
          } label: {
            Image(systemName: item.pinned ? "pin.fill" : "pin").frame(width: 24, height: 24)
          }.help(item.pinned ? "拖动图钉到其他固定卡片排序，点按取消固定" : pinTitle)
            .accessibilityLabel(pinTitle).draggable(item.id.uuidString)
        }
      }.foregroundStyle(.white).buttonStyle(.plain).font(.system(size: 12, weight: .medium))
        .padding(.vertical, 3).padding(.horizontal, hovered ? 5 : 0)
        .background(hovered ? Color.black.opacity(0.24) : Color.clear, in: Capsule())
        .padding(.top, 11).padding(.trailing, hovered ? 12 : 61)
    }
    .overlay(alignment: .bottom) {
      if let tip = item.suggestion, !showNumber, rank == nil {
        Button { state.useSuggestion(item) } label: {
          HStack(spacing:5) {
            if case let .color(r,g,b) = tip {
              Circle().fill(Color(red:Double(r)/255,green:Double(g)/255,blue:Double(b)/255))
                .overlay(Circle().stroke(.secondary.opacity(0.3))).frame(width:13,height:13)
            } else { Image(systemName: tip.category == "网址" ? "arrow.up.right" : "doc.on.doc") }
            Text(tip.title)
          }.font(.system(size:12,weight:.medium)).foregroundStyle(Mono.ink)
            .padding(.horizontal,11).frame(height:25).background(Mono.ink.opacity(0.09),in:Capsule())
        }.buttonStyle(.plain).padding(.bottom,4)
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
          .foregroundStyle(.white).frame(width: 21, height: 21)
          .background(Color(red: 0.13, green: 0.35, blue: 0.68), in: Circle())
          .padding(.trailing, 10).padding(.bottom, 5).allowsHitTesting(false)
      } else {
        Label("\(number)", systemImage: "text.justify.left")
          .font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
          .padding(.trailing, 10).padding(.bottom, 9)
          .accessibilityHidden(true).allowsHitTesting(false)
      }
    }
    .background(surface)
    .clipShape(shape)
    .overlay {
      shape.strokeBorder(selected ? selectedBlue : Color.primary.opacity(0.06),
                         lineWidth: selected ? 3 : 1)
        .allowsHitTesting(false)
    }
    .shadow(color: .black.opacity(hovered ? 0.15 : 0.09), radius: hovered ? 5 : 3, y: 2)
    .onHover { hovered = $0 }
    .dropDestination(for: String.self) { payloads, _ in
      guard let id = payloads.first.flatMap(UUID.init(uuidString:)) else { return false }
      return state.history.reorderPinned(id, before: item.id)
    }
    .contextMenu { cardActions(pinTitle, shortcuts: true) }
  }

  @ViewBuilder private func cardActions(_ pinTitle: String, shortcuts: Bool) -> some View {
    if item.canPreview || item.isPreviewPending {
      Button(shortcuts ? "快速查看    空格" : "快速查看") { state.requestPreview(item) }
    }
    if let tip = item.suggestion { Button(tip.title) { state.useSuggestion(item) } }
    Button(shortcuts ? "送到Islet    ⌘↩" : "送到Islet") { state.island(item) }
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

  private var highlightedTitle: Text {
    let term = state.searchTerm
    guard !term.isEmpty else { return Text(item.title) }
    let title = state.cardTitle(item)
    var output = AttributedString()
    var value = title
    while let range = value.localizedStandardRange(of: term), !range.isEmpty {
      output += AttributedString(value[..<range.lowerBound])
      var marked = AttributedString(value[range])
      marked.backgroundColor = Color.yellow.opacity(0.45)
      output += marked
      value = String(value[range.upperBound...])
    }
    output += AttributedString(value)
    return Text(output)
  }

  private func card(image: NSImage?, showSuggestion: Bool) -> some View {
    let type = item.hasImageCard ? ClipKind.image.appearance : item.kind.appearance
    return VStack(spacing: 0) {
      HStack(spacing: 4) {
        VStack(alignment: .leading, spacing: 2) {
          Text(item.hasImageCard && item.kind == .files ? "图片文件" : (item.suggestion?.category ?? type.label))
            .font(.system(size: 15, weight: .semibold)).lineLimit(1)
          TimelineView(.periodic(from: item.date, by: 60)) { time in
            let minutes = max(0, Int(time.date.timeIntervalSince(item.date) / 60))
            Group {
              if minutes == 0 { Text("现在") }
              else if minutes < 60 { Text("\(minutes) 分钟前") }
              else if minutes < 1440 { Text("\(minutes / 60) 小时前") }
              else { Text(item.date, style: .date) }
            }.font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.9))
          }.lineLimit(1)
        }.frame(maxWidth: hovered ? 82 : 132, alignment: .leading)
        Spacer(minLength: 0)
        if !hovered {
          Group {
            if let icon = item.sourceIcon {
              Image(nsImage: icon).resizable().interpolation(.high).scaledToFit()
                .frame(width: 43, height: 43)
            } else {
              Image(systemName: type.symbol).font(.system(size: 23, weight: .medium))
                .foregroundStyle(headerColor)
            }
          }
          .frame(width: 54, height: 54)
          .background(surface.opacity(0.97), in: UnevenRoundedRectangle(
            topLeadingRadius: 12, bottomLeadingRadius: 12))
          .accessibilityHidden(true)
        }
      }
      .padding(.leading, 14).frame(height: 54)
      .foregroundStyle(.white).background(headerColor)
      if item.hasImageCard {
        imageBody(image)
      } else if item.kind == .link {
        Image(systemName: "safari").font(.system(size: 34, weight: .regular))
          .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(Color.primary.opacity(0.035)).accessibilityHidden(true)
        highlightedTitle.lineLimit(2).truncationMode(.middle).font(.system(size: 12))
          .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 13).padding(.top, 7)
      } else {
        preview.frame(maxWidth: .infinity, maxHeight: .infinity,
                      alignment: item.kind == .text ? .topLeading : .center)
          .padding(.horizontal, 13).padding(.top, 10)
      }
      Text(showSuggestion ? "" : item.detail)
        .font(.system(size: 11)).monospacedDigit().lineLimit(1).truncationMode(.middle)
        .foregroundStyle(.secondary).frame(height: 29).padding(.horizontal, 48)
    }
    .frame(width: 244, height: 246).contentShape(shape)
  }

  @ViewBuilder private var preview: some View {
    switch item.kind {
    case .text:
      highlightedTitle.font(.system(size: 13)).lineSpacing(1.5).lineLimit(8)
        .multilineTextAlignment(.leading).truncationMode(.tail)
    case .link:
      VStack(spacing: 7) {
        Image(systemName: "globe").foregroundStyle(Mono.ink).font(.system(size: 29))
        Text(item.title).lineLimit(3).font(.callout)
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
        }
        highlightedTitle.fontWeight(.medium).lineLimit(2)
          .truncationMode(.middle).multilineTextAlignment(.center)
      }
    }
  }
}

struct ClipImagePreview: View {
  let item: ClipItem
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
        Color.black.opacity(0.05)
        if let image {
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
