import Foundation

@main
struct InstalledUpdateTests {
  @MainActor
  static func main() async throws {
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
