import Foundation

@main
enum FileTests {
  private static let fm = FileManager.default

  static func check(_ ok: @autoclosure () throws -> Bool, _ info: String) throws {
    if try !ok() { fatalError(info) }
  }

  static func restore(_ zip: URL, to folder: URL) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    p.arguments = ["-x", "-k", zip.path, folder.path]
    try p.run()
    p.waitUntilExit()
    try check(p.terminationStatus == 0, "无法解包")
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
    for mode in ["stats", "duplicates", "zip"] {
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
    let zip = group.appendingPathComponent("test.zip")
    print(try await FileTools.run("zip", inputs: [group], output: zip) { _ in })
    let unpacked = dir.appendingPathComponent("out")
    try restore(zip, to: unpacked)
    let decoded = unpacked.appendingPathComponent(group.lastPathComponent)
    try check(
      try Data(contentsOf: decoded.appendingPathComponent(a.lastPathComponent)) == Data([1, 2, 3]),
      "中文名、空格或特殊字符损坏")
    try check(try fm.contentsOfDirectory(atPath: decoded.path).count == 3, "压缩时包含了临时文件或丢失文件")
    let two = dir.appendingPathComponent("multi.zip")
    print(try await FileTools.run("zip", inputs: [a, b, c], output: two) { _ in })
    let more = dir.appendingPathComponent("more")
    try restore(two, to: more)
    try check(
      try Data(contentsOf: more.appendingPathComponent("a[ ]? (2).bin")) == Data([1, 2, 4]),
      "同名文件被覆盖")
    let race = dir.appendingPathComponent("race.zip")
    do {
      _ = try await FileTools.run("zip", inputs: [b], output: race) { n in
        if n == 0.95 { try! Data([7]).write(to: race, options: .withoutOverwriting) }
      }
      fatalError("不应替换处理过程中新增的文件")
    } catch {}
    try check(try Data(contentsOf: race) == Data([7]), "覆盖了新建文件")
    let cancelled = dir.appendingPathComponent("cancelled.zip")
    let task = Task {
      try await FileTools.run("zip", inputs: [group], output: cancelled) { _ in }
    }
    task.cancel()
    do {
      _ = try await task.value
      fatalError("取消失效")
    } catch is CancellationError {}
    try check(!fm.fileExists(atPath: cancelled.path), "留下半成品")
    try check(try Data(contentsOf: b) == Data([1, 2, 3]), "原件改变")
    print("FileTools tests passed")
  }
}
