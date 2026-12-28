import Foundation

enum ReleaseUpdates {
  static let repository = "Kyle-Beta/qingyu"
  static let endpoint = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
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
    case current, aheadOfRelease(String), available(String, URL), incompatible, rateLimited, unavailable
  }

  static func compare(_ data: Data, installed: String, architecture: String) -> Result {
    guard let release = try? JSONDecoder().decode(Release.self, from: data),
      !release.draft, !release.prerelease,
      let local = Version(installed), let remote = Version(release.tag_name)
    else { return .unavailable }
    if remote < local { return .aheadOfRelease(remote.label) }
    if remote == local { return .current }
    guard release.assets.contains(where: {
      $0.state == "uploaded" && $0.name == "qingyu-\(remote.label)-macOS-\(architecture).zip"
    }) else { return .incompatible }
    return .available(remote.label, releases.appendingPathComponent("tag").appendingPathComponent(release.tag_name))
  }

  static func interpret(_ data: Data, response: HTTPURLResponse,
                        installed: String, architecture: String) -> Result {
    guard response.url == endpoint else { return .unavailable }
    if response.statusCode == 429 ||
       (response.statusCode == 403 && response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0") {
      return .rateLimited
    }
    guard response.statusCode == 200, data.count <= 1_048_576 else { return .unavailable }
    return compare(data, installed: installed, architecture: architecture)
  }

  static func check(installed: String) async -> Result {
    #if arch(arm64)
    let architecture = "arm64"
    #else
    let architecture = "x86_64"
    #endif
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 12
    config.timeoutIntervalForResource = 15
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    let session = URLSession(configuration: config)
    defer { session.finishTasksAndInvalidate() }
    var request = URLRequest(url: endpoint)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    do {
      let (data, response) = try await session.data(for: request)
      guard let response = response as? HTTPURLResponse else { return .unavailable }
      return interpret(data, response: response, installed: installed, architecture: architecture)
    } catch {
      return .unavailable
    }
  }
}
