import Foundation

@main
enum ReleaseUpdateTests {
  static func main() {
    func release(_ tag: String, draft: Bool = false, prerelease: Bool = false,
                 arch: String = "arm64", state: String = "uploaded") -> Data {
      let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
      return Data("""
        {"tag_name":"\(tag)","draft":\(draft),"prerelease":\(prerelease),
         "assets":[{"name":"qingyu-\(version)-macOS-\(arch).zip","state":"\(state)"}]}
        """.utf8)
    }
    func check(_ data: Data, _ expected: ReleaseUpdates.Result, installed: String = "2.10.1") {
      precondition(ReleaseUpdates.compare(data, installed: installed, architecture: "arm64") == expected)
    }
    check(release("v2.10.2"), .available("2.10.2", ReleaseUpdates.releases.appendingPathComponent("tag/v2.10.2")))
    check(release("v2.10.1"), .current)
    check(release("v2.9.99"), .current)
    check(release("v2.10.2", draft: true), .unavailable)
    check(release("v2.10.2", prerelease: true), .unavailable)
    check(release("v2.10.2-beta"), .unavailable)
    check(release("v2.10.02"), .unavailable)
    check(release("v2.10.2", arch: "x86_64"), .incompatible)
    check(release("v2.10.2", state: "starter"), .incompatible)
    check(release("v2.10.2"), .unavailable, installed: "")
    check(Data("not json".utf8), .unavailable)
    if CommandLine.arguments.contains("--live") {
      precondition(ReleaseUpdates.check(installed: "2.10.1") ==
        .available("2.10.2", ReleaseUpdates.releases.appendingPathComponent("tag/v2.10.2")))
    }
    print("Release update checks passed")
  }
}
