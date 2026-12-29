// swiftc -O Island/LargeFileCleanup.swift Tests/LargeFileCleanupBench.swift -o /tmp/islet-disk-bench && /tmp/islet-disk-bench
import Foundation

@main
enum LargeFileCleanupBench {
  static func main() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      .resolvingSymlinksInPath()
    defer { try? fm.removeItem(at: home) }
    let flat = home.appendingPathComponent("flat", isDirectory: true)
    let deep = home.appendingPathComponent("deep", isDirectory: true)
    try fm.createDirectory(at: flat, withIntermediateDirectories: true)
    let data = Data([1])
    for n in 0..<8_000 {
      try data.write(to: flat.appendingPathComponent(String(format: "sample-%04d.dat", n), isDirectory: false))
    }
    for n in 0..<300 {
      var directory = deep.appendingPathComponent(String(format: "group-%04d", n), isDirectory: true)
      for _ in 0..<7 { directory.appendPathComponent("目录", isDirectory: true) }
      try fm.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: directory.appendingPathComponent("file", isDirectory: false))
    }
    for (folder, expected) in [(flat, 8_000), (deep, 2_700)] {
      var times: [Double] = []
      for _ in 0..<5 {
        let start = ProcessInfo.processInfo.systemUptime
        let result = try LargeFileCleanup.scan(folder, minimumBytes: 1, home: home)
        times.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
        precondition(result.inspected == expected && !result.traversalPartial)
        precondition(result.fileResultsLimited && result.files.count == 200)
        if folder == flat {
          precondition(result.files.last?.name == "sample-0199.dat")
        } else {
          precondition(result.folders.count == 200 && result.directFolders.count == 200)
        }
      }
      print("\(folder.lastPathComponent): \(expected) entries, median \(times.sorted()[2]) ms")
    }
  }
}
