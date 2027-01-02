import SwiftUI
import Translation

private let ink = Color(nsColor: .labelColor)
private let soft = Color(nsColor: .secondaryLabelColor)

extension View {
  func shelfSurface(focused: Bool = false) -> some View {
    let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    return background(Color(nsColor: .controlBackgroundColor).opacity(0.42), in: shape)
      .clipShape(shape)
      .overlay {
        shape.strokeBorder(focused ? ButtonTheme.current.color : Color(nsColor: .separatorColor),
                           lineWidth: focused ? 1.5 : 0.5)
          .allowsHitTesting(false)
      }
  }
}

// A fixed target keeps the header stationary as controls change state.
struct IslandToolGlyph: View {
  let symbol: String
  var selected = false
  @Environment(\.isEnabled) private var enabled
  @State private var hovering = false
  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: 14, weight: .medium))
      .foregroundStyle(selected ? ButtonTheme.current.color : ink)
      .frame(width: 28, height: 28)
      .background {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(selected ? ButtonTheme.current.color.opacity(0.14) :
                  Color.primary.opacity(hovering && enabled ? 0.08 : 0))
      }
      .contentShape(Rectangle())
      .onHover { hovering = $0 }
      .animation(.easeOut(duration: 0.12), value: hovering)
  }
}

private struct PanelPages: View {
  @ObservedObject var model: Model
  @ObservedObject var live: IslandLive

  var body: some View {
    SlidingPicker(title: "面板视图", first: model.busy ? "进度" : "暂存",
                  second: live.attention == nil ? "实时" : "待处理",
                  isSecond: model.showingLive, duration: model.profile.pageDuration,
                  showsFocusEffect: model.shelfKeyboardNavigation) { next in
      model.closePreview()
      model.showingLive = next
    }
    .help(live.attention ?? "点按或左右拖动，切换暂存和实时视图")
  }
}

struct IslandView: View {
  @ObservedObject var model: Model
  @FocusState private var draftFocused: Bool
  @FocusState private var searchFocused: Bool
  // The model's Quick Look target is intentionally not published. Keep hover
  // rendering local so crossing a row doesn't notify every model subscriber.
  @State private var hoveredFile: UUID?
  enum Layout {
    static let inset: CGFloat = 18
    static let spacing: CGFloat = 14
    static let header: CGFloat = 28
    static let footer: CGFloat = 17
    static let margins = inset * 2 + spacing * 2 + header + footer
  }

