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

enum SettingsPane: String, CaseIterable {
  case general = "通用", statusMenu = "菜单栏", appearance = "外观与布局", shortcuts = "快捷键"
  case commands = "命令面板", split = "窗口分屏", drag = "拖拽与导出", modes = "场景与提醒", clipboard = "剪贴板", web = "网页接入", organizer = "自动整理"
  case permissions = "隐私与权限", data = "数据与存储", disk = "磁盘清理", guide = "上手与诊断", about = "关于"
  // Keep the original raw value for restored panes and saved command IDs.
  var title: String {
    switch self {
    case .commands: "统一搜索"
    case .organizer: "文件整理"
    default: rawValue
    }
  }

  // Disk cleanup remains directly searchable and can be opened from Live.
  // In the regular sidebar it belongs under Data & Storage.
  static func sidebarItems(matching query: String) -> [Self] {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return allCases.filter { item in
      term.isEmpty ? item != .disk : (item.title + " " + item.details.1).localizedCaseInsensitiveContains(term)
    }
  }

  var details: (String, String) {
    switch self {
    case .statusMenu: ("menubar.rectangle", "右键菜单 图标 命令面板 剪贴板历史 选择文件 截图上岛 截屏贴图 录屏 贴图组 贴出 隐藏 恢复 关闭")
    case .general: ("gearshape", "登录启动 系统截图 暂存恢复 草稿")
    case .modes: ("moon", "场景 专注 演示 免打扰 提醒声音 试听 模块 AI 终端")
    case .guide: ("questionmark.circle", "首次使用 引导 快速上手 诊断 状态")
    case .appearance: ("rectangle.3.group", "主题 按钮主题色 石墨灰 颜色 配色 强调色 跟随系统 深色 浅色 显示器 网格 面板尺寸 顶部工具栏 录屏 固定面板 更多菜单 收起面板 按钮 胶囊 极简 悬停 全屏 高级 动画速度 尺寸 宽度 高度 位置 隔空投送")
    case .commands: ("magnifyingglass", "命令面板 搜索 推荐 拼音 收藏 最近使用 AI API Key 模型 服务")
    case .split: ("rectangle.split.2x1", "窗口分屏 轮盘 贴边 拖动 间距 布局 Loop Option ⌥ 触发键")
    case .shortcuts: ("keyboard", "组合键 热键 截屏贴图 截图上岛 快捷方式 剪贴板历史")
    case .drag: ("arrow.up.doc", "摇动 摇晃 唤出 保存位置 文件夹 接收 移除")
    case .clipboard: ("doc.on.clipboard", "历史 分组 备份 自动粘贴 保留时间 忽略应用 隐私 清理 容量 颜色 暂停")
    case .web: ("globe", "通知 提醒 接口 来源")
    case .organizer: ("folder", "文件夹 规则 下载 手动 预览 移动")
    case .permissions: ("hand.raised", "辅助功能 屏幕录制 授权")
    case .data: ("internaldrive", "内存清理 清理内存 高占用应用 memory RAM 缓存 容量 存储 导入 导出 配置 重置 默认 备份")
    case .disk: ("internaldrive.fill", "磁盘 大文件 清理文件 硬盘 已用容量 总容量 可用空间 废纸篓 存储 disk cleanup")
    case .about: ("info.circle", "版本 构建标识 运行位置 访达 检查更新 高级 在终端更新 安装脚本 升级 GitHub")
    }
  }
}

struct PreferencesView: View {
  @ObservedObject var model: Model
  @ObservedObject var state: PreferencesState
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

