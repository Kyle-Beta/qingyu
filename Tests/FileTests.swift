import Foundation

@main
enum FileTests {
  private static let fm = FileManager.default

  static func check(_ ok: @autoclosure () throws -> Bool, _ info: String) throws {
    if try !ok() { fatalError(info) }
  }

  static func main() async throws {
    let dir = fm.temporaryDirectory.appendingPathComponent("FileTests-\(UUID().uuidString)")
    let group = dir.appendingPathComponent("🌱 测试")
    let sub = group.appendingPathComponent("子目录")
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let a = group.appendingPathComponent("a[ ]?.bin")
    let b = sub.appendingPathComponent("b.bin")
    let c = sub.appendingPathComponent("a[ ]?.bin")
    let sym = sub.appendingPathComponent("循环链接")
    try Data([1, 2, 3]).write(to: a)
    try Data([1, 2, 3]).write(to: b)
    try Data([1, 2, 4]).write(to: c)
    try Data([10]).write(to: group.appendingPathComponent(".hidden"))
    try fm.createSymbolicLink(atPath: sym.path, withDestinationPath: "..")
    let stats = dir.appendingPathComponent("sizes.txt")
    let dup = dir.appendingPathComponent("dups.txt")
    let summary = try await FileTools.run("stats", inputs: [group, b, sub, group], output: stats) {
      _ in
    }
    print(summary)
    let text = try String(contentsOf: stats, encoding: .utf8)
    try check(text.contains("4 个文件") && text.contains("共 10 字节") && text.contains("跳过 1 项"), text)
    print(try await FileTools.run("duplicates", inputs: [group], output: dup) { _ in })
    let items = try String(contentsOf: dup, encoding: .utf8)
    try check(
      items.contains("发现 1 组") && items.contains(a.lastPathComponent)
        && items.contains("b.bin") && !items.contains("子目录/a"), items)
    let saved = try Data(contentsOf: stats)
    for mode in ["stats", "duplicates"] {
      do {
        _ = try await FileTools.run(mode, inputs: [a], output: stats) { _ in }
        fatalError("覆盖了现有文件")
      } catch {}
      try check(try Data(contentsOf: stats) == saved, "现有文件被更改")
    }
    do {
      _ = try await FileTools.run(
        "stats", inputs: [sym], output: dir.appendingPathComponent("bad.txt")
      ) { _ in }
      fatalError("应拒绝符号链接作为输入")
    } catch {}
    try check(try Data(contentsOf: b) == Data([1, 2, 3]), "原件改变")
    print("FileTools tests passed")
  }
}
