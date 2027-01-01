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
    // The allocator's count and the change in physical footprint overlap.
    // Show them separately, never add them to estimate freed RAM.
    var allocatorBytes: UInt64 = 0
    var filterCacheReleased = false

    var comparison: String {
      guard before != nil || after != nil else { return "暂时无法读取内存占用" }
      return (before.map(MemoryCleanup.size) ?? "无法读取") + " → "
        + (after.map(MemoryCleanup.size) ?? "无法读取")
    }

    var summary: String {
      guard let before, let after else { return "净变化未知" }
      guard let delta = MemoryCleanup.difference(before, after) else { return "占用基本不变" }
      return (before > after ? "净减 " : "净增 ") + delta
    }

    var notice: String {
      let count = thumbnails + recognitions + (filterCacheReleased ? 1 : 0)
      let action = count > 0 ? "已清 \(count) 项" : "无闲置缓存"
      return action + " · " + summary
    }

    var cacheSummary: String {
      var items = [String]()
      if thumbnails > 0 { items.append("\(thumbnails) 张缩略图") }
      if recognitions > 0 { items.append("\(recognitions) 条截图搜索缓存") }
      if filterCacheReleased { items.append("贴图滤镜缓存") }
      let caches = items.isEmpty ? "没有闲置的缩略图或截图搜索缓存。" : "已清理 " + items.joined(separator: "、") + "。"
      guard allocatorBytes > 0 else { return caches + "分配器本次未回收空闲内存。" }
      let size = allocatorBytes < (1 << 20) / 10 ? "不足 0.1 MB" : MemoryCleanup.size(allocatorBytes)
      return caches + "分配器回收了 \(size) 空闲内存。"
    }
  }

  private(set) var running = false
  private(set) var last: Report?
  private(set) var showingResult = false
  @ObservationIgnored private var dismissal: Task<Void, Never>?

  nonisolated private static func tenths(_ bytes: UInt64) -> Int64 {
    Int64((Double(bytes) * 10 / 1_048_576).rounded(.toNearestOrEven))
  }

  nonisolated private static func format(tenths: Int64) -> String {
    "\(tenths / 10).\(tenths % 10) MB"
  }

  nonisolated static func size(_ bytes: UInt64) -> String {
    format(tenths: tenths(bytes))
  }

  // Ignore sub-0.1 MB fluctuations and match the precision of the displayed readings.
  nonisolated static func difference(_ before: UInt64, _ after: UInt64) -> String? {
    guard max(before, after) - min(before, after) > (1 << 20) / 10 else { return nil }
    return format(tenths: abs(tenths(before) - tenths(after)))
  }

  func dismissResult() {
    dismissal?.cancel()
    dismissal = nil
    showingResult = false
  }

  func start(_ model: Model, onFinish: ((Report) -> Void)? = nil) {
    guard !running, !model.memoryExits.running else { return }
    model.memoryExits.dismissResult()
    dismissResult()
    running = true
    let before = SystemMemory.footprint()
    let (thumbnails, recognitions, filterCacheReleased) = autoreleasepool {
      (model.releaseIdleThumbnails(), model.releaseIdleSearchCache(), PinnedPictures.releaseFilterCache())
    }
    let release = model.thumbnailRelease
    Task { [self] in
      // Let AppKit drain its autorelease pool and SwiftUI retire the old views
      // before asking all malloc zones to return unused pages on a worker.
      await release?.value
      try? await Task.sleep(for: .milliseconds(100))
      let (allocatorBytes, after) = await Task.detached(priority: .utility) {
        let bytes = malloc_zone_pressure_relief(nil, 0)
        return (UInt64(bytes), SystemMemory.footprint())
      }.value
      let report = Report(before: before, after: after, thumbnails: thumbnails,
                          recognitions: recognitions, allocatorBytes: allocatorBytes,
                          filterCacheReleased: filterCacheReleased)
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
