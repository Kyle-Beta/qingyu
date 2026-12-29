import AppKit
import CryptoKit
import Darwin
import Foundation
import OSLog
import Security

enum InstalledUpdate {
  static let helperFlag = "--qingyu-install-update"
  static let readyFlag = "--qingyu-update-ready"
  // Preserve the archive entry name so installed older releases can still read future packages.
  static let bundleName = "轻屿.app"
  private static let installedBundleNames: Set<String> = [bundleName, "Islet.app"]
  static let identifier = "local.kyle.DropIsland"
  private static let log = Logger(subsystem: identifier, category: "Updater")
  private static let prefix = ".qingyu-update-"
  private static let maxArchive = 32 << 20
  private static let executables = [
    "Contents/MacOS/DropIsland", "Contents/Resources/island-run", "Contents/Resources/island-ai-hook",
  ]
  private static let installer = "Contents/Resources/install-latest.sh"
  private static let command = "Contents/Resources/update.command"
  static let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app", isDirectory: true)

  // Share the same nonblocking lock as update.command. A cancelled update
  // cannot leave a stale marker behind or require a writable app bundle.
  static func installerLock(in target: URL) throws -> FileHandle? {
    let script = target.appendingPathComponent(installer)
    let fd = open(script.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw Failure("内置安装脚本不可用。") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    if flock(fd, LOCK_EX | LOCK_NB) == 0 { return handle }
    if errno == EWOULDBLOCK { return nil }
    throw Failure("无法确认安装脚本是否正在运行。")
  }

  static func terminalUpdateRunning(in target: URL) -> Bool {
    do {
      guard let lock = try installerLock(in: target) else { return true }
      try lock.close()
    } catch { return false }
    return false
  }

  static func terminalCommand(current: URL) async throws -> URL {
    #if arch(arm64)
    let target = try targetURL(current)
    return try verifiedCommand(in: target)
    #else
    throw Failure("终端更新目前仅支持 Apple 芯片。")
    #endif
  }

  static func verifiedCommand(in target: URL) throws -> URL {
    _ = try signedCode(target)
    guard let lock = try installerLock(in: target) else { throw Failure("已有更新正在进行。") }
    defer { try? lock.close() }
    // Older native installers extracted resources as 0600. Only restore the
    // owner's execute bit on the two sealed regular files after verification.
    for name in [installer, command] {
      let file = target.appendingPathComponent(name)
      let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
      guard fd >= 0 else { throw Failure("找不到内置更新脚本，请重新安装。") }
      defer { close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1
      else { throw Failure("更新脚本不是独立的普通文件。") }
      if access(file.path, X_OK) != 0 {
        guard info.st_uid == getuid(), fchmod(fd, (info.st_mode & 0o777) | S_IXUSR) == 0,
              access(file.path, X_OK) == 0 else { throw Failure("无法执行更新脚本，请使用手动安装。") }
      }
    }
    return target.appendingPathComponent(command)
  }

  // A short, local label for builds that share a bundle version. It is never
  // sent to GitHub or used for validating an update or choosing its target.
  static func runningBuildID() async -> String? {
    var code: SecCode?
    var binary: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
      SecCodeCopyStaticCode(code, [], &binary) == errSecSuccess, let binary,
      SecCodeCopySigningInformation(binary, [], &info) == errSecSuccess,
      let values = info as? [String: Any],
      let hash = values[kSecCodeInfoUnique as String] as? Data, hash.count >= 6
    else { return nil }
    return hash.prefix(6).map { String(format: "%02x", $0) }.joined()
  }

  struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
  }

  struct Outcome {
    let message: String
    let savedArchive: URL?
    init(_ message: String, savedArchive: URL? = nil) {
      self.message = message
      self.savedArchive = savedArchive
    }
  }

  struct Prepared {
    let target: URL
    let stage: URL
    let version: String
    let metadata: ReleaseUpdates.VerifiedAsset?
    init(target: URL, stage: URL, version: String, metadata: ReleaseUpdates.VerifiedAsset? = nil) {
      self.target = target
      self.stage = stage
      self.version = version
      self.metadata = metadata
    }
    var archive: URL { stage.appendingPathComponent("update.zip") }
    var candidate: URL { stage.appendingPathComponent(bundleName) }
    var ready: URL { stage.appendingPathComponent("ready") }
    func discard() { try? FileManager.default.removeItem(at: stage) }
    func startHelper() throws {
      try InstalledUpdate.validate(stage: stage, beside: target)
      // The script is sealed inside the running signed application. The
      // internal entry only dispatches this prepared transaction to the same
      // native helper, preserving both Gatekeeper checks and restart rollback.
      try InstalledUpdate.verify(target: target, candidate: candidate, version: version)
      let script = target.appendingPathComponent(InstalledUpdate.installer)
      let resources = try script.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      guard resources.isRegularFile == true, resources.isSymbolicLink == false,
        script.resolvingSymlinksInPath().path == script.path
      else { throw Failure("内置安装脚本不可用。") }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/bash")
      process.arguments = InstalledUpdate.scriptArguments(script: script, pid: getpid(),
                                                         stage: stage, version: version)
      // No inherited shell startup hooks or caller-controlled PATH.
      process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                             "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                             "LC_ALL": "en_US.UTF-8"]
      process.standardInput = FileHandle.nullDevice
      try process.run()
    }
  }

  static func scriptArguments(script: URL, pid: pid_t, stage: URL, version: String) -> [String] {
    ["--noprofile", "--norc", script.path, "--prepared-update", String(pid), stage.path, version]
  }

  private final class DownloadRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
      completionHandler(request.url.map(InstalledUpdate.allowedDownload) == true ? request : nil)
    }
  }

  static func allowedDownload(_ url: URL) -> Bool {
    url.scheme == "https" && url.port == nil && url.user == nil && url.password == nil
      && ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(url.host ?? "")
  }

  static func downloadURL(version: String, releaseURL: URL) throws -> URL {
    guard ReleaseUpdates.Version(version)?.label == version,
      let tag = [version, "v" + version].first(where: {
        ReleaseUpdates.releases.appendingPathComponent("tag").appendingPathComponent($0) == releaseURL
      })
    else { throw Failure("更新链接无效。") }
    #if arch(arm64)
    let arch = "arm64"
    #else
    let arch = "x86_64"
    #endif
    let path = ReleaseUpdates.releases.appendingPathComponent("download").appendingPathComponent(tag)
      .appendingPathComponent("qingyu-\(version)-macOS-\(arch).zip")
    var url = URLComponents(url: path, resolvingAgainstBaseURL: false)!
    url.queryItems = [URLQueryItem(name: "download", value: "1")]
    return url.url!
  }

  static func prepare(version: String, releaseURL: URL, current: URL) async throws -> Prepared {
    let target = try targetURL(current)
    let asset = try downloadURL(version: version, releaseURL: releaseURL)
    #if arch(arm64)
    let architecture = "arm64"
    #else
    let architecture = "x86_64"
    #endif
    guard let metadata = await ReleaseUpdates.latestAsset(version: version, architecture: architecture),
      var canonical = URLComponents(url: asset, resolvingAgainstBaseURL: false)
    else { throw Failure("未能核实最新安装包的 SHA-256，请重新检查更新。") }
    canonical.query = nil
    guard canonical.url == metadata.url else {
      throw Failure("正式版本附件已变化，请重新检查更新。")
    }
    try Task.checkCancellation()
    let stage = target.deletingLastPathComponent().appendingPathComponent(prefix + UUID().uuidString)
    guard mkdir(stage.path, 0o700) == 0 else {
      throw Failure("应用所在文件夹不可写，请移到「应用程序」或手动安装。")
    }
    let item = Prepared(target: target, stage: stage, version: version, metadata: metadata)
    do {
      try await fetch(asset, into: item.archive, metadata: metadata)
      try await unpack(item.archive, into: stage, target: target, version: version)
      return item
    } catch {
      item.discard()
      throw error
    }
  }

  private static func targetURL(_ input: URL) throws -> URL {
    let target = input.standardizedFileURL
    guard target.isFileURL, installedBundleNames.contains(target.lastPathComponent),
      target.resolvingSymlinksInPath().path == target.path,
      ["/Applications", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        .contains(target.deletingLastPathComponent().path)
    else { throw Failure("请在「应用程序」文件夹中运行Islet，再试一次。") }
    return target
  }

  static func validate(stage: URL, beside target: URL) throws {
    let path = stage.standardizedFileURL
    var info = stat()
    guard path.deletingLastPathComponent().path == target.deletingLastPathComponent().path,
      path.lastPathComponent.hasPrefix(prefix),
      UUID(uuidString: String(path.lastPathComponent.dropFirst(prefix.count))) != nil,
      path.resolvingSymlinksInPath().path == path.path,
      lstat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
      info.st_uid == getuid(), info.st_mode & 0o777 == 0o700
    else { throw Failure("更新暂存目录无效。") }
  }

  struct ArchiveIntegrity {
    let expected: ReleaseUpdates.VerifiedAsset
    private var hash = SHA256()
    private var count = 0
    init(expected: ReleaseUpdates.VerifiedAsset) { self.expected = expected }
    mutating func append(_ data: Data) throws {
      guard data.count <= expected.size - count else { throw Failure("更新包大小与发布信息不符。") }
      count += data.count
      hash.update(data: data)
    }
    func finish() throws {
      guard count == expected.size else { throw Failure("更新包下载不完整。") }
      let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
      guard actual == expected.sha256 else { throw Failure("更新包 SHA-256 校验失败，已取消更新。") }
    }
  }

  static func fetch(_ url: URL, into archive: URL, metadata: ReleaseUpdates.VerifiedAsset) async throws {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 100
    config.httpShouldSetCookies = false
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.urlCredentialStorage = nil
    let session = URLSession(configuration: config, delegate: DownloadRedirect(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let (bytes, raw) = try await session.bytes(from: url)
    guard let response = raw as? HTTPURLResponse, response.statusCode == 200,
      let origin = response.url, allowedDownload(origin),
      response.expectedContentLength < 0 || response.expectedContentLength == metadata.size
    else { throw Failure("下载失败，请检查网络或使用 GitHub 发布页。") }
    guard FileManager.default.createFile(atPath: archive.path, contents: nil,
                                        attributes: [.posixPermissions: 0o600])
    else { throw Failure("无法写入更新包。") }
    let file = try FileHandle(forWritingTo: archive)
    defer { try? file.close() }
    var filled = 0
    var integrity = ArchiveIntegrity(expected: metadata)
    var buffer = Data()
    buffer.reserveCapacity(64 << 10)
    for try await byte in bytes {
      filled += 1
      guard filled <= metadata.size, filled <= maxArchive else { throw Failure("更新包超出大小限制。") }
      buffer.append(byte)
      if buffer.count == 64 << 10 {
        try integrity.append(buffer)
        try file.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
      }
    }
    try integrity.append(buffer)
    try file.write(contentsOf: buffer)
    try integrity.finish()
    guard filled > 0, response.expectedContentLength < 0 || response.expectedContentLength == filled
    else { throw Failure("更新包下载不完整。") }
  }

  static func unpack(_ archive: URL, into stage: URL, target: URL, version: String) async throws {
    let listing = try await ArchiveTool.list(archive, password: nil)
    // A release contains exactly one bundle, with bounded extraction.
    guard listing.count <= 512, listing.reduce(Int64(0), { $0 + $1.size }) <= 64 << 20,
      listing.allSatisfy({ $0.path == bundleName || $0.path.hasPrefix(bundleName + "/") })
    else { throw Failure("更新包结构不符合预期。") }
    let extraction = stage.appendingPathComponent("extract")
    try FileManager.default.createDirectory(at: extraction, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    _ = try await ArchiveTool.extract(archive, into: extraction, selected: nil, password: nil,
                                      expected: listing) { _ in }
    let candidate = stage.appendingPathComponent(bundleName)
    try FileManager.default.moveItem(at: extraction.appendingPathComponent(bundleName), to: candidate)
    // Releases predating the terminal entry did not include both resources.
    let scripts = [installer, command].filter { name in
      listing.contains { $0.path == bundleName + "/" + name }
    }
    for name in executables + scripts {
      let file = candidate.appendingPathComponent(name)
      guard chmod(file.path, 0o755) == 0 else { throw Failure("更新包缺少可执行文件。") }
    }
    try verify(target: target, candidate: candidate, version: version)
  }

  private static func manifest(_ bundle: URL) throws -> (ReleaseUpdates.Version, UInt64) {
    let info = bundle.appendingPathComponent("Contents/Info.plist")
    let data = try Data(contentsOf: info)
    guard let p = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
      p["CFBundleIdentifier"] as? String == identifier,
      p["CFBundleExecutable"] as? String == "DropIsland",
      let name = p["CFBundleShortVersionString"] as? String,
      let version = ReleaseUpdates.Version(name), version.label == name,
      let build = p["CFBundleVersion"] as? String, let number = UInt64(build), number > 0,
      String(number) == build
    else { throw Failure("应用标识或版本不正确。") }
    return (version, number)
  }

  private static func signedCode(_ path: URL) throws -> (SecStaticCode, SecRequirement) {
    let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
    var code: SecStaticCode?
    var designated: SecRequirement?
    var anchor: SecRequirement?
    guard SecRequirementCreateWithString(
        "identifier \"local.kyle.DropIsland\" and anchor apple generic and certificate leaf[subject.OU] = \"52VML775QX\"" as CFString, [], &anchor
      ) == errSecSuccess, let anchor,
      SecStaticCodeCreateWithPath(path as CFURL, [], &code) == errSecSuccess, let code,
      SecStaticCodeCheckValidity(code, flags, anchor) == errSecSuccess,
      SecCodeCopyDesignatedRequirement(code, [], &designated) == errSecSuccess, let designated
    else { throw Failure("代码签名验证失败。原版本保持不变。") }
    return (code, designated)
  }

  static func verify(target: URL, candidate: URL, version: String) throws {
    let (installed, installedBuild) = try manifest(target)
    let (next, nextBuild) = try manifest(candidate)
    guard next.label == version, installed < next, nextBuild > installedBuild
    else { throw Failure("更新版本或构建号不匹配，已取消替换。") }
    let (oldCode, oldRule) = try signedCode(target)
    let (newCode, newRule) = try signedCode(candidate)
    let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
    guard SecStaticCodeCheckValidity(newCode, flags, oldRule) == errSecSuccess,
      SecStaticCodeCheckValidity(oldCode, flags, newRule) == errSecSuccess
    else { throw Failure("新旧签名不同，已取消替换。") }
  }

  // Gatekeeper can translocate a downloaded app or deny its launch. Check
  // trust *before* exiting or swapping the running app. A Development
  // certificate is for testing, not unattended distribution.
  static func hasDistributionSignature(_ candidate: URL) -> Bool {
    let rule = """
      identifier "local.kyle.DropIsland" and anchor apple generic and certificate leaf[subject.OU] = "52VML775QX" and certificate leaf[subject.CN] = "Developer ID Application:"*
      """
    var requirement: SecRequirement?
    var code: SecStaticCode?
    let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
    return SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess
      && SecStaticCodeCreateWithPath(candidate as CFURL, [], &code) == errSecSuccess
      && requirement.flatMap { req in code.map { SecStaticCodeCheckValidity($0, flags, req) == errSecSuccess } } == true
  }

  static func assessmentAccepted(distribution: Bool, status: Int32, output: String) -> Bool {
    // Fail closed if assessment fails, is unavailable, or does not report
    // Apple's notarized distribution source. Do not change security settings.
    distribution && status == 0
      && output.split(whereSeparator: \.isNewline).contains { $0 == "source=Notarized Developer ID" }
  }

  static func automaticRestartAllowed(_ candidate: URL) async -> Bool {
    await Task.detached(priority: .utility) {
      guard hasDistributionSignature(candidate) else { return false }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/sbin/spctl")
      process.arguments = ["--assess", "--type", "execute", "--verbose=2", candidate.path]
      process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
      let pipe = Pipe()
      process.standardOutput = pipe
      process.standardError = pipe
      process.standardInput = FileHandle.nullDevice
      do { try process.run() } catch { return false }
      try? pipe.fileHandleForWriting.close()
      // A network-dependent system assessment must not block the app forever.
      for _ in 0..<60 {
        if !process.isRunning {
          let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
          let output = String(data: data, encoding: .utf8) ?? ""
          return assessmentAccepted(distribution: true, status: process.terminationStatus, output: output)
        }
        try? await Task.sleep(for: .milliseconds(250))
      }
      if process.isRunning { process.terminate() }
      return false
    }.value
  }

  // Preserve the original verified ZIP, including any provenance attributes.
  // Never open it or install it automatically: the user completes the normal
  // Finder and macOS security steps. Existing downloads are never replaced.
  private static func quarantineData(_ url: URL) throws -> Data? {
    let name = "com.apple.quarantine"
    let count = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
    if count < 0 && errno == ENOATTR { return nil }
    guard count >= 0, count <= 4096 else { throw Failure("无法确认安装包的隔离标记。") }
    var bytes = Data(count: count)
    let read = bytes.withUnsafeMutableBytes {
      getxattr(url.path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
    }
    guard read == count else { throw Failure("无法确认安装包的隔离标记。") }
    return bytes
  }

  static func saveManualArchive(_ prepared: Prepared, in directory: URL) throws -> URL {
    try validate(stage: prepared.stage, beside: prepared.target)
    guard let metadata = prepared.metadata,
      (try? prepared.archive.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]))
        .map({ $0.isRegularFile == true && $0.isSymbolicLink == false }) == true
    else { throw Failure("缺少已验证的安装包。") }
    var integrity = ArchiveIntegrity(expected: metadata)
    let file = try FileHandle(forReadingFrom: prepared.archive)
    defer { try? file.close() }
    while let data = try file.read(upToCount: 64 << 10), !data.isEmpty { try integrity.append(data) }
    try integrity.finish()
    let name = metadata.url.lastPathComponent
    let base = directory.appendingPathComponent(name)
    let destination: URL
    if FileManager.default.fileExists(atPath: base.path) {
      destination = directory.appendingPathComponent("qingyu-\(prepared.version)-\(UUID().uuidString.prefix(8)).zip")
    } else { destination = base }
    let provenance = try quarantineData(prepared.archive)
    try FileManager.default.copyItem(at: prepared.archive, to: destination)
    do {
      // A copy can cross filesystems. Never deliver a downloaded artifact
      // if an existing quarantine attribute was lost in the process.
      if let provenance, try quarantineData(destination) != provenance {
        throw Failure("无法保留安装包的隔离标记。")
      }
      var copied = ArchiveIntegrity(expected: metadata)
      let copyFile = try FileHandle(forReadingFrom: destination)
      defer { try? copyFile.close() }
      while let data = try copyFile.read(upToCount: 64 << 10), !data.isEmpty { try copied.append(data) }
      try copied.finish()
    } catch {
      // Delete only the newly created, unverified copy.
      try? FileManager.default.removeItem(at: destination)
      throw error
    }
    return destination
  }

  static func swap(_ a: URL, _ b: URL) -> Bool {
    renameatx_np(AT_FDCWD, a.path, AT_FDCWD, b.path, UInt32(RENAME_SWAP)) == 0
  }

  @MainActor
  static func runHelper(pid: pid_t, stage: URL, version: String, current: URL) async {
    guard pid > 1, pid == getppid() || getppid() == 1,
      let target = try? targetURL(current), (try? validate(stage: stage, beside: target)) != nil
    else { return }
    let prepared = Prepared(target: target, stage: stage, version: version)
    // Do not replace a running app, including after a cancelled quit.
    for _ in 0..<120 {
      if kill(pid, 0) != 0 && errno == ESRCH { break }
      try? await Task.sleep(for: .milliseconds(250))
    }
    guard kill(pid, 0) != 0 && errno == ESRCH else { prepared.discard(); return }
    guard await automaticRestartAllowed(prepared.candidate) else {
      prepared.discard()
      if !targetIsRunning(target) { await restoreLaunch(target) }
      showFailure("macOS 未确认新版适合自动安装，原版本保持不变。请在设置中正常下载安装。")
      return
    }
    // Recheck after the asynchronous assessment, immediately before the swap.
    guard !targetIsRunning(target) else {
      prepared.discard()
      showFailure("已有一个Islet窗口重新打开，已取消替换。")
      return
    }
    var launchProblem: String?
    switch await transact(prepared, checkLaunch: {
      await launchAndCheck(prepared) { launchProblem = $0 }
    }) {
    case .installed:
      log.info("Update completed: \(version, privacy: .public)")
    case .untouched:
      await restoreLaunch(target)
      showFailure("更新未能替换应用，已保留原版本。")
    case .restored:
      await restoreLaunch(target)
      showFailure("新版未成功启动，已恢复原版本。" + (launchProblem.map { "\n" + $0 } ?? ""))
    case .retainedBackup:
      showFailure("没有完成重启。原版本保留在：\n\(prepared.candidate.path)"
        + (launchProblem.map { "\n" + $0 } ?? ""))
    }
  }

  enum LaunchHealth { case ready, stopped, stillRunning }
  enum Installation: Equatable { case installed, untouched, restored, retainedBackup }

  @MainActor
  static func transact(_ update: Prepared, checkLaunch: () async -> LaunchHealth) async -> Installation {
    guard (try? verify(target: update.target, candidate: update.candidate, version: update.version)) != nil,
      swap(update.target, update.candidate)
    else {
      update.discard()
      return .untouched
    }
    switch await checkLaunch() {
    case .ready:
      update.discard()
      return .installed
    case .stopped:
      if swap(update.target, update.candidate) {
        update.discard()
        return .restored
      }
      return .retainedBackup
    case .stillRunning:
      return .retainedBackup
    }
  }

  #if UPDATE_QA
  @MainActor
  static func testLaunch(_ update: Prepared) async -> LaunchHealth {
    await launchAndCheck(update)
  }
  #endif

  // Do not expose filenames, arbitrary localized error messages, or user data
  // in persistent diagnostics. NSError domain and code are sufficient to
  // distinguish LaunchServices, permission and process failures.
  static func errorCode(_ error: Error) -> String {
    let ns = error as NSError
    let base = "\(ns.domain) (\(ns.code))"
    if let inner = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
      return base + " / \(inner.domain) (\(inner.code))"
    }
    return base
  }

  @MainActor
  private static func targetIsRunning(_ target: URL) -> Bool {
    NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains {
      $0.processIdentifier != getpid() && !$0.isTerminated
        && $0.bundleURL?.standardizedFileURL.path == target.standardizedFileURL.path
    }
  }

  @MainActor
  private static func restoreLaunch(_ target: URL) async {
    do { _ = try await launch(target) }
    catch { log.error("Old version relaunch failed: \(errorCode(error), privacy: .public)") }
  }

  @MainActor
  private static func launchAndCheck(_ prepared: Prepared,
    onProblem: (String) -> Void = { _ in }
  ) async -> LaunchHealth {
    func problem(_ message: String) {
      log.error("Update \(prepared.version, privacy: .public): \(message, privacy: .public)")
      onProblem(message)
    }
    let launched: NSRunningApplication
    do {
      launched = try await launch(prepared.target, arguments: [readyFlag, prepared.stage.path])
    } catch {
      problem("系统启动失败：\(errorCode(error))")
      return targetIsRunning(prepared.target) ? .stillRunning : .stopped
    }
    // Never mistake this helper or a different installation for the new app.
    // A concurrent process must not be terminated or have its bundle replaced.
    guard launched.processIdentifier != getpid(),
      launched.bundleURL?.standardizedFileURL.path == prepared.target.standardizedFileURL.path
    else {
      let isolated = launched.bundleURL?.pathComponents.contains("AppTranslocation") == true
      problem(isolated ? "macOS 将新版隔离启动；请按系统提示正常安装。"
                       : "系统返回的进程并非目标新版。")
      if launched.processIdentifier != getpid() && !launched.isTerminated { return .stillRunning }
      return targetIsRunning(prepared.target) ? .stillRunning : .stopped
    }
    log.info("Launched update PID \(launched.processIdentifier, privacy: .public)")
    // Allow initial restoration and wait for this specific app's acknowledgement.
    for _ in 0..<100 {
      if launched.isTerminated {
        problem("新版进程在启动确认前退出。")
        return targetIsRunning(prepared.target) ? .stillRunning : .stopped
      }
      if let data = try? Data(contentsOf: prepared.ready),
         launchAcknowledgementMatches(data, pid: launched.processIdentifier, version: prepared.version) {
        try? await Task.sleep(for: .seconds(1))
        if !launched.isTerminated { return .ready }
        problem("新版进程在启动确认后退出。")
        return targetIsRunning(prepared.target) ? .stillRunning : .stopped
      }
      try? await Task.sleep(for: .milliseconds(200))
    }
    problem("等待新版启动确认超时（20 秒）。")
    if !launched.isTerminated {
      _ = launched.terminate()
      for _ in 0..<40 {
        if launched.isTerminated { break }
        try? await Task.sleep(for: .milliseconds(250))
      }
    }
    return launched.isTerminated && !targetIsRunning(prepared.target) ? .stopped : .stillRunning
  }

  static func launchAcknowledgement(pid: pid_t, version: String) -> Data {
    Data("\(pid)\n\(version)".utf8)
  }

  static func launchAcknowledgementMatches(_ data: Data, pid: pid_t, version: String) -> Bool {
    data == launchAcknowledgement(pid: pid, version: version)
  }

  @MainActor
  private static func launch(_ url: URL, arguments: [String] = []) async throws -> NSRunningApplication {
    let config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = true
    config.arguments = arguments
    return try await NSWorkspace.shared.openApplication(at: url, configuration: config)
  }

  @MainActor
  private static func showFailure(_ message: String) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Islet更新未完成"
    alert.informativeText = message
    alert.addButton(withTitle: "好")
    app.activate(ignoringOtherApps: true)
    alert.runModal()
  }

  static func acknowledgeLaunch(_ args: [String], current: URL) {
    guard args.count == 3, args[1] == readyFlag,
      let target = try? targetURL(current)
    else { return }
    let stage = URL(fileURLWithPath: args[2])
    guard (try? validate(stage: stage, beside: target)) != nil,
      let (version, _) = try? manifest(target) else { return }
    let marker = stage.appendingPathComponent("ready")
    do {
      try launchAcknowledgement(pid: getpid(), version: version.label).write(to: marker, options: .withoutOverwriting)
    } catch { log.error("Could not acknowledge launch: \(errorCode(error), privacy: .public)") }
  }
}
