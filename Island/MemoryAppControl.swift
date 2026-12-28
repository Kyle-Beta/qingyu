import AppKit
import Darwin

/// Local, explicit AppKit requests only. A snapshot is not authorization to
/// close any process with the same PID later; revalidate the exact app instance.
enum MemoryAppControl {
  struct Target: Equatable, Sendable {
    let pid: pid_t
    let bundleID: String
    let bundlePath: String
    let launchedAt: Date
    let name: String

    func matches(_ other: Target) -> Bool {
      pid == other.pid && bundleID == other.bundleID &&
        bundlePath == other.bundlePath && launchedAt == other.launchedAt
    }
  }

  enum Mode { case normal, forceConfirmed }
  enum Result: Equatable {
    case exited, requested, unavailable, refused

    func text(name: String, mode: Mode) -> String {
      switch self {
      case .exited: return "\(name) 已退出。"
      case .requested:
        return mode == .normal
          ? "已请求退出 \(name)，请查看该应用是否需要保存或确认。"
          : "已请求强制退出 \(name)，等待系统完成。"
      case .unavailable: return "\(name) 已退出、重新启动或不可操作。请刷新列表后重试。"
      case .refused: return "系统未接受 \(name) 的退出请求。"
      }
    }
  }

  static func eligible(pid: pid_t, ownPID: pid_t, owner: uid_t?, user: uid_t,
                       regular: Bool, bundleID: String, bundlePath: String, home: String) -> Bool {
    guard pid > 1, pid != ownPID, owner == user, user != 0, regular,
      !bundleID.isEmpty, !["local.kyle.DropIsland", "com.apple.finder", "com.apple.dock",
        "com.apple.loginwindow", "com.apple.systempreferences", "com.apple.SecurityAgent"].contains(bundleID),
      MemorySampler.mainBundle(URL(fileURLWithPath: bundlePath)),
      bundlePath.hasPrefix("/Applications/") || bundlePath.hasPrefix(home + "/Applications/")
    else { return false }
    return true
  }

  private static func owner(of pid: pid_t) -> uid_t? {
    var info = proc_bsdinfo()
    let bytes = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, bytes) == bytes,
      info.pbi_uid == info.pbi_ruid else { return nil }
    return info.pbi_uid
  }

  static func target(_ app: NSRunningApplication, name: String) -> Target? {
    guard !app.isTerminated, let bundleID = app.bundleIdentifier,
      let path = app.bundleURL?.standardizedFileURL.resolvingSymlinksInPath().path,
      let launchedAt = app.launchDate else { return nil }
    let pid = app.processIdentifier
    let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
      .resolvingSymlinksInPath().path
    guard eligible(pid: pid, ownPID: getpid(), owner: owner(of: pid), user: getuid(),
      regular: app.activationPolicy == .regular, bundleID: bundleID, bundlePath: path, home: home),
      !app.isTerminated, app.processIdentifier == pid else { return nil }
    return Target(pid: pid, bundleID: bundleID, bundlePath: path, launchedAt: launchedAt, name: name)
  }

  @MainActor
  static func request(_ target: Target, mode: Mode) async -> Result {
    guard let app = NSRunningApplication(processIdentifier: target.pid),
      let current = Self.target(app, name: target.name), target.matches(current)
    else { return .unavailable }
    // No process-wide shell command, sudo, raw PID signal, or automatic force.
    // NSRunningApplication represents the particular application instance.
    let accepted = mode == .normal ? app.terminate() : app.forceTerminate()
    if !accepted { return app.isTerminated ? .exited : .refused }
    for _ in 0..<20 {
      if app.isTerminated { return .exited }
      do { try await Task.sleep(for: .milliseconds(200)) }
      catch { return .requested }
    }
    return app.isTerminated ? .exited : .requested
  }
}