  var body: some View {
    VStack(spacing: Layout.spacing) {
      header
      ZStack(alignment: .top) { page }
        .tabTransition(model.showingLive ? 1 : 0, duration: model.profile.pageDuration)
        // Reserve the same slot for intrinsic-height Live and flexible shelf pages.
        .frame(maxWidth: .infinity)
        .frame(height: model.cardSize.height - Layout.margins, alignment: .top)
      footer
    }
    .padding(.horizontal, 21).padding(.vertical, Layout.inset)
    .frame(width: model.cardSize.width, height: model.cardSize.height)
    .foregroundStyle(ink)
    .overlay {
      if model.hover {
        VStack(spacing: 12) {
          Image(systemName: "arrow.down.to.line").font(.system(size: 38, weight: .medium))
            .foregroundStyle(ButtonTheme.current.color)
          Text("松手放入轻屿").font(.title3.bold())
          Text(verbatim: "「\(model.groupName)」").font(.headline).foregroundStyle(soft)
            .lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal, 21)
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(.regularMaterial)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("松手放入轻屿的「\(model.groupName)」分组")
        .allowsHitTesting(false)
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    .isletButtonTheme()
  }

  @ViewBuilder private var page: some View {
    if model.showingLive && model.showingMemory {
      MemoryOverview(model: model)
    } else if model.showingLive {
      LiveBoard(model: model, live: model.live)
    } else if let action = model.operation {
      working(action)
    } else if let result = model.outcome {
      completed(result)
    } else if let mode = model.archiveScreen {
      ArchiveView(model: model, mode: mode)
    } else if model.fileSearch != nil {
      fileFinder
    } else {
      // Keep the picker mounted when leaving a blank draft for an empty shelf.
      workspace
    }
  }

  func tool(_ symbol: String, _ title: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      IslandToolGlyph(symbol: symbol, selected: symbol == "pin.fill")
    }.buttonStyle(.plain).help(title).accessibilityLabel(title)
  }
  var header: some View {
    let compact = model.profile.size == .compact
    return HStack(spacing: compact ? 1 : 3) {
      if model.parked.isEmpty {
        HStack(spacing: 5) {
          Image(nsImage: IslandMark.template).resizable().frame(width: 23, height: 18)
            .accessibilityHidden(true)
          Text("轻屿").font(.system(size: 15, weight: .semibold))
        }.fixedSize().help(model.hotkeyEnabled && !model.hotkeyFailed
                          ? "轻屿  " + model.profile.shortcuts.panel.title : "轻屿")
      } else {
        ShelfGroupMenu(model: model).frame(maxWidth: compact ? 64 : 85).clipped()
      }
      if model.busy || model.archiveScreen == nil || model.showingLive {
        PanelPages(model: model, live: model.live).padding(.leading, compact ? 5 : 9)
      }
      Spacer(minLength: 0)
      ForEach(model.profile.order, id: \.self) { item in
        // Keep observing the recorder even if its idle shortcut is hidden.
        if item == .recording || model.profile.toolVisible(item) { headerTool(item) }
      }
    }
    .frame(height: Layout.header)
    .contentShape(Rectangle())
    .contextMenu {
      Button(model.profile.showToolbar ? "隐藏顶部工具栏" : "显示顶部工具栏") {
        model.profile.showToolbar.toggle()
      }
      Button("自定义顶部工具栏…") { model.openToolbarSettings() }
      Divider()
      moreActions
    }
  }

  private var cannotShare: Bool {
    model.busy || model.showingLive || model.sharing || !model.hasShareItems || model.archiveScreen != nil
  }

  @ViewBuilder private func headerTool(_ item: ToolItem) -> some View {
    switch item {
    case .search:
      tool("magnifyingglass", "统一搜索  ⌘K") { model.openCommands(nil) }
    case .recording: RecordingButton(model: model, recorder: model.screenRecorder)
    case .share:
      tool("airplayaudio", model.outcome == nil ? "投送当前原件或文字" : "投送处理结果") { model.airDrop() }
        .disabled(cannotShare)
    case .camera:
      CaptureButton(model: model, capture: model.capture)
    case .clipboard:
      tool("clock.arrow.circlepath", "剪贴板历史  " + (model.clipHotkey ? model.profile.shortcuts.clipboard.title : "")) {
        model.openHistory()
      }
    case .pin:
      tool(model.pinned ? "pin.fill" : "pin", model.pinned ? "取消固定" : "固定面板") {
        model.pinned.toggle()
      }
    case .more:
      Menu {
        moreActions
      } label: {
        IslandToolGlyph(symbol: "ellipsis")
      }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多").help("更多")
    case .collapse:
      tool(model.capsuleEnabled && !model.empty ? "chevron.up" : "xmark", "收起面板  Esc") {
        model.hide()
      }.foregroundStyle(soft)
    }
  }

  @ViewBuilder private var moreActions: some View {
    Button("新建暂存分组…") { model.newGroup() }.disabled(!model.canSwitchGroup)
    if model.empty {
      Button("新建文字     ⌘N") {
        model.showingLive = false
        model.editing = true
        model.error = ""
      }.disabled(model.busy || model.archiveScreen != nil)
    }
    if !model.profile.toolVisible(.search) { Button("统一搜索     ⌘K") { model.openCommands(nil) } }
    if !model.profile.toolVisible(.recording) && model.screenRecorder.phase == .idle {
      Button("录屏…") { model.screenRecorder.configure(model) }.disabled(!ScreenRecorder.canImport(model))
    }
    if !model.profile.toolVisible(.camera) {
      Group {
        Button(StatusAction.capture.label.0) { model.capture.start(model) }
        CapturePinActions(model: model)
      }
      .disabled(model.capture.selecting || model.busy || model.archiveScreen != nil || model.outcome != nil)
    }
    if !model.profile.toolVisible(.clipboard) { Button("剪贴板历史") { model.openHistory() } }
    if !model.profile.toolVisible(.share) { Button("隔空投送") { model.airDrop() }.disabled(cannotShare) }
    if !model.profile.toolVisible(.pin) {
      Button(model.pinned ? "取消固定" : "固定面板") { model.pinned.toggle() }
    }
    if !model.profile.toolVisible(.collapse) { Button("收起面板     Esc") { model.hide() } }
    Divider()
    Button("设置…     ⌘,") { model.openSettings() }
    Button("退出轻屿") { NSApp.terminate(nil) }.disabled(model.busy)
  }

  var welcome: some View {
    VStack(spacing: 18) {
      Button { model.choose() } label: {
        VStack(spacing: 6) {
          Image(systemName: "tray.and.arrow.down")
            .font(.system(size: 37, weight: .regular))
            .symbolRenderingMode(.hierarchical).foregroundStyle(ButtonTheme.current.color)
            .padding(.bottom, 6)
          Text("拖入文件或文字").font(.system(size: 17, weight: .semibold))
          Text("也可以按 ⌘V 粘贴").foregroundStyle(soft).font(.system(size: 12))
        }.frame(maxWidth: .infinity).contentShape(Rectangle())
      }.buttonStyle(.plain).help("点击选取文件，或按 ⌘V 粘贴")
      HStack(spacing: 10) {
        Button { model.choose() } label: { Label("选取文件", systemImage: "folder") }
          .buttonStyle(.borderedProminent)
        Button { model.editing = true } label: {
          Label(model.draft.isEmpty ? "新建文字" : "打开草稿", systemImage: "square.and.pencil")
        }
        Button { model.capture.start(model) } label: {
          Label("截图", systemImage: "camera.viewfinder")
        }
      }.buttonStyle(.bordered).controlSize(.regular)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(nsColor: .controlBackgroundColor).opacity(0.34),
                in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 15, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.16), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        .allowsHitTesting(false)
    }
  }

