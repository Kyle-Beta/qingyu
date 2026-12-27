import Darwin
import Foundation
import Observation

/// Only discard derived data. The allocator can return additional free pages
/// even when the app has no thumbnails. Neither measurement includes other apps.
@MainActor @Observable
final class MemoryCleanup {
  struct Report: Equatable {
    let before: UInt64?
    let after: UInt64?
    let thumbnails: Int
    let recognitions: Int

    var comparison: String {
      guard let before, let after else { return "暂时无法读取内存占用" }
      return MemoryCleanup.size(before) + " → " + MemoryCleanup.size(after)
    }

    var summary: String {
      guard let before, let after else { return "已完成清理" }
      // Report only changes at least as large as one displayed decimal place.
      guard before > after, before - after >= (1 << 20) / 10 else { return "占用未明显下降" }
      return "占用减少 " + MemoryCleanup.size(before - after)
    }

    var cacheSummary: String {
      var items = [String]()
      if thumbnails > 0 { items.append("\(thumbnails) 张缩略图") }
      if recognitions > 0 { items.append("\(recognitions) 条截图搜索缓存") }
      return items.isEmpty ? "没有闲置的缩略图或截图搜索缓存。" : "已清理 " + items.joined(separator: "和") + "。"
    }
  }

  private(set) var running = false
  private(set) var last: Report?
  private(set) var showingResult = false
  @ObservationIgnored private var dismissal: Task<Void, Never>?

  nonisolated static func size(_ bytes: UInt64) -> String {
    String(format: "%.1f MB", Double(bytes) / 1_048_576)
  }

  func dismissResult() {
    dismissal?.cancel()
    dismissal = nil
    showingResult = false
  }

  func start(_ model: Model, onFinish: ((Report) -> Void)? = nil) {
    guard !running else { return }
    dismissResult()
    running = true
    let before = SystemMemory.footprint()
    let thumbnails = model.releaseIdleThumbnails()
    let release = model.thumbnailRelease
    let recognitions = model.releaseIdleSearchCache()
    Task { [self] in
      // Let AppKit drain its autorelease pool and SwiftUI retire the old views
      // before asking all malloc zones to return unused pages on a worker.
      try? await Task.sleep(for: .milliseconds(100))
      await release?.value
      let after = await Task.detached(priority: .utility) {
        _ = malloc_zone_pressure_relief(nil, 0)
        return SystemMemory.footprint()
      }.value
      let report = Report(before: before, after: after, thumbnails: thumbnails, recognitions: recognitions)
      last = report
      running = false
      showingResult = true
      dismissal = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(6)) } catch { return }
        self?.showingResult = false
      }
      onFinish?(report)
    }
  }
}
