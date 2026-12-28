import Foundation

@main
struct LargeFileCleanupTests {
  static func main() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("islet-large-files-" + UUID().uuidString)
      .resolvingSymlinksInPath()
    defer { try? fm.removeItem(at: base) }
    let root = base.appendingPathComponent("chosen")
    let external = base.appendingPathComponent("outside")
    for path in [root, external, root.appendingPathComponent("nested"),
                 root.appendingPathComponent(".hidden"), root.appendingPathComponent("Library"),
                 root.appendingPathComponent("Sample.app")] {
      try fm.createDirectory(at: path, withIntermediateDirectories: true)
    }
    func write(_ path: URL, _ bytes: Int) throws {
      try Data(repeating: 1, count: bytes).write(to: path)
    }
    try write(root.appendingPathComponent("a.bin"), 160)
    try write(root.appendingPathComponent("nested/b.bin"), 220)
    try write(root.appendingPathComponent("small.bin"), 10)
    try write(root.appendingPathComponent(".hidden/file"), 900)
    try write(root.appendingPathComponent("Library/file"), 900)
    try write(root.appendingPathComponent("Sample.app/file"), 900)
    try write(external.appendingPathComponent("outside"), 900)
    try fm.createSymbolicLink(at: root.appendingPathComponent("linkFolder"), withDestinationURL: external)
    try fm.createSymbolicLink(at: root.appendingPathComponent("linkFile"), withDestinationURL: external.appendingPathComponent("outside"))
    let scan = try LargeFileCleanup.scan(root, minimumBytes: 100, home: base)
    precondition(scan.files.map(\.id) == ["nested/b.bin", "a.bin"], "ordinary files only, sorted")
    let bounded = try LargeFileCleanup.scan(root, minimumBytes: 100, maxResults: 1, home: base)
    precondition(bounded.files.map(\.id) == ["nested/b.bin"] && bounded.truncated)
    let limited = try LargeFileCleanup.scan(root, minimumBytes: 100, maxEntries: 1, home: base)
    precondition(limited.inspected <= 1 && limited.truncated)
    var moved: [String] = []
    // No real Trash call here: the injected operation records only synthetic fixture paths.
    let selected = LargeFileCleanup.moveToTrash(scan, selected: ["a.bin"], home: base) { moved.append($0.path) }
    precondition(selected.moved == 1 && selected.failed == 0 && moved == [root.appendingPathComponent("a.bin").path])
    try write(root.appendingPathComponent("a.bin"), 170)
    let stale = LargeFileCleanup.moveToTrash(scan, selected: ["a.bin"], home: base) { _ in fatalError("changed item") }
    precondition(stale.failed == 1 && stale.moved == 0)
    try fm.moveItem(at: root.appendingPathComponent("nested"), to: external.appendingPathComponent("nested"))
    try fm.createSymbolicLink(at: root.appendingPathComponent("nested"), withDestinationURL: external.appendingPathComponent("nested"))
    let linked = LargeFileCleanup.moveToTrash(scan, selected: ["nested/b.bin"], home: base) { _ in fatalError("symlink parent") }
    precondition(linked.failed == 1 && linked.moved == 0)
    do {
      _ = try LargeFileCleanup.scan(root.appendingPathComponent("linkFolder"), minimumBytes: 100, home: base)
      fatalError("symlink root")
    } catch {}
    do {
      _ = try LargeFileCleanup.scan(root.appendingPathComponent("Library"), minimumBytes: 100, home: base)
      fatalError("protected root")
    } catch {}
    print("PASS · large file cleanup scans bounded local directory and revalidates explicit Trash selection")
  }
}
