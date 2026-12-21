import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class IslandPreferences {
  private let model: Model
  private let state = PreferencesState()
  private var window: PreferencesWindow?

  init(model: Model) { self.model = model }

  var isVisible: Bool {
    guard let window else { return false }
    return window.isVisible && !window.isMiniaturized
  }

  func show(clipboard: Bool = false) {
    if clipboard { state.pane = 2 }
    if window == nil {
      let view = PreferencesView(model: model, state: state) { [weak self] in
        self?.chooseFolder()
      }
      let w = PreferencesWindow(
        contentRect: NSRect(x: 0, y: 0, width: 512, height: 442),
        styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
      w.title = "设置"
      w.isReleasedWhenClosed = false
      w.tabbingMode = .disallowed
      w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
      w.contentView = NSHostingView(rootView: view)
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
  @Published var pane = 0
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
      if value && status == .notRegistered {
        try service.register()
      } else if !value && (status == .enabled || status == .requiresApproval) {
        try service.unregister()
      }
      refresh()
    } catch {
      refresh()
      if status != .requiresApproval || !value {
        message = "无法更改登录项。\(error.localizedDescription)"
      }
    }
  }
}

struct PreferencesView: View {
  @AppStorage("reminderSound") private var reminderSound = true
  @ObservedObject var model: Model
  @ObservedObject var state: PreferencesState
  @State private var updateResult: ReleaseUpdates.Result?
  @State private var checkingUpdate = false
  @State private var applyingUpdate = false
  @State private var updateMessage = ""
  let chooseFolder: () -> Void

  private static let name =
    Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Islet"
  private static let version =
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
  private static let icon: NSImage = {
    if let file = Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
      let url = Bundle.main.url(forResource: file, withExtension: "icns"),
      let image = NSImage(contentsOf: url)
    {
      return image
    }
    return NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
  }()

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Image(nsImage: Self.icon)
          .resizable()
          .frame(width: 48, height: 48)
          .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 3) {
          Text(Self.name).font(.headline)
          if !Self.version.isEmpty {
            Text("版本 \(Self.version)").font(.callout).foregroundStyle(.secondary)
          }
        }
        Spacer()
        Picker("设置分类", selection: $state.pane) {
          Text("通用").tag(0)
          Text("拖拽").tag(1)
          Text("剪贴板").tag(2)
          Text("网页").tag(3)
          Text("整理").tag(4)
          Text("权限").tag(5)
        }
        .labelsHidden().pickerStyle(.segmented).frame(width: 326)
      }
      .padding(.horizontal, 20).padding(.vertical, 12)
      Divider()
      Form {
        switch state.pane {
        case 1: dragging
        case 2: clipboard
        case 3: WebAlertSettings(alerts: model.live.webAlerts)
        case 4: OrganizerSettings(organizer: model.organizer)
        case 5: PermissionChecks()
        default: general
        }
      }
      .formStyle(.grouped)
      .toggleStyle(.switch)
      .controlSize(.small)
    }
    .frame(width: 512, height: 442)
    .tint(Mono.ink)
    .background(Color(nsColor: .windowBackgroundColor))
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    {
      _ in state.refresh()
    }
  }

  @ViewBuilder private var general: some View {
    Section("版本更新") {
      HStack {
        Button(checkingUpdate ? "正在检查…" : "检查更新") {
          checkingUpdate = true
          updateResult = nil
          updateMessage = ""
          let installed = Self.version
          Task {
            let result = await ReleaseUpdates.check(installed: installed)
            updateResult = result
            checkingUpdate = false
          }
        }
        .disabled(checkingUpdate || applyingUpdate || Self.version.isEmpty)
        Spacer()
        Link("GitHub 发布页 ↗", destination: ReleaseUpdates.releases)
      }
      switch updateResult {
      case .available(let version, let url):
        HStack {
          Text("发现新版 \(version)")
          Spacer()
          Button(applyingUpdate ? "正在下载和验证…" : "下载并重启") {
            applyingUpdate = true
            updateMessage = ""
            Task {
              updateMessage = await model.installUpdate(version, url)
              applyingUpdate = false
            }
          }
          .disabled(applyingUpdate)
        }
        Text("重启会清空仅存在内存中的剪贴板历史。").foregroundStyle(.secondary)
        if !updateMessage.isEmpty {
          Text(updateMessage).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
      case .current:
        Text("当前已是最新版。").foregroundStyle(.secondary)
      case .rateLimited:
        Text("GitHub 暂时限制了查询次数，请稍后重试或打开发布页。")
          .foregroundStyle(.secondary)
      case .incompatible:
        Text("发现新版，但暂时没有适用于这台 Mac 的安装包。").foregroundStyle(.secondary)
      case .unavailable:
        Text("无法获取版本。请检查网络，或打开发布页重试。")
          .foregroundStyle(.secondary)
      case nil:
        EmptyView()
      }
    }
    Section("启动与快捷键") {
      Toggle(
        "登录时启动",
        isOn: Binding(get: { state.status == .enabled }, set: state.setEnabled)
      )
      .disabled(state.status == .notFound)

      if state.status == .requiresApproval {
        HStack {
          Text("需要在系统设置中允许登录项。").foregroundStyle(.secondary)
          Spacer()
          Button("取消申请") { state.setEnabled(false) }
          Button("前往设置…") { SMAppService.openSystemSettingsLoginItems() }
        }
      } else if state.status == .notFound {
        HStack {
          Text("系统找不到此应用的登录项。").foregroundStyle(.secondary)
          Spacer()
          Button("重新检查") { state.refresh() }
        }
      }
      if !state.message.isEmpty {
        Text(state.message).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Toggle("提醒声音", isOn: $reminderSound)
          .help("网页、任务和番茄钟共用。连续提醒在 1.5 秒内只响一次。")
        Button("试听") { NSSound(named: "Glass")?.play() }
      }
      Toggle("重新启动时恢复暂存文件和草稿", isOn: $model.restoreShelf)
        .help("本机保存文件路径、草稿和暂存图片。关闭后会删除恢复副本，当前暂存内容仍可使用。")
      Toggle(isOn: $model.hotkeyEnabled) {
        HStack(spacing: 8) {
          Text("全局显示或隐藏Islet")
          Text("⌃⌥D").font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
            .accessibilityLabel("Control Option D")
        }
      }
      Toggle("自动接收系统截图（⌘⇧4）", isOn: $model.systemScreenshots)
        .help("通过 Spotlight 接收新保存的系统截图，保留原文件，最近一张在本机识别文字。")
      Toggle("截图上岛     ⌃⌥S", isOn: $model.captureKey)
      if model.captureKey && model.captureKeyFailed {
        Text("截图快捷键不可用，请使用面板上的截图按钮。").foregroundStyle(.orange)
      }
      if model.hotkeyEnabled && model.hotkeyFailed {
        Text("快捷键可能被占用。请关闭冲突的快捷键，再重新开启此选项。")
          .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
    }

    Section("外观与交互") {
      Toggle("在屏幕顶部显示胶囊", isOn: $model.capsuleEnabled)
      Toggle("极简胶囊，空闲时隐藏", isOn: $model.minimalCapsule)
        .disabled(!model.capsuleEnabled)
        .help("收起后短暂显示暂存文件，隐藏后按 ⌃⌥D 取用。")
      Toggle("指针悬停在胶囊上时展开", isOn: $model.hoverExpand)
        .disabled(!model.capsuleEnabled)
      Toggle("全屏时隐藏自动提示", isOn: $model.avoidFullScreen)
      Toggle("播放展开和收起动画", isOn: $model.motion)
    }
  }

  @ViewBuilder private var clipboard: some View {
    Section("剪贴板历史") {
      Toggle("记录新复制的内容", isOn: $model.recordClips)
      Toggle("从屏幕底部调出历史     ⌘⇧V", isOn: $model.clipHotkey)
      if model.clipKeyFailed {
        Text("快捷键被占用。关闭冲突的快捷键后，重新开启此选项即可。")
          .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      if state.readBlocked {
        Text("系统已阻止读取。请在系统设置中允许Islet从其他 App 粘贴。")
          .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      Text("最多保留 50 条，仅存于本机内存，退出即清空。跳过带有保密标记的内容，普通文本中的敏感信息仍可能被记录。")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    Section("隐私") {
      Picker("未固定记录保留时间", selection: $model.clipLifetime) {
        Text("直到退出").tag(0)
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
        Image(systemName: "folder.fill").font(.title2).foregroundStyle(.blue)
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
