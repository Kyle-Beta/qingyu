// Standalone macOS graphical-session benchmark.
// mkdir -p .build
// swiftc -O -whole-module-optimization -num-threads 4 -swift-version 5 -target "$(uname -m)-apple-macos15" -D INTEGRATION Island/*.swift Tests/IdleBench.swift -o .build/idle-bench
// .build/idle-bench
//
// A hidden panel and two private pasteboards exercise the real drop callbacks,
// shelf, and clipboard history. The timers mirror the inactive panel cadence
// without starting Desktop, activating a window or registering event monitors.
// CPU is process time divided by uptime. Resident size is a point sample,
// including AppKit and shared pages. Neither metric measures battery drain.
import AppKit
import Darwin
import Foundation

private struct Sample {
  let wall = ProcessInfo.processInfo.systemUptime
  let cpu = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e9
  let rss: Double
  init() {
    var info = mach_task_basic_info()
    var n = mach_msg_type_number_t(
      MemoryLayout<mach_task_basic_info>.stride / MemoryLayout<integer_t>.stride)
    let result = withUnsafeMutablePointer(to: &info) { ptr in
      ptr.withMemoryRebound(to: integer_t.self, capacity: Int(n)) {
        task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &n)
      }
    }
    precondition(result == KERN_SUCCESS)
    rss = Double(info.resident_size) / 1048576.0
  }
}

@main @MainActor
enum IdleBench {
  static func main() async throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let files = (0..<8).map { folder.appendingPathComponent("benchmark-\($0).txt") }
    for url in files { try Data("sample".utf8).write(to: url) }
    let dragBoard = NSPasteboard.withUniqueName()
    let clipBoard = NSPasteboard.withUniqueName()
    defer {
      dragBoard.releaseGlobally()
      clipBoard.releaseGlobally()
    }
    precondition(dragBoard.writeObjects(files as [NSURL]))
    let history = ClipHistory(board: clipBoard)
    let model = Model()
    let area = DropArea(model: model)
    let panel = IslandPanel(
      contentRect: area.frame, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.model = model
    panel.contentView = area
    area.layoutSubtreeIfNeeded()
    let drag = IdleFixtureDrag(dragBoard)
    let clock = IdlePolls()
    let clipTimer = Timer(timeInterval: 0.3, repeats: true) { _ in
      MainActor.assumeIsolated {
        clock.clips += 1
        history.poll()
      }
    }
    clipTimer.tolerance = 0.045
    let dragTimer = Timer(timeInterval: 0.65, repeats: true) { _ in
      MainActor.assumeIsolated {
        clock.drags += 1
        _ = NSEvent.pressedMouseButtons
      }
    }
    dragTimer.tolerance = 0.14
    for timer in [clipTimer, dragTimer] { RunLoop.main.add(timer, forMode: .common) }
    defer {
      clipTimer.invalidate()
      dragTimer.invalidate()
    }

    func cycle() {
      autoreleasepool {
        precondition(area.draggingEntered(drag) == .copy && model.hover)
        for _ in 0..<8 { precondition(area.draggingUpdated(drag) == .copy) }
        precondition(area.prepareForDragOperation(drag))
        precondition(area.performDragOperation(drag))
        area.draggingEnded(drag)
        precondition(!model.hover && model.files == files)
        model.clearPage()
        model.undoClear()
        precondition(model.files == files)
        model.remove(Set(model.entries.map(\.id)))
        precondition(model.empty && model.files.isEmpty && !panel.isVisible)
      }
    }
    func report(_ phase: String, from start: Sample) {
      let now = Sample()
      let elapsed = now.wall - start.wall
      print(
        String(
          format:
            "%@ elapsed=%.2fs cpu=%.5fs (%.3f%% of one core) rss=%.2f MiB delta=%+.2f MiB clipTicks=%d dragTicks=%d",
          phase, elapsed, now.cpu - start.cpu, 100 * (now.cpu - start.cpu) / elapsed,
          now.rss, now.rss - start.rss, clock.clips, clock.drags))
      fflush(stdout)
    }
    for _ in 0..<20 { cycle() }
    try await Task.sleep(for: .seconds(2))
    clock.clips = 0
    clock.drags = 0
    let first = Sample()
    for i in 1...4 {
      try await Task.sleep(for: .seconds(30))
      report("idle-\(i)", from: first)
    }
    precondition(
      clock.clips >= 200 && clock.drags >= 90 && history.items.isEmpty,
      "Insufficient idle ticks. Keep the Mac awake during the measurement.")
    let beforeStress = Sample()
    for round in 1...5 {
      let start = Sample()
      for _ in 0..<50 {
        for _ in 0..<10 { cycle() }
        try await Task.sleep(for: .milliseconds(10))
      }
      try await Task.sleep(for: .seconds(1))
      report("stress-\(round) 500 drops", from: start)
    }
    let end = Sample()
    try await Task.sleep(for: .seconds(10))
    report("settled", from: end)
    report("all stress including cooldown", from: beforeStress)
    precondition(history.items.isEmpty && !panel.isVisible)
    print("PASS · 2500 synthetic drops, 20000 updates, 2500 clear/undo cycles")
  }
}

@MainActor
private final class IdlePolls {
  var clips = 0
  var drags = 0
}

@MainActor private final class IdleFixtureDrag: NSObject, NSDraggingInfo {
  init(_ pb: NSPasteboard) { draggingPasteboard = pb }
  let draggingPasteboard: NSPasteboard
  var draggingDestinationWindow: NSWindow? { nil }
  var draggingSourceOperationMask: NSDragOperation { .copy }
  var draggingLocation: NSPoint { NSPoint(x: 245, y: 190) }
  var draggedImageLocation: NSPoint { draggingLocation }
  nonisolated var draggedImage: NSImage? { nil }
  var draggingSource: Any? { nil }
  var draggingSequenceNumber: Int { 1 }
  func slideDraggedImage(to: NSPoint) {}
  nonisolated override func namesOfPromisedFilesDropped(atDestination: URL) -> [String]? { nil }
  var draggingFormation: NSDraggingFormation = .none
  var animatesToDestination: Bool = false
  var numberOfValidItemsForDrop: Int = 1
  func enumerateDraggingItems(
    options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
    searchOptions: [NSPasteboard.ReadingOptionKey: Any],
    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
  ) {}
  var springLoadingHighlight: NSSpringLoadingHighlight { .none }
  func resetSpringLoading() {}
}
