import Foundation

@main
struct InstalledUpdateTests {
  @MainActor
  static func main() async throws {
    let page = ReleaseUpdates.releases.appendingPathComponent("tag/v2.10.6")
    let url = try InstalledUpdate.downloadURL(version: "2.10.6", releaseURL: page)
    precondition(url.path.contains("/download/v2.10.6/qingyu-2.10.6-macOS-"))
    precondition(InstalledUpdate.allowedDownload(url))
    precondition(!InstalledUpdate.allowedDownload(URL(string: "https://github.com.attacker.example/")!))
    precondition(!InstalledUpdate.allowedDownload(URL(string: "http://github.com/")!))
    precondition((try? InstalledUpdate.downloadURL(version: "2.10.6",
      releaseURL: URL(string: "https://example.com/tag/v2.10.6")!)) == nil)

    guard CommandLine.arguments.count == 3 else {
      print("Updater URL tests passed")
      return
    }
    let old = URL(fileURLWithPath: CommandLine.arguments[1])
    let archive = URL(fileURLWithPath: CommandLine.arguments[2])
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
      return InstalledUpdate.Prepared(target: target, stage: staging, version: "2.10.6")
    }
    let first = try stage()
    try await InstalledUpdate.unpack(archive, into: first.stage, target: target, version: first.version)
    precondition((try? InstalledUpdate.verify(target: first.candidate, candidate: target,
                                              version: "2.10.5")) == nil, "Downgrade accepted")
    let failed = await InstalledUpdate.transact(first) {
      precondition(!fm.fileExists(atPath: first.ready.path))
      precondition((try? InstalledUpdate.verify(target: first.candidate, candidate: target,
                                                version: "2.10.6")) != nil)
      return .stopped
    }
    precondition(failed == .restored && !fm.fileExists(atPath: first.stage.path))
    let changed = try stage()
    try await InstalledUpdate.unpack(archive, into: changed.stage, target: target, version: changed.version)
    let icon = changed.candidate.appendingPathComponent("Contents/Resources/Qingyu.icns")
    try Data("changed unsigned resource".utf8).write(to: icon)
    let rejected = await InstalledUpdate.transact(changed) {
      fatalError("Tampered app must not launch")
    }
    precondition(rejected == .untouched && !fm.fileExists(atPath: changed.stage.path))
    let success = try stage()
    try await InstalledUpdate.unpack(archive, into: success.stage, target: target, version: success.version)
    let installed = await InstalledUpdate.transact(success) {
      precondition((try? InstalledUpdate.verify(target: success.candidate, candidate: target,
                                                version: "2.10.6")) != nil)
      return .ready
    }
    precondition(installed == .installed && !fm.fileExists(atPath: success.stage.path))
    print("Updater verified signed ZIP, rejected downgrade and tampering, restored old app on failure, and installed on success")
  }
}
