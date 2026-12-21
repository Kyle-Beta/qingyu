// macOS, run from the project root. No drag session or global clipboard is used.
// mkdir -p .build
// swiftc -O -whole-module-optimization -num-threads 4 -swift-version 5 -target "$(uname -m)-apple-macos15" -D INTEGRATION Island/*.swift Tests/DragBench.swift -o .build/drag-bench
// .build/drag-bench
import AppKit
import Foundation
import Darwin

@main @MainActor
enum BenchDrag {
  // Copy of the body from 2.9.1's mouseDragged, without beginning a session.
  static func original(_ urls: [URL], at point: NSPoint) -> [NSDraggingItem] {
    let items = urls.enumerated().map { i, url in
      let item = NSDraggingItem(pasteboardWriter: url as NSURL)
      let frame = NSRect(
        x: point.x - 16 + CGFloat(i % 4) * 2, y: point.y - 16, width: 32, height: 32)
      item.setDraggingFrame(frame, contents: NSWorkspace.shared.icon(forFile: url.path))
      return item
    }
    return items
  }
  static var hadPlaceholders = false
  struct Sample {
    let wallMS: Double
    let cpuMS: Double
  }
  static func measure(_ urls: [URL], old: Bool, log: Bool = false) -> Sample {
    autoreleasepool {
      let point = NSPoint(x: 101, y: 209)
      let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
      let wall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
      let items = old ? original(urls, at: point) : DragSource.Source.dragItems(urls, at: point)
      let took = Sample(
        wallMS: Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - wall) / 1e6,
        cpuMS: Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpu) / 1e6
      )
      precondition(items.count == urls.count)
      var visible = [Int]()
      var missing = 0
      var empty = 0
      var placeholders = 0
      var unexpected = [Int]()
      for (index, item) in items.enumerated() {
        precondition((item.item as? URL) == urls[index], "Wrong writer at index \(index)")
        let components = item.imageComponents
        if components == nil {
          missing += 1
        } else if components!.isEmpty {
          empty += 1
        } else if components!.count == 1 && components!.first?.contents is NSImage {
          visible.append(index)
        } else if components!.count == 1 && components!.first?.contents == nil {
          placeholders += 1
        } else {
          unexpected.append(index)
        }
      }
      let expected = Array(0..<(old ? urls.count : min(4, urls.count)))
      if log || !unexpected.isEmpty || visible != expected {
        print("\(old ? "old" : "new") count=\(items.count) orderedURLs=PASS imageCount=\(visible.count) firstVisibleIndices=\(visible.prefix(5)) nil=\(missing) empty=\(empty) placeholders=\(placeholders) unexpected=\(unexpected.count) wallMS=\(took.wallMS) cpuMS=\(took.cpuMS)")
        if let offset = unexpected.first {
          print("unexpected at \(offset), contents=\(String(describing: items[offset].imageComponents?.first?.contents))")
        }
        fflush(stdout)
      }
      if placeholders > 0 { hadPlaceholders = true }
      precondition(unexpected.isEmpty && visible == expected)
      return took
    }
  }
  static func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    return 0.5 * (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2])
  }
  static func describe(_ samples: [Sample], tag: String) {
    let wall = samples.map(\.wallMS).sorted()
    let p95 = wall[Int(ceil(Double(samples.count) * 0.95)) - 1]
    print(String(format: "%@ n=%d wallMS median=%.3f p95=%.3f min=%.3f max=%.3f cpuMS median=%.3f",
      tag, samples.count, median(wall), p95, wall.first!, wall.last!, median(samples.map(\.cpuMS))))
  }
  static func main() throws {
    let fileManager = FileManager.default
    let directory = fileManager.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? fileManager.removeItem(at: directory) }
    let urls = try (0..<1000).map { i in
      let url = directory.appendingPathComponent("sample-\(i * 37 % 1000).txt")
      try Data("Sample \(i)".utf8).write(to: url)
      return url
    }
    precondition(Set(urls).count == 1000)
    print("Initial calls (excluded from summary)")
    _ = measure(urls, old: false, log: true)
    _ = measure(urls, old: true, log: true)
    for count in [0, 1, 3, 4, 5] {
      _ = measure(Array(urls.prefix(count)), old: false, log: true)
    }
    var previous = [Sample](), updated = [Sample]()
    for i in 0..<24 {
      if i.isMultiple(of: 2) {
        previous.append(measure(urls, old: true))
        updated.append(measure(urls, old: false))
      } else {
        updated.append(measure(urls, old: false))
        previous.append(measure(urls, old: true))
      }
      print("pair \(i + 1) old=\(previous.last!.wallMS)ms new=\(updated.last!.wallMS)ms")
    }
    print("All URL writer and image content checks PASS")
    print(hadPlaceholders ? "Component count FAIL: invisible items include nil-content image components" : "Component count PASS: only first four have image components")
    describe(previous, tag: "old")
    describe(updated, tag: "new")
    let ratio = median(previous.map(\.wallMS)) / median(updated.map(\.wallMS))
    print(String(format: "Median speed ratio %.2fx, wall time reduction %.2f%%", ratio, (1 - 1 / ratio) * 100))
  }
}
