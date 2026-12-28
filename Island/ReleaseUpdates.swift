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
      let size: Int?
      let digest: String?
      let browser_download_url: URL?
    }
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]
  }

  struct VerifiedAsset: Equatable, Sendable {
    let size: Int
    let sha256: String
    let url: URL
  }

  static func verifiedAsset(_ data: Data, version: String, architecture: String) -> VerifiedAsset? {
    guard data.count <= 1_048_576,
      let release = try? JSONDecoder().decode(Release.self, from: data),
      !release.draft, !release.prerelease,
      Version(release.tag_name)?.label == version,
      ["arm64", "x86_64"].contains(architecture)
    else { return nil }
    let name = "qingyu-\(version)-macOS-\(architecture).zip"
    let matches = release.assets.filter { $0.name == name }
    guard matches.count == 1, let asset = matches.first, asset.state == "uploaded",
      let size = asset.size, size > 0, size <= 32 << 20,
      let digest = asset.digest, digest.hasPrefix("sha256:"),
      let url = asset.browser_download_url,
      url == releases.appendingPathComponent("download").appendingPathComponent(release.tag_name)
        .appendingPathComponent(name)
    else { return nil }
    let hash = String(digest.dropFirst("sha256:".count))
    guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { return nil }
    return VerifiedAsset(size: size, sha256: hash, url: url)
  }

  // Re-read Latest immediately before downloading rather than using cached
  // metadata if a release was replaced or superseded since check-for-update.
  static func latestAsset(version: String, architecture: String) async -> VerifiedAsset? {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 12
    config.timeoutIntervalForResource = 15
    config.httpShouldSetCookies = false
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.urlCredentialStorage = nil
    let session = URLSession(configuration: config)
    defer { session.finishTasksAndInvalidate() }
    var request = URLRequest(url: endpoint)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    do {
      let (data, raw) = try await session.data(for: request)
      guard let response = raw as? HTTPURLResponse, response.url == endpoint, response.statusCode == 200
      else { return nil }
      return verifiedAsset(data, version: version, architecture: architecture)
    } catch { return nil }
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
    guard verifiedAsset(data, version: remote.label, architecture: architecture) != nil
    else { return .incompatible }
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
