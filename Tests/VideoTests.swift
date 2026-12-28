// swiftc -swift-version 5 Island/Video.swift Tests/VideoTests.swift -o /tmp/video-tests && /tmp/video-tests
import AVFoundation
import ImageIO
import Synchronization

@main
struct VideoTests {
  static func main() async throws {
    let manager = FileManager.default
    let folder = manager.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: folder) }
    func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    let silent = file("silent.mov")
    let source = file("测试🎥.mov")
    try await makeMovie(silent)
    try await addAudio(silent, audio: file("tone.caf"), output: source)
    print("Generated 7s video fixture")
    let audio = file("音频.m4a")
    let mp4 = file("压缩.mp4")
    let gif = file("开头.gif")
    for (mode, output) in [("audio", audio), ("compress", mp4), ("gif", gif)] {
      let progress = Mutex([Double]())
      try await VideoTool.run(mode, input: source, output: output) { fraction in
        progress.withLock { $0.append(fraction) }
      }
      let values = progress.withLock { $0 }
      precondition(values.first == 0 && values.last == 1 && values == values.sorted())
      print(mode, "OK")
    }
    for path in [audio, mp4] {
      let asset = AVURLAsset(url: path)
      let duration = try await asset.load(.duration).seconds
      let audioTracks = try await asset.loadTracks(withMediaType: .audio)
      let videoTracks = try await asset.loadTracks(withMediaType: .video)
      precondition(abs(duration - 7) < 0.2 && audioTracks.count == 1)
      precondition(videoTracks.count == (path == audio ? 0 : 1))
    }
    let frames = CGImageSourceCreateWithURL(gif as CFURL, nil)!
    precondition(CGImageSourceGetCount(frames) == 60)
    let first = CGImageSourceCreateImageAtIndex(frames, 0, nil)!
    let last = CGImageSourceCreateImageAtIndex(frames, 59, nil)!
    precondition(max(first.width, first.height) <= 480 && first.height > first.width)
    precondition(first.dataProvider!.data! as Data != last.dataProvider!.data! as Data)
    let signatures = Set(
      (0..<60).map { index in
        let frame = CGImageSourceCreateImageAtIndex(frames, index, nil)!
        return (frame.dataProvider!.data! as Data).hashValue
      })
    print("GIF distinct frames", signatures.count)
    precondition(signatures.count > 40)
    let props = CGImageSourceCopyPropertiesAtIndex(frames, 0, nil)! as! [CFString: Any]
    let details = props[kCGImagePropertyGIFDictionary] as! [CFString: Any]
    precondition(details[kCGImagePropertyGIFDelayTime] as? Double == 0.1)
    print("Duration, tracks, GIF dimensions, orientation, frame content and timing OK")

    let missing = file("missing.m4a")
    do {
      try await VideoTool.run("audio", input: silent, output: missing) { _ in }
      fatalError("Silent movie should have failed")
    } catch { precondition(error.localizedDescription.contains("音轨")) }
    precondition(!manager.fileExists(atPath: missing.path))
    let original = try Data(contentsOf: audio)
    do {
      try await VideoTool.run("audio", input: source, output: audio) { _ in }
      fatalError("Existing destination should have failed")
    } catch { precondition(error.localizedDescription.contains("已存在")) }
    let unchanged = try Data(contentsOf: audio)
    precondition(unchanged == original)
    // Cancel after creating the real export session, without racing a fast
    // encoder or depending on the cadence of its progress notifications.
    let aborted = file("cancel.mp4")
    let returned = Mutex(false)
    do {
      try await Task.detached {
        let asset = AVURLAsset(url: source)
        let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset1280x720)!
        withUnsafeCurrentTask { $0?.cancel() }
        try await VideoTool.export(session, to: aborted, as: .mp4) { _ in
          precondition(!returned.withLock { $0 }, "Export progress arrived after cancellation")
        }
      }.value
      preconditionFailure("An interrupted export must throw CancellationError")
    } catch is CancellationError {}
    returned.withLock { $0 = true }
    precondition(!manager.fileExists(atPath: aborted.path))
    print("Cancelled AVAssetExportSession and terminated progress observation OK")

    let cancelled = file("cancel.gif")
    do {
      try await Task.detached {
        try await VideoTool.run("gif", input: source, output: cancelled) { value in
          if value > 0.05 { withUnsafeCurrentTask { $0?.cancel() } }
        }
      }.value
      fatalError("Task was not cancelled")
    } catch is CancellationError {}
    precondition(!manager.fileExists(atPath: cancelled.path))
    let names = try manager.contentsOfDirectory(atPath: folder.path)
    precondition(!names.contains(where: { $0.hasPrefix(".island-") }))
    print("No audio, existing file, cancellation and cleanup OK")
  }

  private static func makeMovie(_ url: URL) async throws {
    let width = 640
    let height = 360
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let video = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
      ])
    video.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(height), ty: 0)
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: video,
      sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
      ])
    writer.add(video)
    guard writer.startWriting() else { throw writer.error! }
    writer.startSession(atSourceTime: .zero)
    for index in 0..<70 {
      while !video.isReadyForMoreMediaData {
        if let error = writer.error { throw error }
        try await Task.sleep(nanoseconds: 1_000_000)
      }
      var buffer: CVPixelBuffer?
      CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
      let frame = buffer!
      CVPixelBufferLockBaseAddress(frame, [])
      let base = CVPixelBufferGetBaseAddress(frame)!
      let row = CVPixelBufferGetBytesPerRow(frame)
      for y in 0..<height {
        let pixels = base.advanced(by: y * row).assumingMemoryBound(to: UInt32.self)
        pixels.update(
          repeating: 0xff00_0000 | UInt32(index * 3) << 16 | UInt32(y % 256), count: width)
      }
      CVPixelBufferUnlockBaseAddress(frame, [])
      guard adaptor.append(frame, withPresentationTime: CMTime(value: Int64(index), timescale: 10))
      else { throw writer.error! }
    }
    video.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: 7, timescale: 1))
    await writer.finishWriting()
    if let error = writer.error { throw error }
  }

  private static func addAudio(_ silent: URL, audio: URL, output: URL) async throws {
    do {
      let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
      let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 7 * 44_100)!
      pcm.frameLength = pcm.frameCapacity
      let data = pcm.floatChannelData![0]
      for i in 0..<Int(pcm.frameLength) { data[i] = Float(0.1 * sin(Double(i) * 0.1)) }
      let sound = try AVAudioFile(forWriting: audio, settings: format.settings)
      try sound.write(from: pcm)
    }
    let mix = AVMutableComposition()
    for (source, kind) in [(silent, AVMediaType.video), (audio, .audio)] {
      let asset = AVURLAsset(url: source)
      let track = try await asset.loadTracks(withMediaType: kind)[0]
      let destination = mix.addMutableTrack(
        withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid)!
      destination.preferredTransform = try await track.load(.preferredTransform)
      try destination.insertTimeRange(
        CMTimeRange(start: .zero, duration: CMTime(value: 7, timescale: 1)),
        of: track, at: .zero)
    }
    let session = AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetPassthrough)!
    try await session.export(to: output, as: .mov)
  }
}
