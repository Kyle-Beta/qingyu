import SwiftUI
import ApplicationServices

struct PermissionChecks: View {
  @State private var accessibility = false
  @State private var screen = false
  @State private var chrome = "检查中"
  @State private var generation = 0

  static func status(_ code: OSStatus?) -> String {
    switch code {
    case nil: return "Chrome 未运行"
    case 0: return "已允许"
    case -1744: return "待授权"
    case -1743: return "未允许"
    default: return "无法确认"
    }
  }

  var body: some View {
    Section {
      row("辅助功能", "自动粘贴、调整其他应用的窗口", accessibility ? "已允许" : "未允许", "Accessibility")
      row("屏幕录制", "截图、录屏与系统声音", screen ? "已允许" : "未允许", "ScreenCapture")
      row("自动化", "复用 Chrome 已打开的标签页", chrome, "Automation")
    } header: {
      HStack {
        Text("权限自检")
        Spacer()
        Button("重新检查") { generation += 1 }
      }
    } footer: {
      Text("检查不会申请权限。打开 Chrome 后可重新检查自动化权限。首次申请请前往「网页」点按定位标签页。")
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      generation += 1
    }
    .task(id: generation) {
      #if !INTEGRATION
      accessibility = AXIsProcessTrusted()
      screen = CGPreflightScreenCaptureAccess()
      let code = await Task.detached { WebAlerts.chromePermission(prompt: false) }.value
      if !Task.isCancelled { chrome = Self.status(code) }
      #else
      chrome = Self.status(nil)
      #endif
    }
  }

  private func row(_ title: String, _ detail: String, _ status: String, _ pane: String) -> some View {
    HStack(spacing: 10) {
      let allowed = status == "已允许"
      Image(systemName: allowed ? "checkmark.circle.fill" : "info.circle")
        .foregroundStyle(allowed ? Color.green : .secondary)
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
        Text(detail).font(.caption).foregroundStyle(.secondary)
      }
      Spacer()
      Text(status).foregroundStyle(.secondary)
      Button("系统设置") {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
          NSWorkspace.shared.open(url)
        }
      }.accessibilityLabel("打开" + title + "设置")
    }.padding(.vertical, 5)
  }
}
