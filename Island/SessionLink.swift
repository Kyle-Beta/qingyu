import AppKit
import CryptoKit

/// The hook helper extracts a short local correlation key, never the prompt or tool arguments.
struct SessionLink: Equatable {
  let pid: pid_t
  let tty: String
  var app: NSRunningApplication? {
    guard pid > 1, let app = NSRunningApplication(processIdentifier: pid),
      app.activationPolicy == .regular, app.bundleIdentifier != "local.kyle.DropIsland"
    else { return nil }
    return app
  }
  var isTab: Bool {
    !tty.isEmpty
      && ["com.apple.Terminal", "com.googlecode.iterm2"].contains(app?.bundleIdentifier ?? "")
  }
  var title: String { isTab ? "定位标签" : "打开" + (app?.localizedName ?? "应用") }

  static func ancestor(of pid: pid_t) -> Self {
    var cursor = pid
    var tty = ""
    for _ in 0..<20 where cursor > 1 {
      var info = proc_bsdinfo()
      let size = Int32(MemoryLayout<proc_bsdinfo>.size)
      guard proc_pidinfo(cursor, PROC_PIDTBSDINFO, 0, &info, size) == size else { break }
      if tty.isEmpty, info.e_tdev != UInt32.max,
        let name = devname(dev_t(bitPattern: info.e_tdev), S_IFCHR)
      {
        let device = String(cString: name)
        if validTTY(device) { tty = device }
      }
      let candidate = Self(pid: cursor, tty: tty)
      if candidate.app != nil { return candidate }
      cursor = Int32(info.pbi_ppid)
    }
    return Self(pid: 0, tty: tty)
  }

  static func validTTY(_ s: String) -> Bool {
    s.hasPrefix("ttys") && (5...10).contains(s.count)
      && s.dropFirst(4).allSatisfy { $0.isASCII && $0.isNumber }
  }

  static func event(_ raw: String, data: Data, parent: pid_t) -> String {
    guard let base = IslandAI(payload: raw) else { return raw }
    struct Header: Decodable { let session_id: String }
    let session = (try? JSONDecoder().decode(Header.self, from: data))?.session_id
    let origin = ancestor(of: parent)
    let id =
      (session?.isEmpty == false ? session : nil) ?? (origin.tty.isEmpty ? "local" : origin.tty)
    let key = SHA256.hash(data: Data((base.source + id).utf8)).prefix(8).map {
      String(format: "%02x", $0)
    }.joined()
    return raw + "|\(key)|\(origin.pid)|\(origin.tty)"
  }

  /// Only a validated tty identifier is used in these fixed Apple events.
  @MainActor func open() -> String? {
    guard let app else { return "来源应用已退出" }
    if isTab && Self.validTTY(tty) {
      let script: String
      if app.bundleIdentifier == "com.apple.Terminal" {
        script = """
          tell application "Terminal"
            repeat with w in windows
              repeat with t in tabs of w
                if tty of t is "/dev/\(tty)" then
                  set selected tab of w to t
                  set index of w to 1
                  activate
                  return true
                end if
              end repeat
            end repeat
            return false
          end tell
          """
      } else {
        script = """
          tell application id "com.googlecode.iterm2"
            repeat with w in windows
              repeat with t in tabs of w
                repeat with s in sessions of t
                  if tty of s is "/dev/\(tty)" then
                    select w
                    select t
                    select s
                    activate
                    return true
                  end if
                end repeat
              end repeat
            end repeat
            return false
          end tell
          """
      }
      var error: NSDictionary?
      if NSAppleScript(source: script)?.executeAndReturnError(&error).booleanValue == true {
        return nil
      }
      app.activate(options: [])
      return "未定位到标签，已尝试打开来源应用"
    }
    return app.activate(options: []) ? nil : "未能激活来源应用"
  }
}
