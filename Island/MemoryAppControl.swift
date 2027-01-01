import AppKit
import Darwin

/// A row represents a particular running instance. Neither the row index nor
/// the process ID alone can identify it after a refresh or a relaunch.
enum MemoryAppControl {
  struct Target: Equatable, Sendable {
    let app: NSRunningApplication
    let pid: pid_t
    let bundleID: String
    let bundlePath: String
    let launchedAt: Date
    let name: String
  }

  enum Mode { case normal, forceConfirmed }
  enum Result: Equatable {
    case exited, requested, unavailable, refused

    func text(name: String, mode: Mode) -> String {
      switch self {
      case .exited: return "「\(name)」已退出"
      case .requested:
        return mode == .normal
          ? "「\(name)」仍在运行，请查看是否需要保存或确认退出。"
          : "已请求强制退出「\(name)」，尚未确认退出。"
      case .unavailable: return "「\(name)」已退出或状态已变，请重新选择。"
      case .refused: return "系统未接受「\(name)」的退出请求。"
      }
    }
  }

  static func eligible(pid: pid_t, ownPID: pid_t, owner: uid_t?, user: uid_t,
                       regular: Bool, bundleID: String, bundlePath: String, home: String) -> Bool {
    guard pid > 1, pid != ownPID, user != 0, owner == user, regular,
          !bundleID.isEmpty, !["local.kyle.dropisland", "com.apple.finder", "com.apple.dock",
            "com.apple.loginwindow", "com.apple.systempreferences", "com.apple.securityagent",
            "com.apple.systemuiserver", "com.apple.controlcenter"].contains(bundleID.lowercased()),
          MemorySampler.mainBundle(URL(fileURLWithPath: bundlePath)) else { return false }
    return bundlePath.hasPrefix("/Applications/") || bundlePath.hasPrefix(home + "/Applications/")
      || bundlePath.hasPrefix("/System/Applications/")
  }

  static func owner(of pid: pid_t) -> uid_t? {
    var info = proc_bsdinfo()
    let bytes = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, bytes) == bytes,
      info.pbi_uid == info.pbi_ruid else { return nil }
    return info.pbi_uid
  }

  static func target(_ app: NSRunningApplication, name: String,
                     ownerOf: (pid_t) -> uid_t? = owner(of:)) -> Target? {
    let pid = app.processIdentifier
    guard pid > 1, pid != getpid(), !app.isTerminated, app.activationPolicy == .regular,
      let bundleID = app.bundleIdentifier, let url = app.bundleURL, url.isFileURL,
      let launchedAt = app.launchDate else { return nil }
    let path = url.standardizedFileURL.resolvingSymlinksInPath().path
    let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
      .resolvingSymlinksInPath().path
    guard eligible(pid: pid, ownPID: getpid(), owner: ownerOf(pid), user: getuid(),
      regular: app.activationPolicy == .regular, bundleID: bundleID, bundlePath: path, home: home),
      !app.isTerminated, app.processIdentifier == pid else { return nil }
    return Target(app: app, pid: pid, bundleID: bundleID, bundlePath: path, launchedAt: launchedAt, name: name)
  }

  // Dispatch separately from polling so a save dialog in one app cannot
  // delay or escalate another app's normal quit.
  @MainActor
  static func begin(_ target: Target, mode: Mode,
                    resolve: (pid_t) -> NSRunningApplication?, ownerOf: (pid_t) -> uid_t?) -> Result {
    guard !Task.isCancelled, !target.app.isTerminated,
      let app = resolve(target.pid), app == target.app,
      Self.target(app, name: target.name, ownerOf: ownerOf) == target,
      !Task.isCancelled else { return .unavailable }
    // AppKit's return value indicates whether the request was accepted.
    // Never escalate automatically, even if a save dialog is still open.
    let accepted = mode == .normal ? app.terminate() : app.forceTerminate()
    if app.isTerminated { return .exited }
    return accepted ? .requested : .refused
  }

  @MainActor
  static func request(_ target: Target, mode: Mode,
                      resolve: (pid_t) -> NSRunningApplication? = NSRunningApplication.init(processIdentifier:),
                      ownerOf: (pid_t) -> uid_t? = owner(of:)) async -> Result {
    let result = begin(target, mode: mode, resolve: resolve, ownerOf: ownerOf)
    guard result == .requested else { return result }
    for _ in 0..<20 {
      if target.app.isTerminated { return .exited }
      do { try await Task.sleep(for: .milliseconds(200)) }
      catch { return .requested }
    }
    return target.app.isTerminated ? .exited : .requested
  }
}
