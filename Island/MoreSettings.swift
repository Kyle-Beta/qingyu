import SwiftUI
import UniformTypeIdentifiers

extension NSScreen {
  var isletID: String {
    guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32,
      let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue()
    else { return localizedName }
    return CFUUIDCreateString(nil, uuid) as String
  }
}

struct LayoutSettings: View {
  @ObservedObject var model: Model
  @State private var displays = NSScreen.screens
  var body: some View {
    Section("显示") {
      Picker("明暗模式", selection: $model.profile.theme) {
        ForEach(Theme.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }.pickerStyle(.segmented)
      Picker("快捷键与胶囊所在屏幕", selection: $model.fixedScreen) {
        Text("跟随鼠标").tag("")
        ForEach(displays, id: \.isletID) { screen in Text(screen.localizedName).tag(screen.isletID)
        }
        if !model.fixedScreen.isEmpty && model.preferredScreen == nil {
          Text("显示器已断开，暂时跟随鼠标").tag(model.fixedScreen)
        }
      }.onReceive(
        NotificationCenter.default.publisher(
          for: NSApplication.didChangeScreenParametersNotification)
      ) { _ in
        displays = NSScreen.screens
      }
      Toggle("使用文件网格", isOn: $model.profile.grid)
      Toggle("随暂存文件数量增加高度", isOn: $model.profile.adaptive)
      Picker("动画速度", selection: $model.profile.speed) {
        Text("舒缓").tag(0.75)
        Text("标准").tag(1.0)
        Text("快速").tag(1.4)
      }.pickerStyle(.segmented).disabled(!model.motion)
    }
    Section("顶部工具栏") {
      Toggle("显示顶部工具栏", isOn: $model.profile.showToolbar)
      Text("控制「实时」右侧的按钮。右键点按面板顶部，可恢复工具栏或使用隐藏的功能。")
        .foregroundStyle(.secondary)
      ForEach(model.profile.order, id: \.self) { tool in
        HStack {
          Toggle(tool.rawValue, isOn: visibility(tool))
          Button {
            move(tool, by: -1)
          } label: {
            IslandToolGlyph(symbol: "chevron.up")
          }
          .buttonStyle(.plain).disabled(model.profile.order.first == tool)
          .accessibilityLabel("前移" + tool.rawValue).help("前移" + tool.rawValue)
          Button {
            move(tool, by: 1)
          } label: {
            IslandToolGlyph(symbol: "chevron.down")
          }
          .buttonStyle(.plain).disabled(model.profile.order.last == tool)
          .accessibilityLabel("后移" + tool.rawValue).help("后移" + tool.rawValue)
        }
      }
      .disabled(!model.profile.showToolbar)
    }
    Section("胶囊尺寸与位置") {
      Stepper(
        "宽度增加 \(model.profile.badgeWidth) 点", value: $model.profile.badgeWidth, in: 0...100,
        step: 10)
      Stepper(
        "高度增加 \(model.profile.badgeHeight) 点", value: $model.profile.badgeHeight, in: 0...16,
        step: 2)
      Stepper("极简模式停留 \(model.profile.duration) 秒", value: $model.profile.duration, in: 1...60)
      Slider(
        value: Binding(
          get: { Double(model.profile.position) }, set: { model.profile.position = Int($0) }),
        in: -100...100, step: 5
      ) {
        Text("水平位置")
      } minimumValueLabel: {
        Text("左")
      } maximumValueLabel: {
        Text("右")
      }
      Button("居中") { model.profile.position = 0 }
    }
  }
  private func visibility(_ tool: ToolItem) -> Binding<Bool> {
    Binding(get: { model.profile.toolEnabled(tool) },
            set: { model.profile.setTool(tool, enabled: $0) })
  }
  private func move(_ tool: ToolItem, by delta: Int) {
    guard let i = model.profile.order.firstIndex(of: tool),
      model.profile.order.indices.contains(i + delta)
    else { return }
    model.profile.order.swapAt(i, i + delta)
  }
}

struct ModeSettings: View {
  @State private var confirmStop = false
  @ObservedObject var model: Model
  @AppStorage("reminderSound") private var sound = true
  var body: some View {
    Section("场景") {
      Picker("当前模式", selection: $model.profile.scene) {
        ForEach(SceneMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }.pickerStyle(.segmented)
      Text("办公使用常规提醒。专注只显示待处理胶囊，演示隐藏全部胶囊。专注和演示都会静音，仍可手动展开。")
        .foregroundStyle(.secondary)
    }
    Section("实时模块") {
      Toggle("接收 AI 会话事件", isOn: $model.profile.ai)
      Toggle("接收新终端任务", isOn: $model.profile.terminal)
      Toggle("系统状态", isOn: $model.profile.metrics)
      Toggle("时间管理（番茄钟）", isOn: Binding(
        get: { model.profile.timer },
        set: { enabled in
          if !enabled && model.pomodoro.active { confirmStop = true }
          else { model.profile.timer = enabled }
        }))
        .alert("停止计时并关闭时间管理？", isPresented: $confirmStop) {
          Button("取消", role: .cancel) {}
          Button("停止并关闭", role: .destructive) { model.profile.timer = false }
        } message: {
          Text("当前倒计时将重置，已完成的轮数会保留。")
        }
      Text("开启后，可在「实时」页和统一搜索中使用番茄钟。")
        .font(.caption).foregroundStyle(.secondary)
      Text("已接收的任务可继续处理。截图、网页、剪贴板和整理可在各自设置中关闭。").foregroundStyle(.secondary)
    }
    Section("前台应用免打扰") {
      Button("选择应用…") {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
          if let id = Bundle(url: url)?.bundleIdentifier {
            model.quietApps[id] = url.deletingPathExtension().lastPathComponent
          }
        }
      }
      ForEach(model.quietApps.keys.sorted(), id: \.self) { id in
        HStack {
          Text(model.quietApps[id] ?? id)
          Spacer()
          Button("移除") { model.quietApps[id] = nil }
        }
      }
      Text("这些应用在前台时暂停声音并隐藏自动提示。").foregroundStyle(.secondary)
    }
    Section("提醒声音") {
      Toggle("允许提醒声音", isOn: $sound)
      Group {
        Toggle("网页", isOn: $model.profile.webSound)
        Toggle("AI 会话", isOn: $model.profile.aiSound)
        Toggle("终端任务", isOn: $model.profile.taskSound)
        Toggle("文件处理与整理", isOn: $model.profile.fileSound)
        if model.profile.timer { Toggle("番茄钟", isOn: $model.profile.timerSound) }
      }.disabled(!sound)
    }
  }
}

struct GuideSettings: View {
  @ObservedObject var model: Model
  @ObservedObject var state: PreferencesState
  var body: some View {
    Section("快速上手") {
      Label("点击菜单栏山峰图标展开，再点一次收起。", systemImage: "menubar.rectangle")
      Label("拖动文件到屏幕顶部中央，或左右摇动鼠标放入暂存。", systemImage: "arrow.up.doc")
      Label(
        "按 " + model.profile.shortcuts.clipboard.title + " 打开历史，选中后回车复制或粘贴。",
        systemImage: "doc.on.clipboard")
      Label(
        "按 " + model.profile.shortcuts.capture.title + " 框选截图，空格选择窗口。",
        systemImage: "camera.viewfinder")
      if model.profile.splitWithOption {
        Label("按住 Option（⌥）打开分屏轮盘，移动指针选布局，松键应用。", systemImage: "rectangle.split.2x1")
      }
      Button("检查粘贴与截图权限…") {
        state.query = ""
        state.pane = .permissions
      }
      Button("打开暂存") {
        NSApp.keyWindow?.performClose(nil)
        model.present()
        model.showingLive = false
      }
    }
    Section("运行诊断") {
      LabeledContent(
        "全局快捷键",
        value: model.hotkeyFailed || model.captureKeyFailed || model.clipKeyFailed
          || !model.failedExtras.isEmpty ? "存在冲突，请查看快捷键" : "未发现冲突")
      LabeledContent("剪贴板读取", value: state.readBlocked ? "已被系统阻止" : "未检测到阻止")
      LabeledContent(
        "剪贴板备份",
        value: model.clipBackupError.isEmpty
          ? (model.backupClips ? "已开启" : "已关闭") : model.clipBackupError)
      LabeledContent("暂存恢复", value: model.restoreShelf ? "已开启" : "已关闭")
      ServiceStatus(web: model.live.webAlerts, organizer: model.organizer)
      Button("重新检查") { state.refresh() }
    }
  }
}

private struct ServiceStatus: View {
  @ObservedObject var web: WebAlerts
  @ObservedObject var organizer: Organizer
  var body: some View {
    LabeledContent("网页服务", value: web.status)
    LabeledContent("自动整理", value: organizer.status.isEmpty ? "未运行" : organizer.status)
  }
}
