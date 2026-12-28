import AVFoundation
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum VideoTool {
  private struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
  }

  static func run(
    _ mode: String, input: URL, output: URL,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws {
    let fm = FileManager.default
    try Task.checkCancellation()
    guard input.isFileURL, output.isFileURL, fm.isReadableFile(atPath: input.path) else {
      throw Failure("无法读取原视频，请检查文件和访问权限。")
    }
    guard !fm.fileExists(atPath: output.path) else { throw Failure("目标文件已存在，请换一个文件名。") }

    // Stage beside the destination so publishing the finished movie is atomic.
    let staging = output.deletingLastPathComponent()
      .appendingPathComponent(".island-\(UUID().uuidString)", isDirectory: true)
    let temp = staging.appendingPathComponent(output.lastPathComponent)
    do {
      try fm.createDirectory(at: staging, withIntermediateDirectories: false)
    } catch {
      throw Failure("无法创建临时目录，请检查导出位置和写入权限。")
    }
    defer { try? fm.removeItem(at: staging) }

    do {
      progress(0)
      let asset = AVURLAsset(url: input)
      switch mode {
      case "audio":
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
          throw Failure("这段视频没有音轨，无法提取音频。")
        }
        try await transcode(
          asset, to: temp, type: .m4a, preset: AVAssetExportPresetAppleM4A, progress: progress)
      case "compress", "gif":
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
          throw Failure("没有找到视频画面。")
        }
        if mode == "gif" {
          try await makeGIF(asset, range: track.load(.timeRange), to: temp, progress: progress)
        } else {
          try await transcode(
            asset, to: temp, type: .mp4, preset: AVAssetExportPreset1280x720, progress: progress)
        }
      default: throw Failure("不支持这项视频操作。")
      }
      try Task.checkCancellation()
      guard renamex_np(temp.path, output.path, UInt32(RENAME_EXCL)) == 0 else {
        if errno == EEXIST { throw Failure("目标文件已存在，请换一个文件名。") }
        throw Failure("无法保存视频文件，请检查导出位置和可用空间。")
      }
      progress(1)
    } catch {
      if Task.isCancelled || error is CancellationError { throw CancellationError() }
      if let failure = error as? Failure { throw failure }
      throw Failure("视频处理失败，请检查编码格式和磁盘空间。\n\(error.localizedDescription)")
    }
  }

  private static func transcode(
    _ asset: AVAsset, to url: URL, type: AVFileType, preset: String,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws {
    try Task.checkCancellation()
    guard let session = AVAssetExportSession(asset: asset, presetName: preset),
      session.supportedFileTypes.contains(type)
    else {
      throw Failure("系统不支持转换此视频的编码格式。")
    }
    session.shouldOptimizeForNetworkUse = true
    try await export(session, to: url, as: type, progress: progress)
  }

  // Join the observer on failure too. A late callback would update the
  // progress of the next file in a batch after this export has returned.
  static func export(
    _ session: AVAssetExportSession, to url: URL, as type: AVFileType,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws {
    let updates = session.states(updateInterval: 0.2)
    let observer = Task {
      for await state in updates {
        if Task.isCancelled { return }
        if case .exporting(let value) = state {
          progress(min(0.99, max(0, value.fractionCompleted)))
        }
      }
    }
    do {
      try await session.export(to: url, as: type)
    } catch {
      observer.cancel()
      await observer.value
      throw error
    }
    observer.cancel()
    await observer.value
  }

  private static func makeGIF(
    _ asset: AVAsset, range: CMTimeRange, to url: URL,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws {
    guard range.duration.seconds.isFinite, range.duration.seconds > 0 else {
      throw Failure("无法读取视频时长。")
    }
    let duration = min(range.duration.seconds, 6)
    let count = max(1, Int((duration * 10).rounded()))
    let interval = duration / Double(count)
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 480, height: 480)
    // Large seek tolerances can repeatedly return the same keyframe.
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    guard
      let dest = CGImageDestinationCreateWithURL(
        url as CFURL, UTType.gif.identifier as CFString, count, nil)
    else { throw Failure("无法创建 GIF 文件。") }
    CGImageDestinationSetProperties(
      dest,
      [
        kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
      ] as CFDictionary)
    let properties =
      [
        kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: max(0.02, interval)]
      ] as CFDictionary
    for index in 0..<count {
      try Task.checkCancellation()
      let time = range.start + CMTime(seconds: Double(index) * interval, preferredTimescale: 600)
      let (image, _) = try await generator.image(at: time)
      CGImageDestinationAddImage(dest, image, properties)
      progress(Double(index + 1) / Double(count + 1))
    }
    try Task.checkCancellation()
    guard CGImageDestinationFinalize(dest) else { throw Failure("无法写入 GIF，请检查磁盘空间。") }
  }
}
