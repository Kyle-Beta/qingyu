import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class IslandPreferences {
  private let model: Model
  private let state = PreferencesState()
  private var window: PreferencesWindow?
  var visibleWindow: NSWindow? { isVisible ? window : nil }

  init(model: Model) { self.model = model }

  var isVisible: Bool {
    guard let window else { return false }
    return window.isVisible && !window.isMiniaturized
  }

  func show(clipboard: Bool = false, guide: Bool = false, pane: SettingsPane? = nil) {
    if let pane { state.pane = pane }
    if guide { state.pane = .guide }
    state.query = ""
    if clipboard { state.pane = .clipboard }
    if window == nil {
      let view = PreferencesView(model: model, state: state) { [weak self] in
        self?.chooseFolder()
      }
      let w = PreferencesWindow(
        contentRect: NSRect(x: 0, y: 0, width: 790, height: 612),
        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
      w.title = "轻屿设置"
      w.titlebarAppearsTransparent = true
      w.contentMinSize = NSSize(width: 676, height: 460)
      w.isReleasedWhenClosed = false
      w.tabbingMode = .disallowed
      w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
      w.contentView = NSHostingView(rootView: view.isletButtonTheme())
      w.center()
      w.setFrameAutosaveName("DropIsland.Preferences")
      window = w
    }
    state.refresh()
    NSApp.activate(ignoringOtherApps: true)
    if window?.isMiniaturized == true { window?.deminiaturize(nil) }
    window?.makeKeyAndOrderFront(nil)
  }

  private func chooseFolder() {
    guard let window, window.attachedSheet == nil, !model.isChoosing else { return }
    let dialog = NSOpenPanel()
    dialog.canChooseDirectories = true
    dialog.canChooseFiles = false
    dialog.canCreateDirectories = true
    dialog.allowsMultipleSelection = false
    dialog.prompt = "设为导出位置"
    dialog.directoryURL = model.outputRoot
    model.isChoosing = true
    dialog.beginSheetModal(for: window) { [model] response in
      model.isChoosing = false
      if response == .OK, let folder = dialog.url { model.outputRoot = folder }
    }
  }
}

private final class PreferencesWindow: NSWindow {
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
      event.charactersIgnoringModifiers == "w", attachedSheet == nil
    {
      performClose(nil)
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  override func cancelOperation(_ sender: Any?) {
    if attachedSheet == nil { performClose(sender) }
  }
}

/// Read back the system's decision instead of storing a second login preference.
@MainActor
final class PreferencesState: ObservableObject {
  @Published var query = ""
  @Published var pane = SettingsPane(rawValue: UserDefaults.standard.string(forKey: "settingsPane") ?? "") ?? .general {
    didSet {
      #if !INTEGRATION
      UserDefaults.standard.set(pane.rawValue, forKey: "settingsPane")
      #endif
    }
  }
  var filtering: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  var selection: SettingsPane { filtering ? pane : pane.root }

  func navigate(to destination: SettingsPane) {
    query = ""
    pane = destination
  }

  @Published var pasteAccess = false
  @Published var readBlocked = false
  @Published private(set) var status: SMAppService.Status = .notRegistered
  @Published private(set) var message = ""

  func refresh() {
    pasteAccess = PasteRelay.allowed
    if #available(macOS 15.4, *) {
      readBlocked = NSPasteboard.general.accessBehavior == .alwaysDeny
    }
    let previous = status
    status = SMAppService.mainApp.status
    if previous != status { message = "" }
  }

  func setEnabled(_ value: Bool) {
    message = ""
    let service = SMAppService.mainApp
    refresh()
    if value && status == .requiresApproval {
      SMAppService.openSystemSettingsLoginItems()
      return
    }
    do {
      // mainApp can report notFound before its first login record exists.
      if value && (status == .notRegistered || status == .notFound) {
        try service.register()
      } else if !value && (status == .enabled || status == .requiresApproval) {
        try service.unregister()
      }
      refresh()
      if value && (status == .notFound || status == .notRegistered) {
        message = "尚未确认登录项已启用，请在系统设置中检查。"
      }
    } catch {
      refresh()
      if status != .requiresApproval || !value {
        let failure = error as NSError
        message = "无法更改登录项。\(failure.localizedDescription)（\(failure.domain) \(failure.code)）"
      }
    }
  }
}

struct PreferencesView: View {
  @ObservedObject var model: Model
  @ObservedObject var state: PreferencesState
  @AppStorage(PinnedPictures.disableResumeKey) private var disablePictureResume = false
  @FocusState private var searching: Bool
  @FocusState private var navigating: Bool
  @State private var hoveredPane: SettingsPane?
  @State private var updateResult: ReleaseUpdates.Result?
  @State private var buildID: String?
  @State private var confirmClips = false
  @State private var confirmShelf = false
  @State private var checkingUpdate = false
  @State private var applyingUpdate = false
  @State private var confirmTerminalUpdate = false
  @State private var openingTerminal = false
  @State private var updateMessage = ""
  @State private var manualArchive: URL?
  let chooseFolder: () -> Void

  private static let name = "轻屿"
  private static let version =
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
  private static let versionLabel: String = {
    guard !version.isEmpty else { return "本地测试" }
    guard let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    else { return version }
    return "\(version)（\(build)）"
  }()

  private var matches: [SettingsPane] {
    SettingsPane.sidebarItems(matching: state.query)
  }

  private var sidebar: some View {
    VStack(spacing: 6) {
      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField("搜索设置", text: $state.query)
          .textFieldStyle(.plain).focused($searching)
          .onSubmit { if let first = matches.first { state.pane = first } }
        if !state.query.isEmpty {
          Button { state.query = ""; searching = true } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
          }.buttonStyle(.plain).accessibilityLabel("清除搜索")
        }
      }
      .padding(.horizontal, 8).frame(height: 28)
      .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
      .overlay {
        if searching {
          RoundedRectangle(cornerRadius: 8)
            .strokeBorder(ButtonTheme.current.color, lineWidth: 1.5)
            .allowsHitTesting(false)
        }
      }
      .padding(.horizontal, 12).padding(.top, 8)
      .onKeyPress(.escape) {
        guard searching, !state.query.isEmpty else { return .ignored }
        state.query = ""
        return .handled
      }

      let items = matches
      if items.isEmpty {
        Text("没有匹配的设置").foregroundStyle(.secondary).padding(.top, 12)
        Spacer()
      } else {
        GeometryReader { bounds in
          let compact = bounds.size.height < 436
          ScrollViewReader { proxy in
            // The native sidebar selection uses the desktop accent even when
            // the enclosing window has its own tint. Draw only the row highlight.
            ScrollView {
              VStack(alignment: .leading, spacing: 1) {
                paneRows(items, compact: compact)
              }.padding(.horizontal, 9).padding(.vertical, compact ? 4 : 8)
            }
            .focusable().focused($navigating).focusEffectDisabled()
            .onMoveCommand { direction in
              guard let index = items.firstIndex(of: state.selection),
                    direction == .up || direction == .down else { return }
              let next = index + (direction == .down ? 1 : -1)
              if items.indices.contains(next) { state.pane = items[next] }
            }
            .onAppear { proxy.scrollTo(state.selection) }
            .onChange(of: state.pane) { proxy.scrollTo(state.selection) }
            .onChange(of: state.query) { if !state.filtering { proxy.scrollTo(state.selection) } }
          }
        }
      }
    }
    .frame(width: 180)
    .background(GlassBackdrop(radius: 16))
    .padding(.leading, 8).padding(.vertical, 8)
  }

  private func sidebarHeading(_ title: String, top: CGFloat) -> some View {
    Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
      .padding(.leading, 8).padding(.top, top).padding(.bottom, 4)
      .accessibilityAddTraits(.isHeader)
  }

  private func paneRows(_ items: [SettingsPane], compact: Bool) -> some View {
    ForEach(items, id: \.self) { item in
      if !state.filtering {
        if item == .general { sidebarHeading("基础", top: compact ? 1 : 8) }
        if item == .commands { sidebarHeading("功能", top: compact ? 6 : 13) }
        if item == .permissions { sidebarHeading("管理", top: compact ? 6 : 13) }
      }
      let selected = state.selection == item
      let theme = ButtonTheme.current
      Button {
        navigating = true
        state.pane = item
      } label: {
        HStack(spacing: 8) {
          Image(systemName: item.details.0).frame(width: 18).accessibilityHidden(true)
          Text(item.title)
          Spacer(minLength: 0)
          if item == .permissions && (state.readBlocked || (model.autoPaste && !state.pasteAccess)) {
            Image(systemName: "exclamationmark.circle.fill")
              .foregroundStyle(selected ? Color(nsColor: theme.selectedInk) : .orange)
              .accessibilityLabel("需要检查权限")
          }
        }
        .lineLimit(1).padding(.horizontal, 8).frame(height: compact ? 30 : 31)
        .foregroundStyle(selected ? Color(nsColor: theme.selectedInk) : .primary)
        .background(selected ? theme.color : Color.primary.opacity(hoveredPane == item ? 0.07 : 0),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain).id(item)
      .onHover { if $0 { hoveredPane = item } else if hoveredPane == item { hoveredPane = nil } }
      .accessibilityAddTraits(selected ? .isSelected : [])
    }
  }

  @ViewBuilder private var paneContents: some View {
    switch state.pane {
    case .general: general
    case .statusMenu: StatusMenuSettings(model: model)
    case .toolbar: ToolbarSettings(model: model)
    case .drag: dragging
    case .clipboard: clipboard
    case .capture: captureSettings
    case .web: WebAlertSettings(alerts: model.live.webAlerts)
    case .organizer: OrganizerSettings(organizer: model.organizer)
    case .permissions: PermissionChecks()
    case .appearance: appearance
    case .shortcuts: shortcuts
    case .commands:
      CommandSettings()
      Section {
        navigationRow(.aiService, title: CommandAI.saved == nil ? "配置 AI 服务" : "管理 AI 服务")
      }
    case .aiService: AIServiceSettings()
    case .split: SplitSettings(model: model) { state.navigate(to: .shortcuts) }
    case .data:
      StorageSettings(model: model)
      Section("高级设置") {
        navigationRow(.configuration, title: "导入、导出与重置配置")
      }
    case .configuration: ProfileSettings(model: model)
    case .disk: LargeFileCleanupSettings()
    case .modes:
      ModeSettings(model: model)
      Section {
        DisclosureGroup {
          navigationRow(.web)
        } label: {
          AdvancedAlertsLabel(alerts: model.live.webAlerts)
        }
      }
    case .guide: GuideSettings(model: model, state: state)
    case .about: about
    }
  }

  private func navigationRow(_ pane: SettingsPane, title: String? = nil) -> some View {
    Button { state.navigate(to: pane) } label: {
      HStack {
        Label(title ?? pane.title, systemImage: pane.details.0)
        Spacer()
        Image(systemName: "chevron.right").foregroundStyle(.tertiary).accessibilityHidden(true)
      }
      .contentShape(Rectangle())
    }.buttonStyle(.plain)
  }

  private var header: some View {
    let pane = state.pane
    return HStack(spacing: 12) {
      if let parent = pane.parent {
        Button { state.navigate(to: parent) } label: {
          Label(parent.title, systemImage: "chevron.left")
        }.isletLink().help("返回" + parent.title)
        Divider().frame(height: 16)
      }
      Text(pane.parent == nil ? pane.root.title : pane.title).font(.title2.weight(.semibold))
      if pane.parent == nil && pane.tabs.count > 1 {
        Picker("设置分类", selection: Binding(get: { state.pane }, set: { state.navigate(to: $0) })) {
          ForEach(pane.tabs, id: \.self) { tab in
            Text(tab.tabTitle).tag(tab)
          }
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
      }
      Spacer(minLength: 0)
      SettingsReset(model: model, pane: pane).id(pane).controlSize(.small)
    }
    .padding(.horizontal, 22).frame(height: 44)
  }

  var body: some View {
    HStack(spacing: 0) {
      sidebar
      VStack(alignment: .leading, spacing: 0) {
        header
        if state.pane == .disk {
          paneContents
        } else {
          Form { paneContents }
            .id(state.pane).formStyle(.grouped).toggleStyle(CompactSwitchStyle())
        }
      }
      .tabTransition(SettingsPane.allCases.firstIndex(of: state.pane) ?? 0,
                     duration: model.profile.pageDuration, vertical: true)
      .background(Color(nsColor: .windowBackgroundColor))
    }
    .frame(minWidth: 676, minHeight: 460)
    .background(Color(nsColor: .windowBackgroundColor))
    .onKeyPress(keys: ["f"], phases: .down) { press in
      guard press.modifiers == .command, model.recording == nil else { return .ignored }
      searching = true
      return .handled
    }
    .onChange(of: state.query) {
      if state.filtering, let first = matches.first { state.pane = first }
    }
    .onChange(of: state.pane) { model.recording = nil; model.shortcutMessage = "" }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
      model.recording = nil
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    {
      _ in state.refresh()
    }
  }

  @ViewBuilder private var about: some View {
    Section {
      LabeledContent(Self.name, value: Self.versionLabel)
        .task {
          guard buildID == nil, let id = await InstalledUpdate.runningBuildID(),
            !Task.isCancelled else { return }
          buildID = id
        }
      if let buildID {
        LabeledContent("构建标识") {
          Text(verbatim: buildID).monospaced().textSelection(.enabled)
        }.help("同一版本的不同构建可以通过此标识区分")
      }
      LabeledContent("运行位置") {
        Button("在访达中显示") {
          NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        }
      }
    }
    Section("版本更新") {
      HStack {
        Button(checkingUpdate ? "正在检查…" : "检查更新") {
          checkingUpdate = true
          updateResult = nil
          updateMessage = ""
          manualArchive = nil
          let installed = Self.version
          Task {
            let result = await ReleaseUpdates.check(installed: installed)
            updateResult = result
            checkingUpdate = false
          }
        }
        .disabled(checkingUpdate || applyingUpdate || openingTerminal || Self.version.isEmpty)
        Spacer()
        Link("GitHub 发布页 ↗", destination: ReleaseUpdates.releases).isletLink()
      }
      DisclosureGroup("高级更新选项") {
        Button {
          confirmTerminalUpdate = true
        } label: {
          Label(openingTerminal ? "正在打开…" : "在终端更新…", systemImage: "terminal")
        }
        .help("用内置安装脚本检查并更新当前副本，在终端查看进度")
        .disabled(checkingUpdate || applyingUpdate || openingTerminal || Self.version.isEmpty)
        .alert("在终端更新轻屿？", isPresented: $confirmTerminalUpdate) {
          Button("取消", role: .cancel) {}
          Button("打开终端") {
            openingTerminal = true
            updateMessage = ""
            Task {
              updateMessage = await model.openTerminalUpdate()
              openingTerminal = false
            }
          }
        } message: {
          Text("内置脚本将从 GitHub 获取最新正式版，只更新当前副本。校验通过后会请求退出并重新启动，请先保存工作。"
            + (model.backupClips ? "" : "\n未开启剪贴板备份，退出会清空历史。"))
        }
      }
      switch updateResult {
      case .available(let version, let url):
        HStack {
          Text("发现新版 \(version)")
          Spacer()
          if let manualArchive {
            Button("在访达中显示") {
              NSWorkspace.shared.activateFileViewerSelecting([manualArchive])
            }
          } else {
            Button(applyingUpdate ? "正在下载和验证…" : "下载并安装") {
              applyingUpdate = true
              updateMessage = ""
              Task {
                let outcome = await model.installUpdate(version, url)
                updateMessage = outcome.message
                manualArchive = outcome.savedArchive
                applyingUpdate = false
              }
            }
            .disabled(applyingUpdate || openingTerminal)
          }
        }
        if !model.backupClips {
          Text("未开启剪贴板备份，重启会清空历史。").foregroundStyle(.secondary)
        }
      case .current:
        Text("当前版本号与 GitHub 最新发布版相同。").foregroundStyle(.secondary)
      case .aheadOfRelease(let version):
        Text("当前版本号高于 GitHub 最新发布版 \(version)，无需更新。")
          .foregroundStyle(.secondary)
      case .rateLimited:
        Text("GitHub 暂时限制了查询次数，请稍后重试或打开发布页。")
          .foregroundStyle(.secondary)
      case .incompatible:
        Text("发现新版，但暂时没有适用于这台 Mac 的可验证安装包。").foregroundStyle(.secondary)
      case .unavailable:
        Text("无法获取版本。请检查网络，或打开发布页重试。")
          .foregroundStyle(.secondary)
      case nil:
        EmptyView()
      }
      if !updateMessage.isEmpty {
        Text(updateMessage).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  @ViewBuilder private var general: some View {
    Section("启动") {
      Toggle(
        "登录时启动",
        isOn: Binding(get: { state.status == .enabled }, set: { state.setEnabled($0) })
      )

      if state.status == .requiresApproval {
        HStack {
          Text("需要在系统设置中允许登录项。").foregroundStyle(.secondary)
          Spacer()
          Button("取消申请") { state.setEnabled(false) }
          Button("前往设置…") { SMAppService.openSystemSettingsLoginItems() }
        }
      } else if state.status == .notFound || !state.message.isEmpty {
        HStack {
          if state.message.isEmpty {
            Text("未找到登录项，打开开关可尝试注册。").foregroundStyle(.secondary)
          }
          Spacer()
          Button("重新检查") { state.refresh() }
          Button("前往设置…") { SMAppService.openSystemSettingsLoginItems() }
        }
      }
      if !state.message.isEmpty {
        Text(state.message).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
    }
    Section("暂存") {
      Toggle("重新启动时恢复暂存文件和草稿", isOn: Binding(
        get: { model.restoreShelf }, set: { if $0 { model.restoreShelf = true } else { confirmShelf = true } }))
        .alert("删除本机暂存恢复副本？", isPresented: $confirmShelf) {
          Button("取消", role: .cancel) {}
          Button("关闭并删除副本", role: .destructive) { model.restoreShelf = false }
        } message: { Text("当前暂存、原件和导出文件将保留。退出后无法恢复当前暂存和草稿。") }
        .help("本机保存文件路径、草稿和暂存图片。关闭后会删除恢复副本，当前暂存内容仍可使用。")
      navigationRow(.capture)
    }
  }

  private func shortcutRow(_ action: ShortcutAction, _ enabled: Binding<Bool>, _ failed: Bool) -> some View {
    HStack {
      // Keep the persisted shortcut identifier separate from its display name.
      Toggle(action == .capture ? StatusAction.capture.label.0 : action.rawValue, isOn: enabled)
      Button(model.recording == action ? "请按组合键…" : model.profile.shortcuts[action].title) {
        model.shortcutMessage = ""
        model.recording = model.recording == action ? nil : action
      }.monospaced().frame(minWidth: 94)
      if failed { Text("已被占用").foregroundStyle(.orange) }
    }
  }

  private func optionalShortcutRow(_ action: ShortcutAction) -> some View {
    HStack {
      Text(action == .commands ? SettingsPane.commands.title : action.rawValue)
      Spacer()
      if model.failedExtras.contains(action) { Text("已被占用").foregroundStyle(.orange) }
      Button(model.recording == action ? "请按组合键…" : model.profile.shortcuts.extra[action]?.title ?? "录制…") {
        model.shortcutMessage = ""
        model.recording = model.recording == action ? nil : action
      }.monospaced()
      Button("移除") { model.recording = nil; model.profile.shortcuts.extra[action] = nil }
        .disabled(model.profile.shortcuts.extra[action] == nil)
        .accessibilityLabel("移除" + action.rawValue + "快捷键")
    }
  }

  @ViewBuilder private var captureSettings: some View {
    Section("全局快捷键") {
      shortcutRow(.capture, $model.captureKey, model.captureKeyFailed)
      optionalShortcutRow(.pinCapture)
      if !model.shortcutMessage.isEmpty { Text(model.shortcutMessage).foregroundStyle(.orange) }
      Text("选区确认后，回车复制或贴图，⌘↩ 放入暂存并识别文字。按 L 截长屏。")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    Section("接收与恢复") {
      Toggle("自动接收系统截图（⇧⌘4）", isOn: $model.systemScreenshots)
        .help("新保存的系统截图会加入暂存，原文件保留，最近一张会在本机识别文字。")
      Toggle("重启后恢复打开的贴图", isOn: Binding(
        get: { !disablePictureResume }, set: { model.capture.pictures.setResumePins($0) }))
        .help("正常退出时在本机保存打开的贴图，包括隐藏分组。")
      LabeledContent("贴图分组") {
        Button("管理贴图组…") { model.capture.pictures.showGroupManager() }
      }
    }
    Section("相关设置") {
      navigationRow(.permissions, title: "检查屏幕录制与辅助功能权限")
      navigationRow(.toolbar, title: "在顶部工具栏显示相机")
      navigationRow(.statusMenu, title: "设置菜单栏右键操作")
      navigationRow(.aiService, title: "配置截图翻译的 AI 服务")
    }
  }

  @ViewBuilder private var shortcuts: some View {
    Section("全局快捷键") {
      shortcutRow(.panel, $model.hotkeyEnabled, model.hotkeyFailed)
      shortcutRow(.clipboard, $model.clipHotkey, model.clipKeyFailed)
      shortcutRow(.capture, $model.captureKey, model.captureKeyFailed)
      Text("点按组合键开始录制。使用至少两个修饰键（含 ⌘ 或 ⌃）和一个字母或数字，按 Esc 取消。")
        .foregroundStyle(.secondary)
      if !model.shortcutMessage.isEmpty { Text(model.shortcutMessage).foregroundStyle(.orange) }
    }
    Section("可选全局快捷键") {
      ForEach([ShortcutAction.commands, .split, .pinCapture, .live, .draft, .pause, .clear], id: \.self) { action in
        optionalShortcutRow(action)
      }
      Text("新建文字会保留已有草稿。清空仅影响当前暂存页，10 秒内可撤销。").foregroundStyle(.secondary)
    }
    Section("面板内") {
      LabeledContent("统一搜索", value: "⌘K")
      LabeledContent("新建文字", value: "⌘N")
      LabeledContent("查找文件", value: "⌘F")
      LabeledContent("打开设置", value: "⌘,")
    }
  }

  @ViewBuilder private var appearance: some View {
    Section("面板") {
      Picker("面板尺寸", selection: $model.profile.size) {
        ForEach(PanelSize.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }.pickerStyle(.segmented)
      Picker("按钮主题色", selection: $model.profile.buttonTheme) {
        ForEach(ButtonTheme.allCases, id: \.self) { Text($0.title).tag($0) }
      }.pickerStyle(.segmented)
    }
    LayoutSettings(model: model)
    Section("外观与交互") {
      Toggle("显示顶部胶囊和右上角任务提醒", isOn: $model.capsuleEnabled)
      Toggle("极简胶囊，空闲时隐藏", isOn: $model.minimalCapsule)
        .disabled(!model.capsuleEnabled)
        .help("收起后短暂显示暂存文件，隐藏后可点击菜单栏图标取用。")
      Toggle("指针悬停在胶囊上时展开", isOn: $model.hoverExpand)
        .disabled(!model.capsuleEnabled)
      Toggle("全屏时隐藏自动提示", isOn: $model.avoidFullScreen)
        .help("全屏时隐藏胶囊、任务提醒和顶部自动接收区。拖着文件左右摇动仍可唤出接收区。")
      Toggle("播放展开、收起和切换动画", isOn: $model.motion)
    }
  }

  @ViewBuilder private var clipboard: some View {
    Section("剪贴板历史") {
      Toggle("记录新复制的内容", isOn: $model.recordClips)
      if let until = model.pausedUntil, until > Date() {
        HStack {
          Text("已暂停至 " + until.formatted(date: .omitted, time: .shortened))
          Spacer()
          Button("结束暂停") { model.pausedUntil = nil }
        }
      } else if model.recordClips {
        HStack {
          Button("暂停 10 分钟") { model.pausedUntil = Date().addingTimeInterval(600) }
          Button("暂停 1 小时") { model.pausedUntil = Date().addingTimeInterval(3600) }
        }
      }
      Toggle("本机加密备份，重启后恢复历史和分组", isOn: Binding(
        get: { model.backupClips }, set: { enabled in
          if !enabled { confirmClips = true }
          else if model.clipBackupError.isEmpty || model.backupNow() { model.backupClips = true }
        }))
        .alert("删除本机剪贴板备份？", isPresented: $confirmClips) {
          Button("取消", role: .cancel) {}
          Button("关闭并删除备份", role: .destructive) { model.backupClips = false }
        } message: { Text("当前历史和分组将保留到退出。系统剪贴板不受影响。") }
        .help("关闭会删除本机备份，当前历史保留到退出。")
      if !model.clipBackupError.isEmpty {
        Text(model.clipBackupError).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        if model.clipBackupError == ClipBackup.eraseFailure {
          Button("重试删除旧备份") { _ = model.backupNow() }
        }
      }
      if state.readBlocked {
        Text("系统已阻止读取。请在系统设置中允许轻屿从其他 App 粘贴。")
          .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      Text("最多保留 \(model.clipCapacity) 条，内容总量上限 96 MiB。关闭备份将删除本机备份，退出后清空历史。跳过带有保密标记的内容，普通文本中的敏感信息仍可能被记录。")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    if let clips = model.clipState { ClipManagement(model: model, state: clips) }
    Section("隐私") {
      Picker("未固定记录保留时间", selection: $model.clipLifetime) {
        Text(model.backupClips ? "不自动过期" : "直到退出").tag(0)
        Text("10 分钟").tag(600)
        Text("1 小时").tag(3600)
        Text("24 小时").tag(86400)
      }
      HStack {
        Text("忽略以下应用的新复制内容")
        Spacer()
        Button("选择应用…") {
          let panel = NSOpenPanel()
          panel.allowedContentTypes = [.applicationBundle]
          panel.allowsMultipleSelection = true
          panel.directoryURL = URL(fileURLWithPath: "/Applications")
          panel.prompt = "忽略"
          guard panel.runModal() == .OK else { return }
          for url in panel.urls {
            if let id = Bundle(url: url)?.bundleIdentifier {
              model.excludedApps[id] = url.deletingPathExtension().lastPathComponent
            }
          }
        }
      }
      ForEach(model.excludedApps.keys.sorted(), id: \.self) { id in
        HStack {
          Text(model.excludedApps[id] ?? id).help(id)
          Spacer()
          Button("移除") { model.excludedApps.removeValue(forKey: id) }
        }
      }
      Text("根据来源标记和前台应用判断，快速切换应用时可能漏判。缩短期限会立即清理过期记录，系统剪贴板不受影响。")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    Section("选择后") {
      Toggle("自动粘贴到原应用", isOn: $model.autoPaste)
      if model.autoPaste && !state.pasteAccess {
        HStack {
          Text("自动粘贴需要辅助功能权限。未授权时，选中后按 ⌘V 粘贴。")
            .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
          Spacer()
          Button("开启辅助功能…") {
            PasteRelay.requestAccess()
            state.refresh()
          }
        }
      } else {
        Text(model.autoPaste ? "按 ⌘C 只复制，按 ⇧↩ 粘贴纯文本。" : "选中后复制到系统剪贴板，按 ⌘V 粘贴。")
          .foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder private var dragging: some View {
    Section("接收文件") {
      Toggle("拖到屏幕顶部时展开", isOn: $model.automatic)
      Toggle("拖动时左右摇动鼠标唤出接收区", isOn: $model.shakeEnabled)
        .help("拖着文件左右来回摇动，看到「松手放入轻屿」后松手。全屏时也可使用。")
      LabeledContent("摇动幅度") {
        Picker("摇动幅度", selection: $model.sensitivity) {
          Text("轻摇").tag(0)
          Text("标准").tag(1)
          Text("强摇").tag(2)
        }
        .labelsHidden().pickerStyle(.segmented).frame(width: 204)
      }
      .disabled(!model.shakeEnabled)
      Toggle("成功拖出后从暂存列表移除", isOn: $model.removeAfterDrop)
        .help("只移出列表，保留原文件。")
    }
    Section("导出位置") {
      HStack(spacing: 10) {
        Image(systemName: "folder.fill").font(.title2).foregroundStyle(ButtonTheme.current.color)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 3) {
          Text(model.outputRoot.lastPathComponent).lineLimit(1).truncationMode(.middle)
          Text((model.outputRoot.path as NSString).abbreviatingWithTildeInPath)
            .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .help(model.outputRoot.path)
        Spacer()
        Button("更改…", action: chooseFolder)
      }
    }
  }
}

/// Keep an active listener visible even when its configuration is collapsed.
private struct AdvancedAlertsLabel: View {
  @ObservedObject var alerts: WebAlerts

  var body: some View {
    HStack {
      Text("高级设置")
      if alerts.listener != nil {
        Spacer()
        Label("网页提醒已开启", systemImage: "globe").foregroundStyle(.secondary)
      }
    }
  }
}
