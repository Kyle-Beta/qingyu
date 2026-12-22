import SwiftUI
import Translation

// Neutral surfaces follow the window appearance without filtering user content.
enum Mono {
  static func tone(_ light: CGFloat, _ dark: CGFloat) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
      NSColor(white: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light, alpha: 1)
    })
  }
  static let ink = tone(0.08, 0.95)
  static let paper = tone(0.99, 0.09)
  static let inverse = tone(1, 0.06)
  static let muted = tone(0.36, 0.72)
}

private let ink = Color(nsColor: .labelColor)
private let soft = Color(nsColor: .secondaryLabelColor)

private let glass = Color.primary.opacity(0.06)

struct ChipStyle: ButtonStyle {
  var primary = false
  var height: CGFloat = 39
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.font(.system(size: 13, weight: .medium))
      .frame(maxWidth: .infinity).frame(height: height)
      .foregroundStyle(primary ? Mono.inverse : ink)
      .background(
        primary ? Mono.ink : Color.primary.opacity(0.075),
        in: Capsule()
      )
      .contentShape(Capsule())
      .opacity(configuration.isPressed ? 0.68 : 1)
      .scaleEffect(configuration.isPressed ? 0.96 : 1)
  }
}

private struct DropIllustration: View {
  var body: some View {
    ZStack {
      ForEach([-1, 1], id: \.self) { side in
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .fill(Mono.paper)
          .overlay(RoundedRectangle(cornerRadius: 12).stroke(Mono.ink.opacity(0.28)))
          .frame(width: 46, height: 55)
          .rotationEffect(.degrees(Double(side) * 17))
          .offset(x: CGFloat(side) * 23, y: 4)
      }
      RoundedRectangle(cornerRadius: 13, style: .continuous)
        .fill(Mono.ink).frame(width: 51, height: 62)
        .overlay(Image(systemName: "arrow.down.to.line").font(.system(size: 23, weight: .medium))
          .foregroundStyle(Mono.inverse))
        .offset(y: -4)
    }.frame(height: 84).accessibilityHidden(true)
  }
}

private struct LiveButtonTitle: View {
  @ObservedObject var live: IslandLive
  let showingLive: Bool
  var body: some View {
    if showingLive {
      Label("暂存", systemImage: "tray")
    } else if let attention = live.attention {
      Label("待处理", systemImage: "bell.badge.fill").foregroundStyle(.orange).help(attention)
    } else {
      Label("实时", systemImage: "waveform.path.ecg")
    }
  }
}

