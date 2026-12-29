import Foundation
import Darwin
import CryptoKit

@main
struct InstalledUpdateTests {
  @MainActor
  static func main() async throws {
    // /var and /tmp are system links. Test the same no-link path contract
    // as a real installation without relaxing O_NOFOLLOW_ANY.
    func physicalDirectory(_ url: URL) -> URL {
      let path = realpath(url.path, nil)!
      defer { free(path) }
      return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }
    let build = await InstalledUpdate.runningBuildID()
    #if arch(arm64)
    precondition(build != nil, "The signed test executable should have a build ID")
    #endif
    if let build {
      let repeated = await InstalledUpdate.runningBuildID()
      precondition(build == repeated && build.count == 12 && build.allSatisfy(\.isHexDigit))
    }
    let page = ReleaseUpdates.releases.appendingPathComponent("tag/v2.10.6")
    let url = try InstalledUpdate.downloadURL(version: "2.10.6", releaseURL: page)
    precondition(url.path.contains("/download/v2.10.6/qingyu-2.10.6-macOS-"))
    precondition(InstalledUpdate.allowedDownload(url))
    precondition(!InstalledUpdate.allowedDownload(URL(string: "https://github.com.attacker.example/")!))
    precondition(!InstalledUpdate.allowedDownload(URL(string: "http://github.com/")!))
    precondition((try? InstalledUpdate.downloadURL(version: "2.10.6",
      releaseURL: URL(string: "https://example.com/tag/v2.10.6")!)) == nil)

    // Exercise the actual system Bash entrypoint with a disposable fixture.
    // It has no real application identity and only reports its argument list.
    do {
      let fm = FileManager.default
      let root = fm.temporaryDirectory.appendingPathComponent("Islet script QA " + UUID().uuidString)
      defer { try? fm.removeItem(at: root) }
      let bundle = root.appendingPathComponent("Islet.app")
      let resources = bundle.appendingPathComponent("Contents/Resources")
      let executable = bundle.appendingPathComponent("Contents/MacOS/DropIsland")
      let stage = root.appendingPathComponent(".qingyu-update-" + UUID().uuidString)
      try fm.createDirectory(at: resources, withIntermediateDirectories: true)
      try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
      try fm.createDirectory(at: stage, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      let script = resources.appendingPathComponent("install-latest.sh")
      try fm.copyItem(at: URL(fileURLWithPath: fm.currentDirectoryPath)
        .appendingPathComponent("install-latest.sh"), to: script)
      try Data("#!/bin/bash\nprintf '%s\\n' \"$@\"\n".utf8).write(to: executable)
      precondition(chmod(executable.path, 0o700) == 0)
      func run(_ args: [String]) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = args
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "en_US.UTF-8"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return (process.terminationStatus,
                String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
      }
      let arguments = InstalledUpdate.scriptArguments(script: script, pid: getpid(), stage: stage,
                                                       version: "3.1.1")
      let valid = try run(arguments)
      precondition(valid.0 == 0 && valid.1.split(separator: "\n").map(String.init) ==
        [InstalledUpdate.helperFlag, String(getpid()), stage.path, "3.1.1"])
      let invalidParent = try run(InstalledUpdate.scriptArguments(script: script, pid: 1, stage: stage,
                                                       version: "3.1.1"))
      precondition(invalidParent.0 != 0 && invalidParent.1.isEmpty)
      let invalidStage = try run(InstalledUpdate.scriptArguments(script: script, pid: getpid(),
                                                           stage: root, version: "3.1.1"))
      precondition(invalidStage.0 != 0 && invalidStage.1.isEmpty)
      let invalidVersion = try run(InstalledUpdate.scriptArguments(script: script, pid: getpid(),
                                                             stage: stage, version: "not-a-version"))
      precondition(invalidVersion.0 != 0 && invalidVersion.1.isEmpty)
      let extraArgument = try run(arguments + ["unexpected"])
      precondition(extraArgument.0 != 0 && extraArgument.1.isEmpty)
      print("PASS · bundled script passes exact parent, stage and version to native helper; rejects malformed input")

      let local = physicalDirectory(bundle)
      let lock = try InstalledUpdate.installerLock(in: local)
      precondition(lock != nil && InstalledUpdate.terminalUpdateRunning(in: local))
      try lock?.close()
      precondition(!InstalledUpdate.terminalUpdateRunning(in: local))
      let unsafe = try? await InstalledUpdate.terminalCommand(current: local)
      precondition(unsafe == nil && (try? InstalledUpdate.verifiedCommand(in: local)) == nil)
      try fm.removeItem(at: script)
      try fm.createSymbolicLink(at: script, withDestinationURL: executable)
      precondition((try? InstalledUpdate.installerLock(in: local)) == nil)
      print("PASS · terminal updater rejects unsigned copies, non-install locations and linked scripts, and shares the installer lock")
    }

    let acknowledgement = InstalledUpdate.launchAcknowledgement(pid: 42, version: "3.0.7")
    precondition(InstalledUpdate.launchAcknowledgementMatches(acknowledgement, pid: 42, version: "3.0.7"))
    precondition(!InstalledUpdate.launchAcknowledgementMatches(acknowledgement, pid: 43, version: "3.0.7"))
    precondition(!InstalledUpdate.launchAcknowledgementMatches(acknowledgement, pid: 42, version: "3.0.6"))
    precondition(!InstalledUpdate.launchAcknowledgementMatches(Data(), pid: 42, version: "3.0.7"))
    let wrapped = NSError(domain: "NSWorkspaceErrorDomain", code: 12, userInfo: [
      NSUnderlyingErrorKey: NSError(domain: "NSOSStatusErrorDomain", code: -600,
        userInfo: [NSLocalizedDescriptionKey: "private path"])
    ])
    precondition(InstalledUpdate.errorCode(wrapped) == "NSWorkspaceErrorDomain (12) / NSOSStatusErrorDomain (-600)")
    print("PASS · update launch acknowledgement is bound to version and PID; errors retain only domain and code")

    let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let expected = ReleaseUpdates.VerifiedAsset(size: 3, sha256: digest, url: url)
    var good = InstalledUpdate.ArchiveIntegrity(expected: expected)
    try good.append(Data("a".utf8))
    try good.append(Data("bc".utf8))
    try good.finish()
    var truncated = InstalledUpdate.ArchiveIntegrity(expected: expected)
    try truncated.append(Data("ab".utf8))
    precondition((try? truncated.finish()) == nil)
    var tampered = InstalledUpdate.ArchiveIntegrity(expected: expected)
    try tampered.append(Data("abd".utf8))
    precondition((try? tampered.finish()) == nil)
    var oversized = InstalledUpdate.ArchiveIntegrity(expected: expected)
    precondition((try? oversized.append(Data("abcd".utf8))) == nil)
    print("PASS · streaming SHA-256 rejects corrupted, truncated and oversized archive before extraction")
    let approved = "candidate.app: accepted\nsource=Notarized Developer ID\n"
    precondition(InstalledUpdate.assessmentAccepted(distribution: true, status: 0, output: approved))
    precondition(!InstalledUpdate.assessmentAccepted(distribution: false, status: 0, output: approved))
    precondition(!InstalledUpdate.assessmentAccepted(distribution: true, status: 3, output: approved))
    precondition(!InstalledUpdate.assessmentAccepted(distribution: true, status: 0,
      output: "candidate.app: accepted\nsource=Developer ID\n"))
    precondition(!InstalledUpdate.assessmentAccepted(distribution: true, status: 0, output: ""))
    print("PASS · automatic restart requires Developer ID and successful notarized Gatekeeper assessment")

    // Manual delivery rechecks the exact original ZIP, preserves quarantine,
    // avoids collisions and never replaces the running or prior installed app.
    do {
      let fm = FileManager.default
      let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try fm.createDirectory(at: folder, withIntermediateDirectories: false)
      defer { try? fm.removeItem(at: folder) }
      let target = folder.appendingPathComponent("Islet.app")
      try fm.createDirectory(at: target, withIntermediateDirectories: false)
      let protected = target.appendingPathComponent("untouched")
      try Data("old app".utf8).write(to: protected)
      let downloads = folder.appendingPathComponent("Downloads")
      try fm.createDirectory(at: downloads, withIntermediateDirectories: false)
      let existing = downloads.appendingPathComponent(expected.url.lastPathComponent)
      try Data("existing download".utf8).write(to: existing)
      let stage = folder.appendingPathComponent(".qingyu-update-" + UUID().uuidString)
      try fm.createDirectory(at: stage, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      let item = InstalledUpdate.Prepared(target: target, stage: stage, version: "2.10.6", metadata: expected)
      try Data("bad".utf8).write(to: item.archive)
      precondition((try? InstalledUpdate.saveManualArchive(item, in: downloads)) == nil)
      try Data("abc".utf8).write(to: item.archive)
      let quarantine = Data("0081;00000000;IsletTest;".utf8)
      let marked = quarantine.withUnsafeBytes {
        setxattr(item.archive.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
      }
      precondition(marked == 0)
      let output = try InstalledUpdate.saveManualArchive(item, in: downloads)
      let bytes = try Data(contentsOf: output)
      let retained = try Data(contentsOf: existing)
      let untouched = try Data(contentsOf: protected)
      precondition(output != existing && bytes == Data("abc".utf8))
      precondition(retained == Data("existing download".utf8) && untouched == Data("old app".utf8))
      var buffer = [UInt8](repeating: 0, count: 256)
      let size = getxattr(output.path, "com.apple.quarantine", &buffer, buffer.count, 0, XATTR_NOFOLLOW)
      precondition(size == quarantine.count && Data(buffer.prefix(size)) == quarantine)
      item.discard()
      precondition(fm.fileExists(atPath: output.path) && fm.fileExists(atPath: target.path))
      print("PASS · manual update preserves verified bytes, quarantine, existing downloads and old app")
    }


    if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--live" {
      let version = CommandLine.arguments[2]
      guard let asset = await ReleaseUpdates.latestAsset(version: version, architecture: "arm64")
      else { preconditionFailure("Cannot resolve current official artifact") }
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: directory) }
      let file = directory.appendingPathComponent("update.zip")
      let url = try InstalledUpdate.downloadURL(version: version,
        releaseURL: ReleaseUpdates.releases.appendingPathComponent("tag/v" + version))
      try await InstalledUpdate.fetch(url, into: file, metadata: asset)
      let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
      precondition((attrs[.size] as? NSNumber)?.intValue == asset.size)
      print("PASS · native updater downloaded the live official ZIP and validated its SHA-256 without installing")
      return
    }
    guard [3, 4].contains(CommandLine.arguments.count) else {
      print("Updater URL tests passed")
      return
    }
    let old = URL(fileURLWithPath: CommandLine.arguments[1])
    let archive = URL(fileURLWithPath: CommandLine.arguments[2])
    let nextVersion = CommandLine.arguments.count == 4 ? CommandLine.arguments[3] : "2.10.6"
    let oldInfo = try Data(contentsOf: old.appendingPathComponent("Contents/Info.plist"))
    let oldManifest = try PropertyListSerialization.propertyList(from: oldInfo, format: nil) as! [String: Any]
    let oldVersion = oldManifest["CFBundleShortVersionString"] as! String
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let target = folder.appendingPathComponent(InstalledUpdate.bundleName)
    try fm.copyItem(at: old, to: target)
    func stage() throws -> InstalledUpdate.Prepared {
      let staging = folder.appendingPathComponent(".qingyu-update-" + UUID().uuidString)
      try fm.createDirectory(at: staging, withIntermediateDirectories: false,
                             attributes: [.posixPermissions: 0o700])
      try InstalledUpdate.validate(stage: staging, beside: target)
      return InstalledUpdate.Prepared(target: target, stage: staging, version: nextVersion)
    }
    let first = try stage()
    try await InstalledUpdate.unpack(archive, into: first.stage, target: target, version: first.version)
    if let version = ReleaseUpdates.Version(nextVersion), version >= ReleaseUpdates.Version("3.1.7")! {
      let copy = physicalDirectory(first.candidate)
      let resources = copy.appendingPathComponent("Contents/Resources")
      let command = resources.appendingPathComponent("update.command")
      let installer = resources.appendingPathComponent("install-latest.sh")
      for script in [command, installer] {
        precondition(fm.isExecutableFile(atPath: script.path))
        precondition(chmod(script.path, 0o600) == 0)
      }
      let checked = try InstalledUpdate.verifiedCommand(in: copy)
      precondition(checked == command && fm.isExecutableFile(atPath: command.path)
        && fm.isExecutableFile(atPath: installer.path))
      let held = try InstalledUpdate.installerLock(in: copy)
      precondition(held != nil && (try? InstalledUpdate.verifiedCommand(in: copy)) == nil)
      try held?.close()
      print("PASS · signed terminal entry survives extraction, repairs legacy permissions and rejects concurrent launches")
    }
    if !InstalledUpdate.hasDistributionSignature(first.candidate) {
      let allowed = await InstalledUpdate.automaticRestartAllowed(first.candidate)
      precondition(!allowed, "Apple Development builds must not trigger unattended replacement")
      let bytes = try Data(contentsOf: archive)
      let actualHash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
      let asset = ReleaseUpdates.VerifiedAsset(size: bytes.count, sha256: actualHash,
        url: ReleaseUpdates.releases.appendingPathComponent("download/v" + nextVersion + "/qingyu-" + nextVersion + "-macOS-arm64.zip"))
      let manual = InstalledUpdate.Prepared(target: target, stage: first.stage, version: nextVersion, metadata: asset)
      try fm.copyItem(at: archive, to: manual.archive)
      let downloads = folder.appendingPathComponent("ManualDownloads")
      try fm.createDirectory(at: downloads, withIntermediateDirectories: false)
      let saved = try InstalledUpdate.saveManualArchive(manual, in: downloads)
      let savedBytes = try Data(contentsOf: saved)
      let currentInfo = try Data(contentsOf: target.appendingPathComponent("Contents/Info.plist"))
      precondition(savedBytes == bytes && currentInfo == oldInfo)
      print("PASS · actual Apple Development release is routed to verified manual installation without swapping old app")
    }
    precondition((try? InstalledUpdate.verify(target: first.candidate, candidate: target,
                                              version: oldVersion)) == nil, "Downgrade accepted")
    let failed = await InstalledUpdate.transact(first) {
      precondition(!fm.fileExists(atPath: first.ready.path))
      precondition((try? InstalledUpdate.verify(target: first.candidate, candidate: target,
                                                version: nextVersion)) != nil)
      return .stopped
    }
    precondition(failed == .restored && !fm.fileExists(atPath: first.stage.path))
    let changed = try stage()
    try await InstalledUpdate.unpack(archive, into: changed.stage, target: target, version: changed.version)
    let icon = changed.candidate.appendingPathComponent("Contents/Resources/Islet.icns")
    try Data("changed unsigned resource".utf8).write(to: icon)
    let rejected = await InstalledUpdate.transact(changed) {
      fatalError("Tampered app must not launch")
    }
    precondition(rejected == .untouched && !fm.fileExists(atPath: changed.stage.path))
    let success = try stage()
    try await InstalledUpdate.unpack(archive, into: success.stage, target: target, version: success.version)
    let installed = await InstalledUpdate.transact(success) {
      precondition((try? InstalledUpdate.verify(target: success.candidate, candidate: target,
                                                version: nextVersion)) != nil)
      return .ready
    }
    precondition(installed == .installed && !fm.fileExists(atPath: success.stage.path))
    print("Updater verified signed ZIP, rejected downgrade and tampering, restored old app on failure, and installed on success")
  }
}