  private func isSelected(_ item: Entry) -> Bool {
    model.fileSearch == nil ? model.selectionIDs.contains(item.id) : model.selectedID == item.id
  }

  private func rowDrag(_ item: Entry) -> some View {
    DragSource(urls: model.dragURLs(for: item.id),
               rowID: model.fileSearch == nil ? item.id : nil,
               onSelect: { model.selectFile(item.id, modifiers: $0) }, onSuccess: model.finishDrag)
  }

  private func selectionColor(_ item: Entry) -> Color {
    if isSelected(item) { return ButtonTheme.current.color.opacity(0.15) }
    return Color.primary.opacity(hoveredFile == item.id ? 0.055 : 0)
  }

  private func trackHover(_ inside: Bool, _ item: Entry) {
    if inside {
      hoveredFile = item.id
      model.hoveredID = item.id
    } else {
      if hoveredFile == item.id { hoveredFile = nil }
      if model.hoveredID == item.id { model.hoveredID = nil }
    }
  }

  private func tile(_ item: Entry) -> some View {
    VStack(spacing: 5) {
      Image(nsImage: model.previews[item.id] ?? item.icon)
        .resizable().scaledToFit().frame(height: 48)
        .task(id: model.previewRequest) { await model.preview(item) }.id(ObjectIdentifier(item))
      Text(item.url.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
    }.padding(8).frame(maxWidth: .infinity)
      .background(selectionColor(item), in: RoundedRectangle(cornerRadius: 8))
      .onHover { trackHover($0, item) }
      .onDisappear { trackHover(false, item) }
      .accessibilityAddTraits(isSelected(item) ? .isSelected : [])
      .overlay(rowDrag(item))
      .help(item.url.path)
      .contextMenu {
        Button("快速预览") { preview(item) }
        Button("前移") { model.moveEntry(item.id, by: -1) }
        Button("后移") { model.moveEntry(item.id, by: 1) }
        Button("移出暂存") { model.removeWithUndo([item.id]) }
      }
  }

  private func preview(_ item: Entry) {
    guard let index = model.entries.firstIndex(where: { $0.id == item.id }) else { return }
    if !isSelected(item) { model.selectFile(item.id) }
    model.togglePreview(index)
  }

  var fileFinder: some View {
    VStack(spacing: 10) {
      HStack(spacing: 10) {
        HStack(spacing: 7) {
          Image(systemName: "magnifyingglass").foregroundStyle(soft)
          TextField("按文件名查找", text: Binding(
            get: { model.fileSearch ?? "" },
            set: { if model.fileSearch != nil { model.fileSearch = $0 } }
          )).textFieldStyle(.plain).focused($searchFocused)
            .onSubmit { if let id = model.selectedID { model.locateFile(id) } }
          if model.fileSearch?.isEmpty == false {
            Button {
              model.fileSearch = ""
              searchFocused = true
            } label: {
              Image(systemName: "xmark.circle.fill").foregroundStyle(soft)
            }.buttonStyle(.plain).accessibilityLabel("清除查找内容")
          }
        }.padding(.horizontal, 10).frame(height: 30).shelfSurface(focused: searchFocused)
        Text("\(model.matches.count) / \(model.entries.count)").monospacedDigit()
          .foregroundStyle(soft).fixedSize()
        Button("完成") { model.fileSearch = nil }.buttonStyle(.bordered)
      }
      if model.matches.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: "doc.text.magnifyingglass").font(.system(size: 30)).foregroundStyle(soft)
          Text("没有匹配的文件").font(.headline)
          Text("试试文件名的一部分或扩展名").foregroundStyle(soft)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        fileList(model.matches, searching: true)
      }
    }.onChange(of: model.searchFocusRequest, initial: true) { searchFocused = true }
  }

  func fileList(_ items: [Entry], searching: Bool) -> some View {
    ScrollViewReader { proxy in
      ScrollView {
        if model.profile.grid && !searching {
          LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 6) {
            ForEach(items) { item in tile(item) }
          }.padding(6)
        } else {
          LazyVStack(spacing: 2) {
            ForEach(items) { item in row(item, searching: searching) }
          }.padding(6)
        }
      }.scrollHint().shelfSurface()
        .onChange(of: model.selectedID, initial: true) {
          if let id = model.selectedID { proxy.scrollTo(id) }
        }
        .onChange(of: model.fileSearch) {
          if let id = model.selectedID { proxy.scrollTo(id) }
        }
        .onChange(of: model.reorderCount) {
          if let id = model.selectedID { proxy.scrollTo(id) }
        }
    }
  }

  private var shelfToolbar: some View {
    let files = !model.editing && !model.entries.isEmpty
    let selected = files && !model.selectionIDs.isEmpty
    let compact = model.profile.size == .compact
    let clear = model.editing ? "清空草稿" : selected ? "移出所选 \(model.selectionIDs.count) 项" : "移出全部文件"
    return HStack(spacing: compact ? 1 : 3) {
      SlidingPicker(title: "暂存内容", first: selected ? "已选 \(model.selectionIDs.count)" : "文件 \(model.entries.count)",
                    second: model.draft.isEmpty ? "文字" : "文字 •",
                    isSecond: model.editing, duration: model.profile.pageDuration,
                    segmentWidth: 62) { editing in
        if !editing { draftFocused = false }
        model.selectShelfPage(editing: editing)
      }
      .help("点按或左右拖动，切换文件和文字草稿")
      Spacer(minLength: 2)
      if CommandPalette.smart && (files || (model.editing && !model.draft.isEmpty)) {
        tool("sparkles", "推荐操作") {
          model.openCommands(model.editing ? .text(model.draft) : .files(model.activeURLs, origin: .shelf(model.activeEntries)))
        }
      }
      if files {
        tool("pencil.line", "批量重命名") { model.renameFiles() }
          .disabled(!model.canRenameFiles)
        if model.entries.count > 1 {
          tool("magnifyingglass", "查找暂存文件  ⌘F") { model.findFile() }
        }
      }
      if files || model.editing {
        tool("plus", "添加文件或文件夹  ⌘O") { model.choose() }
      }
      tool("doc.on.clipboard", "粘贴  ⌘V") { model.accept(.general) }
      tool("trash", clear) {
        if selected { model.removeWithUndo(model.selectionIDs) } else { model.clearPage() }
      }
        .disabled(selected ? !model.canRemoveSelection : !model.canClearPage)
        .help(clear + "，10 秒内可撤销")
      if files {
        Divider().frame(height: 16).padding(.horizontal, 2)
        transferButton
      }
    }.frame(height: 28)
  }

  private var transferButton: some View {
    let scope = model.activeFileScope
    let batch = model.transferURLs
    let all = model.shelfURLs
    let copy = {
      guard model.canFindFile, model.transferURLs == batch else { return }
      model.copyShelf()
    }
    return ViewThatFits(in: .horizontal) {
      Label("拖出" + scope, systemImage: "arrow.up.right").fixedSize()
      Text("拖出" + scope).lineLimit(1).minimumScaleFactor(0.8)
    }
    .font(.system(size: 12, weight: .medium)).monospacedDigit()
    .foregroundStyle(ButtonTheme.current.color)
    .padding(.horizontal, 8).frame(height: 26)
    .background(ButtonTheme.current.color.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
    .overlay(DragSource(urls: batch, onClick: copy, onSuccess: model.finishDrag))
    .help("拖出\(scope)，或点按复制")
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("复制" + scope)
    .accessibilityAddTraits(.isButton)
    .accessibilityAction { copy() }
    .contextMenu {
      Button("复制" + scope, action: copy)
      if batch.count < all.count {
        Button("复制全部 \(all.count) 项") {
          guard model.canFindFile, model.shelfURLs == all else { return }
          model.copyShelf(all: true)
        }
        Button("全选     ⌘A") { model.selectAllFiles() }
      }
    }
  }

  var workspace: some View {
    let recommendation = model.editing
      ? model.draftRecommendation : model.fileRecommendation
    let suggested = CommandPalette.smart ? recommendation.suggestion : nil
    return VStack(spacing: 10) {
      shelfToolbar
      VStack(spacing: 10) {
        if model.editing {
          TextEditor(text: $model.draft)
            .font(.system(size: 14)).scrollContentBackground(.hidden)
            .focused($draftFocused)
            .task {
              // Let the picker finish handling mouse-up before focusing AppKit's text view.
              await Task.yield()
              if !Task.isCancelled, model.editing, !model.showingLive { draftFocused = true }
            }
            .accessibilityLabel("文字草稿")
            .padding(9)
            .overlay(alignment: .topLeading) {
              if model.draft.isEmpty {
                Text("输入或粘贴文字…").font(.system(size: 14)).foregroundStyle(.tertiary)
                  .padding(.leading, 14).padding(.top, 9)
                  .allowsHitTesting(false).accessibilityHidden(true)
              }
            }
            .shelfSurface(focused: draftFocused)
        } else if model.entries.isEmpty {
          welcome
        } else {
          fileList(model.entries, searching: false)
        }
        if !model.editing {
          CaptureActions(model: model, capture: model.capture)
        }
        if model.actions.contains(.unpack) {
          SecureField(
            model.activeEntries.count == 1 ? "解压密码（可选）" : "多个包使用同一密码（可选）", text: $model.settings.password
          )
          .textFieldStyle(.roundedBorder)
        }
        if model.actions.contains(.jpg) {
          HStack {
            Text("每张 JPG 上限").font(.caption).foregroundStyle(soft)
            Picker("", selection: $model.limit) {
              Text("200 KB").tag(200_000)
              Text("500 KB").tag(500_000)
              Text("1 MB").tag(1_000_000)
              Text("2 MB").tag(2_000_000)
              Text("不限").tag(0)
            }.labelsHidden().pickerStyle(.segmented).controlSize(.small)
          }
        }
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8)
        {
          ForEach(model.actions, id: \.self) { action in
            actionButton(action, recommended: action == suggested, recommendation: recommendation)
          }
        }
      }
      // The segmented control provides motion feedback; the content is
      // displayed at full opacity immediately, including on rapid reversals.
      .animation(nil, value: model.editing)
    }
  }

  @ViewBuilder func actionButton(
    _ action: Action, recommended: Bool, recommendation: ActionRecommendation
  ) -> some View {
    let disabled = !recommendation.allows(action)
    let tooLong = disabled && action == .qr && model.draft.utf8.count > Action.qrByteLimit
    let title = action == .jpg ? "压缩 JPG · \(model.activeURLs.count) 张" : action.info.0
    let button = Button {
      if CommandPalette.smart { recommendation.record(action) }
      if action == .translate { model.translating = true } else { model.selectAction(action) }
    } label: {
      Label(title, systemImage: action.info.1)
        .frame(maxWidth: .infinity, minHeight: 22)
        .lineLimit(1).minimumScaleFactor(0.86)
    }
    .help(tooLong ? "二维码最多支持 \(Action.qrByteLimit) 字节，请缩短文字。"
          : recommended ? "根据内容类型和本机常用操作推荐。 " + action.info.2 : action.info.2)
    .accessibilityHint(recommended ? "推荐操作" : action.info.2)
    .disabled(disabled)
    let styled = Group {
      if recommended { button.buttonStyle(.borderedProminent) }
      else { button.buttonStyle(.bordered) }
    }.controlSize(.regular)
    if action == .translate {
      styled.translationPresentation(isPresented: $model.translating, text: model.draft)
    } else {
      styled
    }
  }

  func row(_ item: Entry, searching: Bool) -> some View {
    let showFolder = searching || model.repeatedNames.contains(item.url.lastPathComponent)
    return HStack(spacing: 2) {
      HStack(spacing: 9) {
        Image(nsImage: model.previews[item.id] ?? item.icon).resizable().scaledToFit().frame(
          width: 32, height: 32
        )
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .task(id: model.previewRequest) { await model.preview(item) }.id(ObjectIdentifier(item))
        VStack(alignment: .leading, spacing: 2) {
          Text(item.url.lastPathComponent).font(.system(size: 13, weight: .medium)).lineLimit(1)
            .truncationMode(.middle)
          Text(showFolder ? item.url.deletingLastPathComponent().pathComponents.suffix(2).joined(separator: " › ") :
            item.kind.rawValue + (item.kind == .folder ? "" : " · " + item.size))
            .font(.caption2).lineLimit(1).truncationMode(.head).foregroundStyle(soft)
        }
        Spacer(minLength: 4)
      }.contentShape(Rectangle()).overlay(rowDrag(item))
        .help(item.url.path)
      // Keep preview and remove stationary when the move buttons appear.
      if !searching && model.entries.count > 1 && (isSelected(item) || hoveredFile == item.id) {
        tool("chevron.up", "上移  ⌥↑") { model.moveEntry(item.id, by: -1) }
          .disabled(model.entries.first?.id == item.id)
        tool("chevron.down", "下移  ⌥↓") { model.moveEntry(item.id, by: 1) }
          .disabled(model.entries.last?.id == item.id)
      }
      tool("eye", searching ? "快速预览" : "快速预览  空格") {
        preview(item)
      }
      if searching {
        Button("定位") { model.locateFile(item.id) }.isletLink()
          .help("返回文件列表并选中此项  ↩")
      } else {
        tool("minus", "移出列表") { model.removeWithUndo([item.id]) }
      }
    }.padding(.horizontal, 6).frame(height: 44)
    .background(selectionColor(item), in: RoundedRectangle(cornerRadius: 8))
    .onHover { trackHover($0, item) }
    .onDisappear { trackHover(false, item) }
    .accessibilityAddTraits(isSelected(item) ? .isSelected : [])
    .help(item.url.path)
  }

  func working(_ action: Action) -> some View {
    VStack(spacing: 18) {
      Image(systemName: action.info.1).font(.system(size: 32)).foregroundStyle(ButtonTheme.current.color)
      VStack(spacing: 10) {
        HStack {
          Text(action.info.0).font(.headline)
          Spacer()
          Text("\(Int(model.progress * 100))%").monospacedDigit().foregroundStyle(.secondary)
        }
        ProgressView(value: model.progress).progressViewStyle(.linear)
      }.frame(width: 300)
      Button(model.cancelling ? "正在取消…" : "取消操作") {
        model.cancelling = true
        model.active?.cancel()
      }.disabled(model.cancelling)
    }.frame(maxHeight: .infinity)
  }
  func completed(_ result: Outcome) -> some View {
    VStack(spacing: 12) {
      Spacer(minLength: 0)
      Image(systemName: "checkmark.circle.fill").font(.system(size: 32)).foregroundStyle(.green)
      Text("已保存").font(.headline)
      Text(result.summary).foregroundStyle(soft).lineLimit(2).help(result.summary)
      HStack {
        Image(nsImage: NSWorkspace.shared.icon(forFile: result.files[0].path)).resizable().frame(
          width: 32, height: 32)
        Text(
          result.files.count == 1
            ? result.files[0].lastPathComponent : "全部 \(result.files.count) 个文件"
        ).lineLimit(1).truncationMode(.middle)
        Spacer()
        Label("拖出使用", systemImage: "arrow.up.right")
          .font(.callout.weight(.medium)).foregroundStyle(ButtonTheme.current.color).fixedSize()
      }.padding(12).shelfSurface()
        .overlay(
          DragSource(
            urls: result.files, onClick: { model.togglePreview(0) }, onSuccess: model.finishDrag))
      Spacer(minLength: 0)
      VStack(spacing: 8) {
        HStack {
          Button("在访达中显示") {
            NSWorkspace.shared.activateFileViewerSelecting(result.files)
            if !model.pinned { model.hide() }
          }.buttonStyle(.borderedProminent)
          Button("复制文件") { model.copyShelf() }.buttonStyle(.bordered)
          Button("返回暂存") { model.outcome = nil }.buttonStyle(.bordered)
        }
        Button { model.clearPage() } label: {
          Label(model.editing ? "清空文字草稿" : "从暂存移出\(model.activeFileScope)原文件",
                systemImage: "minus.circle")
        }.buttonStyle(.borderless).font(.callout).foregroundStyle(soft)
          .help("保留磁盘原件和已保存的结果，10 秒内可撤销")
          .disabled(!model.canClearPage)
      }
    }
  }

  private var shelfReceipt: some View {
    Label(model.shelfFeedback, systemImage: "checkmark.circle.fill")
      .foregroundStyle(ButtonTheme.current.color)
      .lineLimit(1).truncationMode(.middle).help(model.shelfFeedback)
  }

  var footer: some View {
    HStack(spacing: 5) {
      if model.showingMemory && (!model.memoryBrowser.selected.isEmpty || model.memoryExits.running
        || (model.memoryExits.showingResult && model.clearNotice.isEmpty)) {
        MemoryFooter(model: model)
      } else if !model.error.isEmpty {
        Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
        Text(model.error).foregroundStyle(ink).lineLimit(1).help(model.error)
        Spacer()
        Button("关闭") { model.error = "" }.buttonStyle(.plain)
      } else if !model.clearNotice.isEmpty && !model.busy && model.outcome == nil && model.archiveScreen == nil {
        // Keep the undo action beside the removal it reverses, even during a new drop.
        let showReceipt = !model.shelfFeedback.isEmpty && !model.showingLive
        if showReceipt {
          shelfReceipt.layoutPriority(-1)
          Spacer(minLength: 4)
        }
        Text(model.clearNotice).foregroundStyle(ink).lineLimit(1).minimumScaleFactor(0.85)
          .help(model.clearNotice)
        if !showReceipt { Spacer() }
        TimelineView(.periodic(from: .now, by: 1)) { context in
          let seconds = max(0, Int(ceil(model.clearDeadline.timeIntervalSince(context.date))))
          Text("\(seconds) 秒").monospacedDigit()
        }
        Button { model.undoClear() } label: {
          Label("撤销", systemImage: "arrow.uturn.backward")
            .fontWeight(.medium).foregroundStyle(ButtonTheme.current.color)
            .padding(.horizontal, 6).frame(height: 22)
        }.buttonStyle(.plain)
        .accessibilityLabel("撤销最近一次移出或清空")
        .help(model.editing ? "撤销最近一次移出或清空" : "撤销最近一次移出或清空  ⌘Z")
        Button("完成") { model.finishClear() }.buttonStyle(.plain)
          .padding(.leading, 4).help("结束当前分组的所有撤销期限")
      } else if model.showingMemory {
        MemoryFooter(model: model)
      } else if model.showingLive {
        ActivityFooter(live: model.live)
      } else if model.fileSearch != nil {
        Text("↑ ↓ 选择  ·  ↩ 定位  ·  可直接拖出单个文件")
        Spacer()
        Text("Esc 返回")
      } else {
        Button {
          model.choose(true)
        } label: {
          Label("保存到 " + model.outputRoot.lastPathComponent, systemImage: "folder").lineLimit(1)
            .truncationMode(.middle)
        }.buttonStyle(.plain).disabled(model.busy).help(model.outputRoot.path)
        Spacer()
        if !model.shelfFeedback.isEmpty && !model.busy {
          shelfReceipt
        } else if let result = model.outcome, !result.files.isEmpty {
          Text("空格预览  ·  ⌘C 复制 \(result.files.count) 项结果")
            .monospacedDigit().fixedSize()
        } else if model.canFindFile && !model.selectionIDs.isEmpty {
          Text("⌘C 复制所选").fixedSize()
          Button("取消选择") { model.deselectFiles() }.isletLink()
            .help("恢复处理全部文件")
        } else if model.editing && !model.showingLive && model.outcome == nil && !model.busy {
          let bytes = model.draft.utf8.count
          Text(bytes > Action.qrByteLimit
            ? "超出二维码上限 \(bytes - Action.qrByteLimit) 字节"
            : "二维码  \(bytes) / \(Action.qrByteLimit) 字节")
            .monospacedDigit().foregroundStyle(bytes > Action.qrByteLimit ? Color.orange : soft)
        } else {
          Text(
          model.empty && (model.automatic || model.shakeEnabled)
            ? (model.shakeEnabled
              ? (model.automatic ? "左右摇一摇，或拖到屏幕顶部中央" : "拖着文件左右摇一摇") : "拖到屏幕顶部中央即可唤出")
            : model.actions.contains(.gif) && model.outcome == nil
              ? "720p MP4 · GIF 取前 6 秒"
              : (model.canFindFile
                ? (model.files.count > 1 ? "⌘ / ⇧ 多选  ·  空格预览  ·  ⌘C 复制全部" : "空格预览  ·  ⌘C 复制文件")
                : "保留原件"))
        }
      }
    }.font(.system(size: 12)).foregroundStyle(soft).frame(height: Layout.footer)
  }
}
