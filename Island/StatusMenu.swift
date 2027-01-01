import AppKit
import SwiftUI

enum StatusAction: String, CaseIterable, Codable {
  case commands, clipboard, files, capture, pin, recording, paste, groups, visibility, restore,
    closeAll, split, memoryOverview, cleanMemory

  static let standard: Set<Self> = [.commands, .clipboard]
  static let pictureActions: [Self] = [.groups, .visibility, .restore, .closeAll]

  var label: (String, String) {
    switch self {
    case .commands: ("统一搜索", "magnifyingglass")
    case .memoryOverview: ("内存概览", "chart.bar")
    case .cleanMemory: ("清理轻屿缓存", "memorychip")
    case .split: ("窗口分屏", "rectangle.split.2x1")
    case .clipboard: ("剪贴板历史", "doc.on.clipboard")
    case .files: ("选择文件…", "folder")
    case .capture: ("截图", "camera.viewfinder")
    case .pin: ("截屏贴图", "pin")
    case .recording: ("录屏…", "record.circle")
    case .paste: ("贴出剪贴板内容", "photo.on.rectangle")
    case .groups: ("贴图组", "square.stack")
    case .visibility: ("隐藏或显示当前组贴图", "eye")
    case .restore: ("恢复上一张贴图", "arrow.uturn.backward")
    case .closeAll: ("关闭全部贴图", "xmark.rectangle")
    }
  }

  func title(_ phase: ScreenRecorder.Phase) -> String {
    guard self == .recording else { return label.0 }
    switch phase {
    case .idle: return label.0
    case .configuring: return "录屏设置…"
    case .starting: return "正在启动录屏…"
    case .recording: return "停止录屏并保存"
    case .saving: return "正在保存录屏…"
    }
  }

  func enabled(_ phase: ScreenRecorder.Phase) -> Bool {
    self != .recording || (phase != .starting && phase != .saving)
  }
}

extension Desktop {
  @objc private func restorePictureMouse() {
    for pin in model.capture.pictures.windows { pin.ignoresMouseEvents = false }
  }
  func statusMenu() -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    func add(_ title: String, _ action: Selector) {
      menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
    }
    add("打开轻屿", #selector(openPanel))
    let visible = model.profile.statusActions ?? StatusAction.standard
    let phase = model.screenRecorder.phase
    let pictures = NSMenu(title: "贴图管理")
    pictures.autoenablesItems = false
    for action in StatusAction.allCases {
      guard visible.contains(action) || (action == .recording && phase != .idle) else { continue }
      let target = StatusAction.pictureActions.contains(action) ? pictures : menu
      let item = target.addItem(
        withTitle: action.title(phase), action: #selector(selectStatusAction(_:)), keyEquivalent: ""
      )
      item.target = self
      item.representedObject = action.rawValue
      item.isEnabled = action.enabled(phase)
      if action == .memoryOverview { item.isEnabled = model.canOpenMemoryOverview }
      if action == .cleanMemory && model.memoryExits.running { item.isEnabled = false }
      if action == .cleanMemory, model.memoryCleanup.running {
        item.title = "正在清理轻屿缓存…"
        item.isEnabled = false
      }
      if action == .groups { item.submenu = model.capture.pictures.groupMenu() }
    }
    if pictures.numberOfItems > 0 {
      menu.addItem(withTitle: pictures.title, action: nil, keyEquivalent: "").submenu = pictures
    }
    menu.addItem(.separator())
    if model.capture.pictures.windows.contains(where: { $0.ignoresMouseEvents }) {
      add("关闭贴图穿透", #selector(restorePictureMouse))
    }
    add("设置…", #selector(settings))
    add("退出轻屿", #selector(quit))
    return menu
  }

  @objc private func selectStatusAction(_ sender: NSMenuItem) {
    guard let key = sender.representedObject as? String, let action = StatusAction(rawValue: key)
    else { return }
    // The recording may have finished while the menu was tracking a click.
    // A stale Stop item must never be reinterpreted as a new setup request.
    if action == .recording, sender.title != action.title(model.screenRecorder.phase) { return }
    runStatusAction(action)
  }

  func runStatusAction(_ action: StatusAction) {
    switch action {
    case .commands: openCommands()
    case .memoryOverview: model.openMemoryOverview()
    case .cleanMemory:
      guard model.canCleanMemory else { return }
      // Don't reveal task titles, a draft or the active clipboard by opening
      // another panel just to confirm a cleanup.
      model.notice.dismiss(.memory)
      model.memoryCleanup.start(model) { [weak self] report in
        guard let self, !NSApp.isHidden, MemorySessionMonitor.shared.active, !self.model.capture.selecting,
          !self.model.capture.pictures.annotating, self.model.screenRecorder.phase == .idle else { return }
        if self.model.showingMemory, self.panel?.occlusionState.contains(.visible) == true,
          self.model.error.isEmpty && self.model.clearNotice.isEmpty { return }
        self.model.notice.show(report.notice, for: .memory, duration: 3)
      }
    case .split: split.show()
    case .clipboard: openClips()
    case .files: pickFiles()
    case .capture: takeScreenshot()
    case .pin: pinScreenshot()
    case .recording:
      if model.screenRecorder.phase == .recording {
        stopRecording()
      } else if action.enabled(model.screenRecorder.phase) {
        openRecordingOptions()
      }
    case .paste: pinClipboard()
    case .groups:
      model.capture.pictures.groupMenu().popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    case .visibility: togglePictures()
    case .restore: restorePicture()
    case .closeAll: closePictures()
    }
  }
}

struct StatusMenuSettings: View {
  @ObservedObject var model: Model
  @State private var confirmClose = false

  var body: some View {
    Section {
      Text("选择要在菜单栏图标的右键菜单中显示的操作。")
        .foregroundStyle(.secondary)
      rows([.commands, .split, .clipboard, .files, .memoryOverview, .cleanMemory])
    } header: {
      Text("常用操作")
    }
    Section {
      rows([.capture, .pin, .paste, .recording])
    } header: {
      Text("截图与录屏")
    } footer: {
      Text("录屏期间，右键菜单始终显示停止录屏的入口。")
    }
    Section {
      DisclosureGroup("贴图管理子菜单") {
        rows(StatusAction.pictureActions)
      }
    }
    .alert("关闭所有分组的贴图？", isPresented: $confirmClose) {
      Button("取消", role: .cancel) {}
      Button("关闭全部贴图", role: .destructive) { model.runStatusAction(.closeAll) }
    }
  }

  private func rows(_ actions: [StatusAction]) -> some View {
    ForEach(actions, id: \.self) { action in
      let title = action.label.0
      HStack(spacing: 12) {
        Image(systemName: action.label.1).frame(width: 18).foregroundStyle(.secondary)
        Text(title)
        Spacer()
        if action == .groups {
          Button("选择…") { model.runStatusAction(.groups) }
            .accessibilityLabel("选择和管理贴图组")
        } else if action == .closeAll {
          Button("关闭…") { confirmClose = true }
            .accessibilityLabel("关闭全部贴图")
        }
        Toggle(
          "在右键菜单显示" + action.label.0,
          isOn: Binding(
            get: { (model.profile.statusActions ?? StatusAction.standard).contains(action) },
            set: { show in
              var items = model.profile.statusActions ?? StatusAction.standard
              if show { items.insert(action) } else { items.remove(action) }
              model.profile.statusActions = items
            })
        )
        .labelsHidden()
        .help("在右键菜单显示" + action.label.0)
      }
    }
  }
}