  private var sidebarSelection: SettingsPane {
    state.pane == .disk && state.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? .data : state.pane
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
        ScrollViewReader { proxy in
          // The native sidebar selection uses the desktop accent even when
          // the enclosing window has its own tint. Draw only the row highlight.
          ScrollView {
            VStack(alignment: .leading, spacing: 1) {
              paneRows(items)
            }.padding(.horizontal, 9).padding(.vertical, 8)
          }
          .focusable().focused($navigating).focusEffectDisabled()
          .onMoveCommand { direction in
            guard let index = items.firstIndex(of: sidebarSelection),
                  direction == .up || direction == .down else { return }
            let next = index + (direction == .down ? 1 : -1)
            if items.indices.contains(next) { state.pane = items[next] }
          }
          .onAppear { proxy.scrollTo(sidebarSelection) }
          .onChange(of: state.pane) { proxy.scrollTo(sidebarSelection) }
          .onChange(of: state.query) { if state.query.isEmpty { proxy.scrollTo(sidebarSelection) } }
        }
      }
    }
    .frame(width: 180)
    .background(GlassBackdrop(radius: 16))
    .padding(.leading, 8).padding(.vertical, 8)
  }

  private func sidebarHeading(_ title: String) -> some View {
    Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
      .padding(.leading, 8).padding(.top, 13).padding(.bottom, 4)
      .accessibilityAddTraits(.isHeader)
  }

  private func paneRows(_ items: [SettingsPane]) -> some View {
    ForEach(items, id: \.self) { item in
      if state.query.isEmpty {
        if item == .commands { sidebarHeading("功能") }
        if item == .permissions { sidebarHeading("管理与支持") }
      }
      let selected = sidebarSelection == item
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
        .lineLimit(1).padding(.horizontal, 8).frame(height: 31)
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
    case .drag: dragging
    case .clipboard: clipboard
    case .web: WebAlertSettings(alerts: model.live.webAlerts)
    case .organizer: OrganizerSettings(organizer: model.organizer)
    case .permissions: PermissionChecks()
    case .appearance: appearance
    case .shortcuts: shortcuts
    case .commands: CommandSettings()
    case .split: SplitSettings(model: model) { state.pane = .shortcuts }
    case .data: StorageSettings(model: model)
    case .disk: LargeFileCleanupSettings()
    case .modes: ModeSettings(model: model)
    case .guide: GuideSettings(model: model, state: state)
    case .about: about
    }
  }

  var body: some View {
    HStack(spacing: 0) {
      sidebar
      VStack(alignment: .leading, spacing: 0) {
        HStack {
          if state.pane == .disk {
            Button {
              state.query = ""
              state.pane = .data
            } label: {
              Label("数据与存储", systemImage: "chevron.left")
            }.isletLink().help("返回数据与存储")
            Divider().frame(height: 16)
          }
          Text(state.pane.title).font(.title2.weight(.semibold))
          Spacer()
          SettingsReset(model: model, pane: state.pane).id(state.pane).controlSize(.small)
        }.padding(.horizontal, 22).frame(height: 42)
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
      if !matches.contains(sidebarSelection), let first = matches.first { state.pane = first }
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
    Section("暂存与截图") {
      Toggle("重新启动时恢复暂存文件和草稿", isOn: Binding(
        get: { model.restoreShelf }, set: { if $0 { model.restoreShelf = true } else { confirmShelf = true } }))
        .alert("删除本机暂存恢复副本？", isPresented: $confirmShelf) {
          Button("取消", role: .cancel) {}
          Button("关闭并删除副本", role: .destructive) { model.restoreShelf = false }
        } message: { Text("当前暂存、原件和导出文件将保留。退出后无法恢复当前暂存和草稿。") }
        .help("本机保存文件路径、草稿和暂存图片。关闭后会删除恢复副本，当前暂存内容仍可使用。")
      Toggle("自动接收系统截图（⌘⇧4）", isOn: $model.systemScreenshots)
        .help("通过 Spotlight 接收新保存的系统截图，保留原文件，最近一张在本机识别文字。")
    }
  }

  private func shortcutRow(_ action: ShortcutAction, _ enabled: Binding<Bool>, _ failed: Bool) -> some View {
    HStack {
      Toggle(action.rawValue, isOn: enabled)
      Button(model.recording == action ? "请按组合键…" : model.profile.shortcuts[action].title) {
        model.shortcutMessage = ""
        model.recording = model.recording == action ? nil : action
      }.monospaced().frame(minWidth: 94)
      if failed { Text("已被占用").foregroundStyle(.orange) }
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
        HStack {
          Text(action == .commands ? SettingsPane.commands.title : action.rawValue)
          Spacer()
          if model.failedExtras.contains(action) { Text("已被占用").foregroundStyle(.orange) }
          Button(model.recording == action ? "请按组合键…" : model.profile.shortcuts.extra[action]?.title ?? "录制…") {
            model.recording = model.recording == action ? nil : action
          }
          Button("移除") { model.recording = nil; model.profile.shortcuts.extra[action] = nil }
            .disabled(model.profile.shortcuts.extra[action] == nil)
        }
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
      Toggle("在屏幕顶部显示胶囊", isOn: $model.capsuleEnabled)
      Toggle("极简胶囊，空闲时隐藏", isOn: $model.minimalCapsule)
        .disabled(!model.capsuleEnabled)
        .help("收起后短暂显示暂存文件，隐藏后可点击菜单栏图标取用。")
      Toggle("指针悬停在胶囊上时展开", isOn: $model.hoverExpand)
        .disabled(!model.capsuleEnabled)
      Toggle("全屏时隐藏自动提示", isOn: $model.avoidFullScreen)
        .help("全屏时隐藏胶囊和顶部自动接收区。拖着文件左右摇动仍可唤出接收区。")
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
