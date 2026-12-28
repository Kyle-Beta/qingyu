import Foundation

@main
enum ReleaseUpdateTests {
  static func main() async {
    func release(_ tag: String, draft: Bool = false, prerelease: Bool = false,
                 arch: String = "arm64", state: String = "uploaded", size: Int = 3,
                 digest: String = "sha256:" + String(repeating: "a", count: 64),
                 urlOverride: String? = nil) -> Data {
      let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
      let url = urlOverride ?? "https://github.com/Kyle-Beta/qingyu/releases/download/\(tag)/qingyu-\(version)-macOS-\(arch).zip"
      return Data("""
        {"tag_name":"\(tag)","draft":\(draft),"prerelease":\(prerelease),
         "assets":[{"name":"qingyu-\(version)-macOS-\(arch).zip","state":"\(state)","size":\(size),"digest":"\(digest)","browser_download_url":"\(url)"}]}
        """.utf8)
    }
    func check(_ data: Data, _ expected: ReleaseUpdates.Result, installed: String = "2.10.1") {
      precondition(ReleaseUpdates.compare(data, installed: installed, architecture: "arm64") == expected)
    }
    check(release("v2.10.2"), .available("2.10.2", ReleaseUpdates.releases.appendingPathComponent("tag/v2.10.2")))
    check(release("v2.10.1"), .current)
    check(release("v2.9.99"), .aheadOfRelease("2.9.99"))
    check(release("v2.10.14"), .aheadOfRelease("2.10.14"), installed: "3.0.0")
    check(release("3.0.0"), .current, installed: "3.0.0")
    check(release("v2.10.14", draft: true), .unavailable, installed: "3.0.0")
    check(release("v2.10.2", draft: true), .unavailable)
    check(release("v2.10.2", prerelease: true), .unavailable)
    check(release("v2.10.2-beta"), .unavailable)
    check(release("v2.10.02"), .unavailable)
    check(release("v2.10.2", arch: "x86_64"), .incompatible)
    check(release("v2.10.2", state: "starter"), .incompatible)
    check(release("v2.10.2"), .unavailable, installed: "")
    check(Data("not json".utf8), .unavailable)
    let metadata = ReleaseUpdates.verifiedAsset(release("v2.10.2"), version: "2.10.2", architecture: "arm64")
    precondition(metadata?.size == 3 && metadata?.sha256 == String(repeating: "a", count: 64))
    for bad in [release("v2.10.2", size: 0), release("v2.10.2", size: 33 << 20),
                release("v2.10.2", digest: "sha256:bad"), release("v2.10.2", digest: "md5:" + String(repeating: "a", count: 64)),
                release("v2.10.2", urlOverride: "https://example.com/qingyu-2.10.2-macOS-arm64.zip")] {
      check(bad, .incompatible)
      precondition(ReleaseUpdates.verifiedAsset(bad, version: "2.10.2", architecture: "arm64") == nil)
    }
    precondition(ReleaseUpdates.verifiedAsset(release("v2.10.3"), version: "2.10.2", architecture: "arm64") == nil)
    var duplicate = try! JSONSerialization.jsonObject(with: release("v2.10.2")) as! [String: Any]
    let items = duplicate["assets"] as! [[String: Any]]
    duplicate["assets"] = items + items
    precondition(ReleaseUpdates.verifiedAsset(try! JSONSerialization.data(withJSONObject: duplicate), version: "2.10.2", architecture: "arm64") == nil)
    print("PASS · latest asset requires exact URL, unique uploaded archive, bounded bytes and SHA-256")

    func http(_ status: Int, url: URL = ReleaseUpdates.endpoint,
              headers: [String: String] = [:]) -> ReleaseUpdates.Result {
      ReleaseUpdates.interpret(release("v2.10.3"),
        response: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!,
        installed: "2.10.2", architecture: "arm64")
    }
    let expected: ReleaseUpdates.Result = .available("2.10.3",
      ReleaseUpdates.releases.appendingPathComponent("tag/v2.10.3"))
    check(release("v2.10.3"), expected, installed: "2.10.2")
    precondition(http(200) == expected)
    precondition(http(404) == .unavailable)
    precondition(http(403) == .unavailable)
    precondition(http(403, headers: ["X-RateLimit-Remaining": "0"]) == .rateLimited)
    precondition(http(429) == .rateLimited)
    precondition(http(200, url: URL(string: "https://example.com")!) == .unavailable)
    if let flag = CommandLine.arguments.firstIndex(of: "--live") {
      precondition(CommandLine.arguments.count > flag + 1, "--live expects the published version")
      let version = CommandLine.arguments[flag + 1]
      precondition(ReleaseUpdates.Version(version)?.label == version)
      let expectedLive: ReleaseUpdates.Result = .available(version,
        ReleaseUpdates.releases.appendingPathComponent("tag/v\(version)"))
      let result = await ReleaseUpdates.check(installed: "0.0.0")
      precondition(result == expectedLive, "Public update result: \(result)")
      let current = await ReleaseUpdates.check(installed: version)
      precondition(current == .current)
    }
    print("Release update checks passed")
  }
}
