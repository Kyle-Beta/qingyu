import SwiftUI
import ApplicationServices

struct PermissionChecks: View {
  @State private var accessibility = false
  @State private var screen = false

  private func refresh() {
    #if !INTEGRATION
    accessibility = AXIsProcessTrusted()
    screen = CGPreflightScreenCaptureAccess()
    #endif
  }

  var body: some View {
    Section {
      row("辅助功能", "自动粘贴、调整其他应用的窗口", accessibility, "Accessibility")
      row("屏幕录制", "截图、录屏与系统声音", screen, "ScreenCapture")
    } header: {
      HStack {
        Text("权限自检")
        Spacer()
        Button("重新检查", action: refresh)
      }
    } footer: {
      Text("检查不会申请权限。")
    }
    .onAppear(perform: refresh)
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      refresh()
    }
  }

  private func row(_ title: String, _ detail: String, _ allowed: Bool, _ pane: String) -> some View {
    HStack(spacing: 10) {
      Image(systemName: allowed ? "checkmark.circle.fill" : "info.circle")
        .foregroundStyle(allowed ? Color.green : .secondary)
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
        Text(detail).font(.caption).foregroundStyle(.secondary)
      }
      Spacer()
      Text(allowed ? "已允许" : "未允许").foregroundStyle(.secondary)
      Button("系统设置") {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
          NSWorkspace.shared.open(url)
        }
      }.accessibilityLabel("打开" + title + "设置")
    }.padding(.vertical, 5)
  }
}
