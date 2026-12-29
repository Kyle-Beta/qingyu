import Darwin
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
    // The folder list includes the sum of individually-small files, including
    // nested files, using filesystem-allocated bytes rather than logical size.
    let grouped = root.appendingPathComponent("grouped")
    let child = grouped.appendingPathComponent("child")
    try fm.createDirectory(at: child, withIntermediateDirectories: true)
    for i in 0..<16 { try write(child.appendingPathComponent("small-\(i)"), 40) }
    try write(grouped.appendingPathComponent("peer"), 20)
    func allocated(_ url: URL) -> Int64 {
      var info = stat()
      precondition(lstat(url.path, &info) == 0)
      return Int64(info.st_blocks) * 512
    }
    let childTotal = (0..<16).reduce(Int64(0)) { $0 + allocated(child.appendingPathComponent("small-\($1)")) }
    let groupTotal = childTotal + allocated(grouped.appendingPathComponent("peer"))
    precondition(groupTotal > 0)
    let aboveIndividualSize = try LargeFileCleanup.scan(root, minimumBytes: 100, home: base)
    precondition(aboveIndividualSize.folders.first?.id == "grouped")
    precondition(aboveIndividualSize.folders.first?.allocatedBytes == groupTotal)
    precondition(aboveIndividualSize.folders.first?.fileCount == 17)
    precondition(aboveIndividualSize.folders.first(where: { $0.id == "grouped/child" })?.allocatedBytes == childTotal)
    precondition(aboveIndividualSize.allocatedBytes == groupTotal + allocated(root.appendingPathComponent("a.bin")) + allocated(root.appendingPathComponent("nested/b.bin")) + allocated(root.appendingPathComponent("small.bin")))
    precondition(!aboveIndividualSize.traversalPartial)
    precondition(aboveIndividualSize.directFolders.map(\.id) == ["grouped", "nested"])
    let direct = aboveIndividualSize.filtered(minimumBytes: 100, directOnly: true)
    precondition(direct.folders.map(\.id) == ["grouped", "nested"])
    let all = aboveIndividualSize.filtered(minimumBytes: groupTotal, directOnly: false)
    precondition(all.folders.map(\.id) == ["grouped"] && all.files.isEmpty)
    let directCap = try LargeFileCleanup.scan(root, minimumBytes: 100, maxResults: 2, home: base)
    precondition(directCap.folders.map(\.id) == ["grouped", "grouped/child"])
    precondition(directCap.directFolders.map(\.id) == ["grouped", "nested"])
    precondition(directCap.folderResultsLimited && !directCap.directFolderResultsLimited)
    precondition(!directCap.filtered(minimumBytes: groupTotal, directOnly: false).folderResultsLimited)
    precondition(!directCap.filtered(minimumBytes: 100, directOnly: true).folderResultsLimited)
    precondition(directCap.filtered(minimumBytes: 200, directOnly: true).files.map(\.id) == ["nested/b.bin"])
    var progress: [Int] = []
    let observed = try LargeFileCleanup.scan(root, minimumBytes: 100, home: base, progress: { progress.append($0) })
    precondition(progress.first == 0 && progress.last == observed.inspected && progress == progress.sorted())
    let folderBounded = try LargeFileCleanup.scan(root, minimumBytes: 100, maxResults: 1, home: base)
    precondition(folderBounded.folders.map(\.id) == ["grouped"] && folderBounded.folderResultsLimited)
    precondition(!folderBounded.traversalPartial)
    let threshold = try LargeFileCleanup.scan(root, minimumBytes: groupTotal, home: base)
    precondition(threshold.folders.map(\.id) == ["grouped"] && threshold.files.isEmpty)
    let scan = try LargeFileCleanup.scan(root, minimumBytes: 100, home: base)
    precondition(scan.files.map(\.id) == ["nested/b.bin", "a.bin"], "ordinary files only, sorted")
    let bounded = try LargeFileCleanup.scan(root, minimumBytes: 100, maxResults: 1, home: base)
    precondition(bounded.files.map(\.id) == ["nested/b.bin"] && bounded.truncated)
    precondition(bounded.filtered(minimumBytes: 100, directOnly: true).fileResultsLimited)
    // The retained file is 220 bytes, but the largest omitted one is only 160.
    precondition(bounded.filtered(minimumBytes: 160, directOnly: false).fileResultsLimited)
    precondition(!bounded.filtered(minimumBytes: 161, directOnly: false).truncated)
    precondition(!folderBounded.filtered(minimumBytes: groupTotal, directOnly: false).folderResultsLimited)
    precondition(!folderBounded.filtered(minimumBytes: groupTotal, directOnly: true).folderResultsLimited)
    precondition(!bounded.filtered(minimumBytes: 221, directOnly: true).fileResultsLimited)
    let limited = try LargeFileCleanup.scan(root, minimumBytes: 100, maxEntries: 1, home: base)
    precondition(limited.inspected <= 1 && limited.truncated && limited.traversalPartial)
    precondition(limited.filtered(minimumBytes: Int64.max, directOnly: true).truncated)
    var moved: [String] = []
    // No real Trash call here: the injected operation records only synthetic fixture paths.
    let both = scan.selection(["a.bin", "nested/b.bin", "absent.bin"])
    precondition(both.ids == ["a.bin", "nested/b.bin"] && both.bytes == 380)
    let narrowed = scan.filtered(minimumBytes: 220, directOnly: true)
    let retained = narrowed.selection(both.ids)
    precondition(retained.ids == ["nested/b.bin"] && retained.bytes == 220)
    precondition(scan.selection(retained.ids).ids == retained.ids, "lowering the threshold must not reselect files")
    let empty = scan.filtered(minimumBytes: 221, directOnly: false).selection(both.ids)
    precondition(empty.ids.isEmpty && empty.bytes == 0)
    let visibleOnly = LargeFileCleanup.moveToTrash(narrowed, selected: both.ids, home: base) { url in
      precondition(url.path == root.appendingPathComponent("nested/b.bin").path)
    }
    precondition(visibleOnly.moved == 1 && visibleOnly.skipped.isEmpty)
    let mixed = LargeFileCleanup.moveToTrash(scan, selected: both.ids, home: base) { url in
      if url.lastPathComponent == "b.bin" {
        throw NSError(domain: "Tests", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法移入废纸篓"])
      }
    }
    precondition(mixed.moved == 1 && mixed.failed == 1)
    precondition(mixed.skipped[0].id == "nested/b.bin" && mixed.skipped[0].reason == "无法移入废纸篓")
    precondition(mixed.skipped[0].revealURL?.path == root.appendingPathComponent("nested/b.bin").path)
    let selected = LargeFileCleanup.moveToTrash(scan, selected: ["a.bin"], home: base) { moved.append($0.path) }
    precondition(selected.moved == 1 && selected.failed == 0 && moved == [root.appendingPathComponent("a.bin").path])
    try write(root.appendingPathComponent("a.bin"), 170)
    let stale = LargeFileCleanup.moveToTrash(scan, selected: ["a.bin"], home: base) { _ in fatalError("changed item") }
    precondition(stale.failed == 1 && stale.moved == 0)
    precondition(stale.skipped[0].id == "a.bin" && stale.skipped[0].revealURL == nil && !stale.skipped[0].reason.isEmpty)
    try fm.moveItem(at: root.appendingPathComponent("nested"), to: external.appendingPathComponent("nested"))
    try fm.createSymbolicLink(at: root.appendingPathComponent("nested"), withDestinationURL: external.appendingPathComponent("nested"))
    let linked = LargeFileCleanup.moveToTrash(scan, selected: ["nested/b.bin"], home: base) { _ in fatalError("symlink parent") }
    precondition(linked.failed == 1 && linked.moved == 0)
    precondition(linked.skipped[0].id == "nested/b.bin" && linked.skipped[0].revealURL == nil)
    precondition(linked.skipped[0].reason != stale.skipped[0].reason)
    print("PASS · filtered file selection, visible-only Trash and per-file failure details")
    do {
      _ = try LargeFileCleanup.scan(root.appendingPathComponent("linkFolder"), minimumBytes: 100, home: base)
      fatalError("symlink root")
    } catch {}
    do {
      _ = try LargeFileCleanup.scan(root.appendingPathComponent("Library"), minimumBytes: 100, home: base)
      fatalError("protected root")
    } catch {}
    // Sparse logical size must not inflate allocated folder size, and hard
    // links must not be counted multiple times or offered for cleanup.
    let sparseRoot = base.appendingPathComponent("sparse")
    let sparseChild = sparseRoot.appendingPathComponent("data")
    try fm.createDirectory(at: sparseChild, withIntermediateDirectories: true)
    let sparseFile = sparseChild.appendingPathComponent("sparse.bin")
    precondition(fm.createFile(atPath: sparseFile.path, contents: Data()))
    let handle = try FileHandle(forWritingTo: sparseFile)
    try handle.truncate(atOffset: 100_000_000)
    try handle.close()
    let linkedFile = sparseChild.appendingPathComponent("one")
    try write(linkedFile, 10_000)
    try fm.linkItem(at: linkedFile, to: sparseChild.appendingPathComponent("two"))
    let sparseScan = try LargeFileCleanup.scan(sparseRoot, minimumBytes: 1, home: base)
    precondition(sparseScan.allocatedBytes == allocated(sparseFile))
    precondition(sparseScan.files.map(\.id) == ["data/sparse.bin"])
    precondition(sparseScan.folders.isEmpty || sparseScan.folders[0].fileCount == 1)
    // Compare bounded rankings against a complete scan, including equal
    // sizes, nested paths, a zero limit, and both sides of a threshold.
    let fixture = base.appendingPathComponent("ranking")
    for index in 0..<19 {
      let directory = fixture.appendingPathComponent("目录 #\(index)%2F?/子文件夹")
      try fm.createDirectory(at: directory, withIntermediateDirectories: true)
      for file in 0...index % 5 {
        try write(directory.appendingPathComponent("文件-\(file).txt"), 1 + (index * 37 + file) % 9)
      }
    }
    let full = try LargeFileCleanup.scan(fixture, minimumBytes: 1, home: base)
    precondition(full.directFolders.count == 19 && full.folders.count == 38 && full.files.count == 55)
    for file in full.files {
      precondition(file.url(in: fixture).path == fixture.path + "/" + file.id)
      precondition(fm.fileExists(atPath: file.url(in: fixture).path))
    }
    for folder in full.folders {
      precondition(folder.url(in: fixture).path == fixture.path + "/" + folder.id)
      precondition(fm.fileExists(atPath: folder.url(in: fixture).path))
    }
    let unit = allocated(full.files[0].url(in: fixture))
    for cap in [0, 1, 2, 5, 12, 19, 38, 55, 60] {
      let result = try LargeFileCleanup.scan(fixture, minimumBytes: 1, maxResults: cap, home: base)
      precondition(!result.traversalPartial && result.allocatedBytes == full.allocatedBytes)
      for minimum in [1, 3, 9, 10, unit, unit * 3, unit * 5 + 1] {
        let files = full.files.filter { $0.size >= minimum }
        let direct = full.directFolders.filter { $0.allocatedBytes >= minimum }
        for directOnly in [true, false] {
          let folders = (directOnly ? full.directFolders : full.folders).filter { $0.allocatedBytes >= minimum }
          let visible = result.filtered(minimumBytes: minimum, directOnly: directOnly)
          precondition(visible.files == Array(files.prefix(cap)))
          precondition(visible.folders == Array(folders.prefix(cap)))
          precondition(visible.directFolders == Array(direct.prefix(cap)))
          precondition(visible.fileResultsLimited == (files.count > cap))
          precondition(visible.folderResultsLimited == (folders.count > cap))
          precondition(visible.directFolderResultsLimited == (direct.count > cap))
        }
      }
    }
    print("PASS · bounded disk rankings, exact filtered limits and literal URL components")
    print("PASS · folder aggregation, direct-level ranking, instant threshold filtering, progress, safe bounds and explicit file-only Trash selection")
  }
}
