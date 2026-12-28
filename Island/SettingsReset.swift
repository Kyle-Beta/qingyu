import SwiftUI

struct SettingsReset: View {
  @ObservedObject var model: Model
  let pane: SettingsPane
  @State private var confirm = false

  private var detail: String? {
    switch pane {
    case .statusMenu: "仅在右键菜单保留打开轻屿、统一搜索、剪贴板历史、设置和退出。保留快捷键和现有贴图。"
    case .general: "恢复提醒声音和自动接收系统截图。保留登录项与暂存恢复设置。"
    case .appearance: "恢复面板、按钮主题色、工具栏、显示器、胶囊和动画的默认设置。"
    case .shortcuts: "恢复默认快捷键（含统一搜索、窗口分屏与截屏贴图）并移除额外组合。保留快捷键开关。"
    case .split: "开启 Option（⌥）轮盘和直接拖动贴边，并将窗口间距设为零。"
    case .modes: "切换为办公模式，关闭时间管理并停止当前计时。恢复其他实时模块和声音，保留免打扰应用列表。"
    case .drag: "恢复顶部唤出、摇动和拖出行为。保留导出目录。"
    case .clipboard: "恢复自动粘贴和未固定记录不自动过期的设置。保留容量、记录开关、排除列表和备份。"
    case .web: "关闭网页服务并清除已设置的允许来源。"
    case .organizer: "用默认规则替换自定义规则。保留整理目录和已有文件。"
    default: nil
    }
  }

  var body: some View {
    if let detail {
      Button("恢复本页默认值…") { confirm = true }
        .disabled(pane == .organizer && model.organizer.locked)
        .help(pane == .organizer ? "请先停止整理并关闭预览" : detail)
        .alert("恢复「" + pane.rawValue + "」默认设置？", isPresented: $confirm) {
          Button("取消", role: .cancel) {}
          Button("恢复", role: .destructive) { reset() }
        } message: {
          Text(detail)
        }
    }
  }

  private func reset() {
    var options = model.profile
    let defaults = SettingsStore()
    switch pane {
    case .statusMenu: options.statusActions = nil
    case .general:
      UserDefaults.standard.set(true, forKey: "reminderSound")
      model.systemScreenshots = true
    case .appearance:
      options.resetToolbar()
      options.size = defaults.size
      options.grid = false
      options.adaptive = false
      options.theme = .system
      options.buttonTheme = .system
      options.badgeWidth = 0
      options.badgeHeight = 0
      options.position = 0
      options.duration = defaults.duration
      options.speed = defaults.speed
      options.motion = true
      options.hoverExpand = true
      model.capsuleEnabled = true
      model.minimalCapsule = true
      model.avoidFullScreen = true
      model.fixedScreen = ""
    case .shortcuts:
      model.recording = nil
      model.shortcutMessage = ""
      options.shortcuts = Shortcuts()
    case .split:
      options.splitGap = defaults.splitGap
      options.edgeSnap = defaults.edgeSnap
      options.snapWithoutShift = defaults.snapWithoutShift
      options.splitWithOption = defaults.splitWithOption
    case .modes:
      options.scene = .work
      options.ai = true
      options.terminal = true
      options.metrics = true
      options.timer = defaults.timer
      options.fileSound = true
      options.aiSound = true
      options.webSound = true
      options.timerSound = true
      options.taskSound = true
      UserDefaults.standard.set(true, forKey: "reminderSound")
    case .drag:
      options.automatic = true
      options.shakeEnabled = true
      options.removeAfterDrop = false
      options.sensitivity = defaults.sensitivity
    case .clipboard:
      model.autoPaste = true
      model.clipLifetime = 0
    case .web: model.live.webAlerts.resetSource()
    case .organizer: model.organizer.setRules(FolderRule.examples)
    default: break
    }
    if model.profile != options { model.profile = options }
  }
}
