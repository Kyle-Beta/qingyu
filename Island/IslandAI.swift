import SwiftUI

struct IslandAI {
  let source: String
  let kind: String
  let message: String
  let key: String
  let origin: SessionLink?

  init?(payload: String) {
    let parts = payload.components(separatedBy: "|")
    guard [3, 6].contains(parts.count), parts[0] == "ai", ["codex", "claude"].contains(parts[1]) else { return nil }
    if parts.count == 6 {
      guard parts[3].count == 16, parts[3].allSatisfy({ $0.isHexDigit }),
        let pid = Int32(parts[4]), pid >= 0, parts[5].isEmpty || SessionLink.validTTY(parts[5]) else { return nil }
      key = parts[1] + "." + parts[3]
      origin = pid > 1 ? SessionLink(pid: pid, tty: parts[5]) : nil
    } else {
      key = parts[1]
      origin = nil
    }
    source = parts[1]
    kind = parts[2]
    let name = source == "codex" ? "Codex" : "Claude"
    switch kind {
    case "approval": message = name + " 等待审批"
    case "input": message = name + " 等待输入"
    case "resume": message = name + " 已继续"
    case "done": message = name + " 本轮结束"
    case "failed": message = name + " 本轮失败"
    default: return nil
    }
  }

  static func quote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  static func configuration(source: String, path: String) throws -> String {
    var hooks = [String: [[String: Any]]]()
    func add(_ event: String, _ kind: String, matching matcher: String? = nil) {
      let command = quote(path) + " " + source + " " + kind
      var group: [String: Any] = ["hooks": [["type": "command", "command": command, "timeout": 3]]]
      if let matcher { group["matcher"] = matcher }
      hooks[event, default: []].append(group)
    }
    add("PermissionRequest", "approval")
    add("PostToolUse", "resume")
    add("Stop", "done")
    add("Interrupt", "resume")
    if source == "claude" {
      add("PreToolUse", "input", matching: "^AskUserQuestion$")
      add("Notification", "input", matching: "^(elicitation_dialog|elicitation_url_dialog|agent_needs_input)$")
      add("Notification", "resume", matching: "^(elicitation_complete|elicitation_response)$")
      add("PostToolUseFailure", "resume")
      add("StopFailure", "failed")
    }
    let data = try JSONSerialization.data(withJSONObject: ["hooks": hooks], options: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: data, as: UTF8.self)
  }
}

struct IslandAIMenu: View {
  @State private var status = ""
  private func enableCodex() {
    guard let script = Bundle.main.url(forResource: "island-ai-hook", withExtension: nil),
      let json = try? IslandAI.configuration(source: "codex", path: script.path)
    else { status = "找不到脚本"; return }
    let path = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex"
    let url = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("hooks.json")
    let alert = NSAlert()
    alert.messageText = "为 Codex 新建提醒配置？"
    alert.informativeText = "将在 " + url.path + " 新建配置，不覆盖已有文件。Codex 将调用Islet的本地脚本发送审批、继续和结束提醒。脚本不作审批决定。重启 Codex 后请用 /hooks 审核。"
    alert.addButton(withTitle: "新建配置")
    alert.addButton(withTitle: "取消")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    do {
      try Data(json.utf8).write(to: url, options: .withoutOverwriting)
      status = "已创建"
    } catch {
      let info = NSAlert()
      info.messageText = "未更改 Codex 配置"
      info.informativeText = FileManager.default.fileExists(atPath: url.path)
        ? "已有 hooks.json。请用菜单中的「复制 Codex 配置」手动合并并保留原有事件。"
        : error.localizedDescription
      info.runModal()
    }
  }
  private func copy(_ source: String, launch: Bool = false) {
    guard let script = Bundle.main.url(forResource: "island-ai-hook", withExtension: nil),
          let json = try? IslandAI.configuration(source: source, path: script.path) else {
      status = "未找到提醒脚本"
      return
    }
    let text = launch ? "claude --settings " + IslandAI.quote(json) : json
    NSPasteboard.general.clearContents()
    status = NSPasteboard.general.setString(text, forType: .string) ? "已复制" : "复制失败"
  }

  var body: some View {
    Menu {
      Text("单次接入 · 在终端粘贴并回车")
      Button("复制 Claude 单次启动命令") { copy("claude", launch: true) }
      Divider()
      Button("新建 Codex 提醒配置…") { enableCodex() }
      Text("合并到已有配置，保留其他钩子")
      Button("复制 Codex 配置 · ~/.codex/hooks.json") { copy("codex") }
      Text("重启 Codex 后用 /hooks 审核")
      Button("复制 Claude 配置 · ~/.claude/settings.json") { copy("claude") }
      Divider()
      Button("模拟 Codex 等待审批") {
        DistributedNotificationCenter.default().postNotificationName(
          IslandLive.event, object: "ai|codex|approval", userInfo: nil, deliverImmediately: true)
      }
      Text("仅提醒，请在原工具中操作")
    } label: {
      Text(status.isEmpty ? "AI 提醒" : status)
    }
    .fixedSize().controlSize(.small)
    .task(id: status) {
      guard !status.isEmpty else { return }
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
      status = ""
    }
  }
}