struct IslandView: View {
  @ObservedObject var model: Model
  @FocusState private var draftFocused: Bool
  @FocusState private var searchFocused: Bool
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
      page
        // Reserve the same slot for intrinsic-height Live and flexible shelf pages.
        .frame(maxWidth: .infinity)
        .frame(height: model.cardSize.height - Layout.margins, alignment: .top)
      footer
    }
    .padding(.horizontal, 21).padding(.vertical, Layout.inset)
    .frame(width: model.cardSize.width, height: model.cardSize.height)
    .background(Mono.paper)
    .foregroundStyle(ink)
    .overlay {
      if model.hover {
        VStack(spacing: 12) {
          Image(systemName: "arrow.down.to.line").font(.system(size: 38, weight: .medium))
            .foregroundStyle(Mono.ink)
          Text("松手放入Islet").font(.title3.bold())
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(.regularMaterial)
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous)
      .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.6).allowsHitTesting(false))
    .tint(Mono.ink)
  }

  @ViewBuilder private var page: some View {
    if model.showingLive {
      LiveBoard(model: model, live: model.live)
    } else if let action = model.operation {
      working(action)
    } else if let result = model.outcome {
      completed(result)
    } else if let mode = model.archiveScreen {
      ArchiveView(model: model, mode: mode)
    } else if model.fileSearch != nil {
      fileFinder
    } else if model.empty {
      welcome
    } else {
      workspace
    }
  }

  func tool(_ symbol: String, _ title: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).foregroundStyle(symbol == "pin.fill" ? Mono.inverse : ink)
        .font(.system(size: 12, weight: .medium))
        .frame(width: 28, height: 28).background(symbol == "pin.fill" ? Mono.ink : glass, in: Circle())
    }.buttonStyle(.plain).help(title).accessibilityLabel(title)
  }
  var header: some View {
    HStack(spacing: 6) {
      Image(nsImage: IslandMark.template).resizable().frame(width: 25, height: 20).foregroundStyle(ink)
      if model.parked.isEmpty {
        Text("Islet").font(.system(size: 16, weight: .semibold))
      } else {
        ShelfGroupMenu(model: model).frame(maxWidth: 102).clipped()
      }
      if model.parked.isEmpty && model.empty && model.hotkeyEnabled && !model.hotkeyFailed {
        Text(model.profile.shortcuts.panel.title).font(.caption).foregroundStyle(soft).padding(.horizontal, 6).padding(
          .vertical, 3
        ).background(glass, in: RoundedRectangle(cornerRadius: 6))
      }
      Spacer()
      if model.busy || model.archiveScreen == nil || model.showingLive {
        Button {
          model.closePreview()
          model.showingLive.toggle()
        } label: {
          Group {
            if model.busy && model.showingLive {
              Label("进度", systemImage: "clock")
            } else {
              LiveButtonTitle(live: model.live, showingLive: model.showingLive)
            }
          }
            .font(.system(size:12,weight:.semibold)).foregroundStyle(Mono.ink)
            .frame(width: 67, height: 28).background(Mono.ink.opacity(0.1), in: Capsule())
        }.buttonStyle(.plain)
      }
      RecordingButton(model: model, recorder: model.screenRecorder)
      ForEach(model.profile.order, id: \.self) { toolItem in
        switch toolItem {
        case .share:
          if model.profile.showAirDrop {
            tool("airplayaudio", model.outcome == nil ? "投送当前原件或文字" : "投送处理结果") { model.airDrop() }
              .disabled(model.busy || model.showingLive || model.sharing || !model.hasShareItems || model.archiveScreen != nil)
          }
        case .camera:
          if model.profile.showCamera { CaptureButton(model: model, capture: model.capture) }
        case .clipboard:
          if model.profile.showClipboard {
            tool("clock.arrow.circlepath", "剪贴板历史  " + (model.clipHotkey ? model.profile.shortcuts.clipboard.title : "")) { model.openHistory() }
          }
        }
      }
      tool(model.pinned ? "pin.fill" : "pin", model.pinned ? "取消固定" : "固定面板") {
        model.pinned.toggle()
      }
      .foregroundStyle(model.pinned ? Mono.ink : soft)
      Menu {
        Button("新建暂存分组…") { model.newGroup() }.disabled(!model.canSwitchGroup)
        Toggle("文件网格", isOn: $model.profile.grid)
        Picker("场景模式", selection: $model.profile.scene) {
          ForEach(SceneMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        Divider()
        Button("截屏贴图  " + (model.profile.shortcuts.extra[.pinCapture]?.title ?? "")) {
          model.capture.start(model, pin: true)
        }.disabled(model.busy || model.archiveScreen != nil)
        Button("贴出剪贴板图片") { model.capture.pinClipboard(model) }
        Button("关闭全部贴图") { model.capture.pictures.closeAll() }
        if !model.profile.showCamera { Button("截图上岛") { model.capture.start(model) }.disabled(model.busy || model.archiveScreen != nil || model.outcome != nil) }
        if !model.profile.showClipboard { Button("剪贴板历史") { model.openHistory() } }
        if !model.profile.showAirDrop && model.hasShareItems { Button("隔空投送") { model.airDrop() }.disabled(model.busy || model.sharing) }
        if model.canRenameFiles {
          Button("批量重命名…") { model.renameFiles() }
        }
        if model.empty {
          Button("新建文字     ⌘N") {
            model.editing = true
            model.error = ""
          }
          Divider()
        }
        Button("设置…     ⌘,") { model.openSettings() }
        Button("选择保存位置…") { model.choose(true) }.disabled(model.busy)
        Toggle("拖到屏幕顶部时唤出", isOn: $model.automatic)
        Toggle("左右摇晃文件时唤出", isOn: $model.shakeEnabled)
        Divider()
        Button("退出Islet") { NSApp.terminate(nil) }.disabled(model.busy)
      } label: {
        Image(systemName: "ellipsis").font(.system(size: 13, weight: .bold))
          .frame(width: 28, height: 28).background(glass, in: Circle())
      }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("设置")
      tool(model.capsuleEnabled && !model.empty ? "chevron.up" : "xmark", "收起面板  Esc") {
        model.hide()
      }
      .foregroundStyle(soft)
    }.frame(height: Layout.header)
  }

  var welcome: some View {
    VStack(spacing: 14) {
      Button { model.choose() } label: {
        VStack(spacing: 8) {
          DropIllustration()
          Text("拖入文件或文字").font(.title3.bold())
          Text("图片、视频、PDF、压缩包、文件夹和网址").foregroundStyle(soft)
        }.frame(maxWidth: .infinity).contentShape(Rectangle())
      }.buttonStyle(.plain).help("点击选取文件，或按 ⌘V 粘贴")
      HStack(spacing: 9) {
        Button { model.choose() } label: { Label("选取文件", systemImage: "folder") }
        Button { model.editing = true } label: { Label(model.draft.isEmpty ? "新建文字" : "打开草稿", systemImage: "square.and.pencil") }
        Button { model.capture.start(model) } label: { Label("截图", systemImage: "camera.viewfinder") }
      }.buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.regular)
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func tile(_ item: Entry) -> some View {
    VStack(spacing: 5) {
      Image(nsImage: model.previews[item.id] ?? item.icon)
        .resizable().scaledToFit().frame(height: 48).task { await model.preview(item) }
      Text(item.url.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
    }.padding(8).frame(maxWidth: .infinity)
      .background(ink.opacity(model.selectedID == item.id ? 0.13 : 0.035), in: RoundedRectangle(cornerRadius: 10))
      .overlay(DragSource(urls: [item.url], onClick: { model.selectedID = item.id }, onSuccess: model.finishDrag))
      .help(item.url.path)
      .contextMenu {
        Button("快速预览") { model.selectedID = item.id; model.togglePreview(model.previewIndex) }
        Button("前移") { model.moveEntry(item.id, by: -1) }
        Button("后移") { model.moveEntry(item.id, by: 1) }
        Button("移出暂存") { model.removeWithUndo([item.id]) }
      }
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
        }.padding(.horizontal, 10).frame(height: 30).background(glass, in: Capsule())
        Text("\(model.matches.count) / \(model.entries.count)").monospacedDigit()
          .foregroundStyle(soft).fixedSize()
        Button("完成") { model.fileSearch = nil }.buttonStyle(.plain).foregroundStyle(Mono.ink)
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
          LazyVStack(spacing: 6) {
            ForEach(items) { item in row(item, searching: searching) }
          }.padding(6)
        }
      }.scrollHint().background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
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

  var workspace: some View {
    let recommendation = model.editing
      ? ActionRecommendation(kinds: [], draft: model.draft) : model.fileRecommendation
    let suggested = recommendation.suggestion
    return VStack(spacing: 10) {
      HStack(spacing: 7) {
        Button("文件  \(model.entries.count)") {
          model.editing = false
          model.error = ""
        }
        .foregroundStyle(model.editing ? soft : Mono.ink)
        Button(model.draft.isEmpty ? "文字" : "文字 •") {
          model.editing = true
          model.error = ""
        }
        .foregroundStyle(model.editing ? Mono.ink : soft)
        Spacer()
        if !model.editing && !model.entries.isEmpty {
          Button { model.renameFiles() } label: {
            Image(systemName: "pencil.line").frame(width: 24, height: 24).contentShape(Rectangle())
          }.disabled(!model.canRenameFiles)
            .accessibilityLabel("批量重命名").help("批量重命名 · 先预览再修改原件")
        }
        if !model.editing && model.entries.count > 1 {
          Button { model.findFile() } label: {
            Image(systemName: "magnifyingglass").frame(width: 24, height: 24)
              .contentShape(Rectangle()).foregroundStyle(ink)
          }.accessibilityLabel("查找暂存文件").help("按文件名查找  ⌘F")
        }
        Button {
          model.choose()
        } label: {
          if !model.editing && model.entries.count > 1 {
            Image(systemName: "plus").frame(width: 24, height: 24).contentShape(Rectangle())
          } else {
            Label("添加", systemImage: "plus").foregroundStyle(ink)
          }
        }.help("添加文件或文件夹  ⌘O").accessibilityLabel("添加文件或文件夹")
        Button("粘贴") { model.accept(.general) }
        if !model.editing && !model.entries.isEmpty {
          Label("拖出全部", systemImage: "arrow.up.right").font(.system(size: 12, weight: .medium))
            .fixedSize()
            .foregroundStyle(Mono.ink).padding(.horizontal, 8).padding(.vertical, 4).background(
              Mono.ink.opacity(0.09), in: Capsule()
            )
            .overlay(
              DragSource(urls: model.files, onClick: model.copyShelf, onSuccess: model.finishDrag)
            )
            .help("直接拖出全部文件，点按可复制全部 ⌘C")
        }
        Button(model.editing ? "清空草稿" : "移出文件") { model.clearPage() }
          .foregroundStyle(soft).disabled(!model.canClearPage)
          .help(model.editing ? "仅清空文字草稿，10 秒内可撤销" : "仅移出暂存文件，保留草稿和原件，10 秒内可撤销")
      }.font(.system(size: 13, weight: .medium)).buttonStyle(.plain).lineLimit(1)
      if model.editing {
        TextEditor(text: $model.draft).scrollHint().font(.system(size: 14)).scrollContentBackground(.hidden)
          .focused($draftFocused).onAppear { draftFocused = true }
          .padding(9).background(glass, in: RoundedRectangle(cornerRadius: 12))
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
          model.entries.count == 1 ? "解压密码（可选）" : "多个包使用同一密码（可选）", text: $model.settings.password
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
  }

  @ViewBuilder func actionButton(
    _ action: Action, recommended: Bool, recommendation: ActionRecommendation
  ) -> some View {
    let disabled = !recommendation.allows(action)
    let tooLong = disabled && action == .qr && model.draft.utf8.count > Action.qrByteLimit
    let button = Button {
      recommendation.record(action)
      if action == .translate { model.translating = true } else { model.selectAction(action) }
    } label: {
      if recommended {
        HStack(spacing: 5) {
          Text(action.info.0)
          Text("推荐").font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 5).padding(.vertical, 2).background(.white.opacity(0.2), in: Capsule())
        }.lineLimit(1).minimumScaleFactor(0.85)
      } else {
        Label(action.info.0, systemImage: action.info.1).foregroundStyle(ink)
      }
    }.buttonStyle(ChipStyle(primary: recommended, height: 37))
      .help(tooLong ? "二维码最多支持 \(Action.qrByteLimit) 字节，请缩短文字。"
        : recommended ? "根据内容类型和本机常用操作推荐。 " + action.info.2 : action.info.2)
      .disabled(disabled).opacity(disabled ? 0.5 : 1)
    if action == .translate {
      button.translationPresentation(isPresented: $model.translating, text: model.draft)
    } else {
      button
    }
  }
  func row(_ item: Entry, searching: Bool) -> some View {
    let showFolder = searching || model.repeatedNames.contains(item.url.lastPathComponent)
    return HStack(spacing: 8) {
      HStack(spacing: 8) {
        Image(nsImage: model.previews[item.id] ?? item.icon).resizable().scaledToFit().frame(
          width: 32, height: 32
        )
        .clipShape(RoundedRectangle(cornerRadius: 4)).task { await model.preview(item) }
        VStack(alignment: .leading, spacing: 2) {
          Text(item.url.lastPathComponent).font(.system(size: 13, weight: .medium)).lineLimit(1)
            .truncationMode(.middle)
          Text(showFolder ? item.url.deletingLastPathComponent().pathComponents.suffix(2).joined(separator: " › ") :
            item.kind.rawValue + (item.kind == .folder ? "" : " · " + item.size))
            .font(.caption2).lineLimit(1).truncationMode(.head).foregroundStyle(soft)
        }
        Spacer(minLength: 4)
      }.contentShape(Rectangle()).overlay(
        DragSource(
          urls: [item.url], onClick: { model.selectedID = item.id }, onSuccess: model.finishDrag))
        .help(item.url.path)
      tool("eye", searching ? "快速预览" : "快速预览  空格") {
        guard let index = model.entries.firstIndex(where: { $0.id == item.id }) else { return }
        model.selectedID = item.id
        model.togglePreview(index)
      }
      if searching {
        Button("定位") { model.locateFile(item.id) }.buttonStyle(.plain).foregroundStyle(Mono.ink)
          .help("返回文件列表并选中此项  ↩")
      } else {
        if model.entries.count > 1 {
          tool("chevron.up", "上移  ⌥↑") { model.moveEntry(item.id, by: -1) }
            .disabled(model.entries.first?.id == item.id)
          tool("chevron.down", "下移  ⌥↓") { model.moveEntry(item.id, by: 1) }
            .disabled(model.entries.last?.id == item.id)
        }
        tool("minus", "移出列表") { model.removeWithUndo([item.id]) }
      }
    }.padding(.horizontal, 6).frame(height: 44).background(
      model.selectedID == item.id ? Mono.ink.opacity(0.14) : Mono.ink.opacity(0.035),
      in: RoundedRectangle(cornerRadius: 8)
    )
    .onHover { inside in
      if inside {
        model.hoveredID = item.id
      } else if model.hoveredID == item.id {
        model.hoveredID = nil
      }
    }
    .help(item.url.path)
  }

  func working(_ action: Action) -> some View {
    VStack(spacing: 18) {
      Image(systemName: action.info.1).font(.system(size: 36)).foregroundStyle(Mono.ink)
      Text(action.info.0 + "  ·  \(Int(model.progress*100))%").font(.headline)
      ProgressView(value: model.progress).frame(width: 300)
      Button(model.cancelling ? "正在取消…" : "取消操作") {
        model.cancelling = true
        model.active?.cancel()
      }.disabled(model.cancelling)
    }.frame(maxHeight: .infinity)
  }
  func completed(_ result: Outcome) -> some View {
    VStack(spacing: 12) {
      Spacer()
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
        Text("拖出使用").foregroundStyle(Mono.ink)
        Image(systemName: "arrow.up.right").foregroundStyle(Mono.ink)
      }.padding(12).background(glass, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
          DragSource(
            urls: result.files, onClick: { model.togglePreview(0) }, onSuccess: model.finishDrag))
      Spacer()
      HStack {
        Button("在 Finder 显示") {
          NSWorkspace.shared.activateFileViewerSelecting(result.files)
          if !model.pinned { model.hide() }
        }.buttonStyle(ChipStyle(primary: true))
        Button("复制文件") {
          model.copyResults()
          if !model.pinned { model.hide() }
        }.buttonStyle(ChipStyle())
        Button("返回") { model.outcome = nil }.buttonStyle(ChipStyle())
        Button(model.editing ? "清空草稿" : "移出文件") { model.clearPage() }.buttonStyle(ChipStyle())
          .disabled(!model.canClearPage)
      }
    }
  }
  var footer: some View {
    HStack(spacing: 5) {
      if !model.error.isEmpty {
        Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
        Text(model.error).foregroundStyle(Mono.ink).lineLimit(1).help(model.error)
        Spacer()
        Button("关闭") { model.error = "" }.buttonStyle(.plain)
      } else if !model.clearNotice.isEmpty && !model.busy && model.outcome == nil && model.archiveScreen == nil {
        Text(model.clearNotice).foregroundStyle(ink)
        Spacer()
        TimelineView(.periodic(from: .now, by: 1)) { context in
          let seconds = max(0, Int(ceil(model.clearDeadline.timeIntervalSince(context.date))))
          Text("\(seconds) 秒").monospacedDigit()
        }
        Button { model.undoClear() } label: {
          Label("撤销", systemImage: "arrow.uturn.backward")
            .fontWeight(.medium).foregroundStyle(Mono.ink)
            .padding(.horizontal, 8).frame(height: 23)
            .background(Mono.ink.opacity(0.09), in: Capsule())
        }.buttonStyle(.plain)
        Button("完成") { model.finishClear() }.buttonStyle(.plain)
          .padding(.leading, 4).help("立即结束撤销期限")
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
        if model.editing && !model.showingLive && model.outcome == nil && !model.busy {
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
              : (!model.files.isEmpty && !model.editing && model.archiveScreen == nil && !model.busy
                ? "空格预览  ·  ⌘C 复制全部" : "保留原件"))
        }
      }
    }.font(.system(size: 12)).foregroundStyle(soft).frame(height: Layout.footer)
  }
}
