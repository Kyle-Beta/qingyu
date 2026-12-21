import Foundation

enum ReleaseUpdates {
  static let repository = "Kyle-Beta/qingyu"
  static let releases = URL(string: "https://github.com/\(repository)/releases")!

  struct Version: Comparable {
    let parts: [UInt32]
    let label: String

    init?(_ input: String) {
      let value = input.hasPrefix("v") ? String(input.dropFirst()) : input
      let pieces = value.split(separator: ".", omittingEmptySubsequences: false)
      guard pieces.count == 3 else { return nil }
      let numbers = pieces.compactMap { piece -> UInt32? in
        guard piece.utf8.allSatisfy({ (48...57).contains($0) }),
          let n = UInt32(piece), String(n) == piece else { return nil }
        return n
      }
      guard numbers.count == 3 else { return nil }
      parts = numbers
      label = value
    }
    static func < (lhs: Self, rhs: Self) -> Bool {
      lhs.parts.lexicographicallyPrecedes(rhs.parts)
    }
  }

  struct Release: Decodable {
    struct Asset: Decodable {
      let name: String
      let state: String
    }
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]
  }

  enum Result: Equatable {
    case current, available(String, URL), cliMissing, incompatible, unavailable
  }

  static func compare(_ data: Data, installed: String, architecture: String) -> Result {
    guard let release = try? JSONDecoder().decode(Release.self, from: data),
      !release.draft, !release.prerelease,
      let local = Version(installed), let remote = Version(release.tag_name)
    else { return .unavailable }
    guard remote > local else { return .current }
    guard release.assets.contains(where: {
      $0.state == "uploaded" && $0.name == "qingyu-\(remote.label)-macOS-\(architecture).zip"
    }) else { return .incompatible }
    return .available(remote.label, releases.appendingPathComponent("tag").appendingPathComponent(release.tag_name))
  }

  static func check(installed: String) -> Result {
    #if arch(arm64)
    let architecture = "arm64"
    #else
    let architecture = "x86_64"
    #endif
    guard let executable = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/opt/local/bin/gh"]
      .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    else { return .cliMissing }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = ["api", "--hostname", "github.com", "repos/\(repository)/releases/latest"]
    var environment = ProcessInfo.processInfo.environment
    for key in ["GH_TOKEN", "GITHUB_TOKEN", "GH_HOST", "GH_CONFIG_DIR", "GH_DEBUG"] {
      environment.removeValue(forKey: key)
    }
    environment["GH_PROMPT_DISABLED"] = "1"
    process.environment = environment
    // Do not request, read, store or show the login token; gh handles its own authentication.
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    do { try process.run() } catch { return .unavailable }
    let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timeout)
    defer { timeout.cancel() }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return .unavailable }
    return compare(data, installed: installed, architecture: architecture)
  }
}
