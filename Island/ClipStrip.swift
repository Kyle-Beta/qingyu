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
  @ViewState private var expanded = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
    .onChange(of: state.focusToken, initial: true) {
      expanded = false
      searching = true
    }
    .onChange(of: state.searchToken) {
      expanded = true
      searching = true
    }
    .onChange(of: state.creating) { naming = state.creating }
  }

  @ViewBuilder private func header(_ width: CGFloat) -> some View {
    if state.confirmingClear {
      HStack(spacing: 12) {
        Text("清空所有历史、固定项目和分组？")
        Button("取消") {
          state.confirmingClear = false
          state.focusToken += 1
        }
        Button("确认清空", role: .destructive) { state.clear() }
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
      let right: CGFloat = 48
      let side = max(left, right)
      let reserved: CGFloat = (expanded || !state.query.isEmpty) ? 246 : 42
      let centered = width - 32 - side * 2 > reserved + 360
      let available = width - 32 - (centered ? side * 2 : left + right) - reserved
      HStack(spacing: 0) {
        leading.frame(width: centered ? side : nil, alignment: .leading)
        Spacer(minLength: 0)
        HStack(spacing: 6) {
          search
          if available > 350 || (available > 230 && state.groups.isEmpty) {
            tab(
              "剪贴板", symbol: "clock.arrow.circlepath",
              active: !state.pinnedOnly && state.group == nil
            ) {
              state.showGroup()
            }
            tab("已固定", symbol: "pin.fill", active: state.pinnedOnly) {
              state.showGroup(pins: true)
            }
          }
          if !state.groups.isEmpty && available > 150 {
            if state.groups.count <= 3 && available > 240 + CGFloat(state.groups.count) * 150 {
              ForEach(state.groups) { group in
                tab(group.name, symbol: "circle.fill", active: group.id == state.group) {
                  state.showGroup(group.id)
                }.contextMenu {
                  Button("移除分组，保留历史") { state.deleteGroup(group.id) }
                }
              }
            } else {
              Menu(state.groups.first { $0.id == state.group }?.name ?? "分组") {
                ForEach(state.groups) { group in
                  Button(group.name) { state.showGroup(group.id) }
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
        trailing.frame(width: centered ? side : nil, alignment: .trailing)
      }
    }
  }

  private var leading: some View {
    HStack(spacing: 8) {
      if !state.marked.isEmpty {
        Button {
          state.island()
        } label: {
          Label { Text("送到轻屿 \(state.marked.count) 项") } icon: { Image(nsImage: IslandMark.template) }
            .padding(.horizontal, 12).frame(height: 30)
            .foregroundStyle(Mono.inverse).background(Mono.ink, in: Capsule())
        }.help("按选择顺序送到轻屿  ⌘↩")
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

  private var trailing: some View {
    HStack(spacing: 8) {
      Menu {
        if !state.canPaste {
          Text("选中后按 ⌘V 粘贴")
          Divider()
        }
        Picker("筛选类型", selection: $state.filter) {
          Text("全部类型").tag(nil as ClipKind?)
          ForEach([ClipKind.text, .link, .image, .files], id: \.self) { type in
            Text(type.appearance.label).tag(Optional(type))
          }
        }.pickerStyle(.inline)
        if let group = state.group {
          Button("移除分组，保留历史") { state.deleteGroup(group) }
        }
        Divider()
        Button(state.enabled ? "暂停记录" : "恢复记录") { state.toggleRecording() }
        Button("剪贴板设置…") { state.settings() }
        Button("清空全部历史…") { state.confirmingClear = true }
        Button("关闭    Esc") { state.close() }
      } label: {
        Image(systemName: "ellipsis").font(.system(size: 18, weight: .bold))
          .foregroundStyle(.primary).frame(width: 36, height: 32)
      }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().tint(.primary)
        .accessibilityLabel("更多操作").help("筛选、暂停记录、设置与清空历史")
    }
  }

  private func tab(_ label: String, symbol: String, active: Bool, action: @escaping () -> Void)
    -> some View
  {
    Button(action: action) {
      HStack(spacing: 7) {
        Image(systemName: symbol).font(.system(size: symbol == "clock.arrow.circlepath" ? 15 : 12))
          .foregroundStyle(.secondary)
        Text(label).font(.system(size: 13, weight: active ? .semibold : .regular))
          .lineLimit(1).frame(maxWidth: 100).fixedSize(horizontal: true, vertical: false)
      }
      .padding(.horizontal, 10).frame(height: 28)
      .background(Color.primary.opacity(active ? 0.095 : 0), in: Capsule())
    }.buttonStyle(.plain)
      .accessibilityLabel(Text(label))
      .accessibilityAddTraits(active ? .isSelected : [])
  }

  private var search: some View {
    let open = expanded || !state.query.isEmpty
    return HStack(spacing: open ? 7 : 0) {
      Button {
        expanded.toggle()
        searching = true
      } label: {
        Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .medium))
          .frame(width: 28, height: 28)
      }.buttonStyle(.plain).accessibilityLabel("搜索剪贴板").help("搜索剪贴板  ⌘F")
      TextField("搜索内容或来源应用", text: $state.query)
        .textFieldStyle(.plain).focused($searching)
        .frame(minWidth: open ? 56 : 1, maxWidth: open ? 166 : 1).opacity(open ? 1 : 0.01)
      if open {
        Button {
          state.query = ""
          expanded = false
          searching = true
        } label: {
          Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
        }.buttonStyle(.plain).accessibilityLabel("清除搜索")
      }
    }
    .padding(.leading, 4).padding(.trailing, open ? 10 : 0).frame(height: 32)
    .background(Color.primary.opacity(open ? 0.07 : 0), in: Capsule())
  }

  private var placeholder: some View {
    VStack(spacing: 10) {
      Image(systemName: "doc.on.clipboard").font(.system(size: 32))
        .foregroundStyle(.secondary).frame(height: 44)
      if !state.feedback.isEmpty {
        Text(state.feedback)
        Button("剪贴板设置") { state.settings() }
      } else if state.filter != nil || !state.query.isEmpty {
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
        Text("仅在本机内存保留，退出即清空").foregroundStyle(.secondary)
      }
    }.padding(.bottom, 34)
  }

  private func cards(_ items: [ClipItem], width: CGFloat) -> some View {
    ScrollViewReader { scroller in
      ScrollView(.horizontal) {
        LazyHStack(spacing: 14) {
          ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
            ClipCard(state: state, item: item, number: index + 1)
              .frame(width: 240, height: 240).id(item.id)
          }
        }
        .padding(.top, 4)
        .frame(height: 244, alignment: .topLeading)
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
      if !state.feedback.isEmpty {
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
  private let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)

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
      card(image: image, compactDetail: showNumber || rank != nil)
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
          }.help("送到轻屿  ⌘↩").accessibilityLabel("送到轻屿")
          if item.isImagePreview || item.isPreviewPending {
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
          }.help(pinTitle).accessibilityLabel(pinTitle)
        }
      }.foregroundStyle(Mono.ink).buttonStyle(.plain).font(.system(size: 12, weight: .medium))
        .padding(.vertical, 3).padding(.horizontal, hovered ? 5 : 0)
        .background(hovered ? Mono.ink.opacity(0.09) : Color.clear, in: Capsule())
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
        }.buttonStyle(.plain).padding(.bottom,9)
      }
    }
    .overlay(alignment: .bottomLeading) {
      if showNumber {
        Text("⌘\(number)").font(.system(size: 11, weight: .medium)).monospacedDigit()
          .padding(.horizontal, 5).frame(height: 19)
          .foregroundStyle(image != nil ? Color.white : Color.primary)
          .background(
            image != nil ? Color.black.opacity(0.60) : Color.primary.opacity(0.07),
            in: RoundedRectangle(cornerRadius: 5)
          )
          .padding(.leading, 14).padding(.bottom, 13).allowsHitTesting(false)
      }
    }
    .overlay(alignment: .bottomTrailing) {
      if let rank {
        Text("\(rank)").font(.system(size: 12, weight: .semibold)).monospacedDigit()
          .foregroundStyle(Mono.inverse).frame(width: 23, height: 23)
          .background(Mono.ink, in: Circle()).padding(.trailing, 14).padding(.bottom, 11)
          .allowsHitTesting(false)
      }
    }
    .background(Color(nsColor: .controlBackgroundColor))
    .clipShape(shape)
    .overlay(alignment: .top) {
      if selected {
        Capsule().fill(Mono.ink).frame(width: 34, height: 3).padding(.top, 5)
          .allowsHitTesting(false)
      }
    }
    .shadow(color: .black.opacity(hovered ? 0.15 : 0.09), radius: hovered ? 5 : 3, y: 2)
    .onHover { hovered = $0 }
    .contextMenu { cardActions(pinTitle, shortcuts: true) }
  }

  @ViewBuilder private func cardActions(_ pinTitle: String, shortcuts: Bool) -> some View {
    if item.isImagePreview || item.isPreviewPending {
      Button(shortcuts ? "快速查看    空格" : "快速查看") { state.requestPreview(item) }
    }
    if let tip = item.suggestion { Button(tip.title) { state.useSuggestion(item) } }
    Button(shortcuts ? "送到轻屿    ⌘↩" : "送到轻屿") { state.island(item) }
    Button(pinTitle) { state.pin(item) }
    ForEach(state.groups) { group in
      Button(group.members.contains(item.id) ? "移出「\(group.name)」" : "加入「\(group.name)」") {
        state.toggleMembership(item, in: group.id)
      }
    }
    if shortcuts { Divider() }
    Button("从历史移除") { state.remove(item) }
  }

  private func imageBody(_ image: NSImage?, tint: Color) -> some View {
    ZStack {
      LinearGradient(
        colors: [tint.opacity(0.12), tint.opacity(0.035)],
        startPoint: .topLeading, endPoint: .bottomTrailing)
      if let image {
        Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
      } else if item.isPreviewPending {
        ProgressView().controlSize(.small).accessibilityLabel("正在载入图片")
      } else {
        Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary)
      }
    }
    .frame(width: 240, height: 188).clipped()
    .overlay(alignment: .bottom) {
      if hovered && image != nil {
        VStack(spacing: 2) {
          if item.kind == .files {
            Text(item.title).font(.system(size: 12, weight: .medium)).truncationMode(.middle)
          }
          Text(item.detail).font(.system(size: 11)).monospacedDigit()
        }
        .lineLimit(1).foregroundStyle(.white).padding(.horizontal, 48)
        .frame(maxWidth: .infinity, minHeight: 44)
        .padding(.top, 22).padding(.bottom, 3)
        .background(
          LinearGradient(
            colors: [.clear, .black.opacity(0.65), .black.opacity(0.78)],
            startPoint: .top, endPoint: .bottom))
      }
    }
    .contentShape(shape)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      item.isPreviewPending ? "\(item.title)，正在载入" : "\(item.title)，\(item.detail)")
  }

  private func card(image: NSImage?, compactDetail: Bool) -> some View {
    let type = item.hasImageCard ? ClipKind.image.appearance : item.kind.appearance
    let tint = Mono.ink
    return VStack(spacing: 0) {
      HStack(spacing: 6) {
        VStack(alignment: .leading, spacing: 1) {
          Text(item.hasImageCard && item.kind == .files ? "图片文件" : (item.suggestion?.category ?? type.label))
            .font(.system(size: 15, weight: .semibold)).lineLimit(1)
          TimelineView(.periodic(from: item.date, by: 60)) { time in
            let minutes = max(0, Int(time.date.timeIntervalSince(item.date) / 60))
            Group {
              if minutes == 0 {
                Text("现在")
              } else if minutes < 60 {
                Text("\(minutes) 分钟前")
              } else if minutes < 1440 {
                Text("\(minutes / 60) 小时前")
              } else {
                Text(item.date, style: .date)
              }
            }.font(.system(size: 12)).foregroundStyle(Mono.muted).lineLimit(1)
          }
        }.frame(maxWidth: hovered ? 80 : 116, alignment: .leading)
        Spacer()
        if hovered {
          Color.clear.frame(width: 60, height: 52)
        } else if let icon = item.sourceIcon {
          Image(nsImage: icon).resizable().interpolation(.high).scaledToFit().frame(
            width: 30, height: 30
          )
          .padding(.trailing, 15).accessibilityHidden(true)
        } else {
          Image(systemName: type.symbol).font(.system(size: 25, weight: .medium))
            .frame(width: 56, height: 52).foregroundStyle(Mono.muted)
        }
      }.padding(.leading, 16).frame(height: 52)
        .foregroundStyle(Mono.ink).background(Mono.ink.opacity(0.055)).clipped()
      if item.hasImageCard {
        imageBody(image, tint: tint)
      } else {
        preview.frame(
          maxWidth: .infinity, maxHeight: .infinity,
          alignment: item.kind == .text ? .topLeading : .center
        )
        .padding(.horizontal, 16).padding(.top, 10)
        Text(item.suggestion == nil || compactDetail ? item.detail : "").font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
          .foregroundStyle(.secondary).frame(height: 34)
          .padding(.horizontal, compactDetail ? 48 : 18).padding(
            .bottom, 5)
      }
    }.frame(width: 240, height: 240).contentShape(shape)
  }

  @ViewBuilder private var preview: some View {
    switch item.kind {
    case .text:
      Text(item.title).font(.system(size: 13)).lineSpacing(1.5).lineLimit(8)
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
        Text(item.title).fontWeight(.medium).lineLimit(2)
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
