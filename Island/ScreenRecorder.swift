import AVFoundation
import ScreenCaptureKit
import SwiftUI

@MainActor
final class ScreenRecorder: NSObject, ObservableObject, SCRecordingOutputDelegate, SCStreamDelegate {
  enum Mode: String, CaseIterable {
    case display = "当前屏幕"
    case region = "框选区域"
    case window = "指定窗口"
  }

  enum Phase { case idle, configuring, starting, recording, saving }
  @Published private(set) var phase: Phase = .idle
  private weak var model: Model?
  private var stream: SCStream?
  private var output: SCRecordingOutput?
  private var target: URL?
  private var indicator: NSStatusItem?
  private var options: RecordingOptionsPanel?

  static func dimensions(_ size: CGSize) -> (width: Int, height: Int) {
    // Fit H.264's frame limits while preserving the display aspect ratio.
    let scale = min(1, 4096 / size.width, 2304 / size.height)
    return (max(2, Int(size.width * scale) / 2 * 2), max(2, Int(size.height * scale) / 2 * 2))
  }

  enum OutputError: LocalizedError {
    case directory, filename, unreadable, invalidRegion

    var errorDescription: String? {
      switch self {
      case .invalidRegion: return "录屏范围无效，请重新选择。"
      case .directory: return "录屏导出目录不可写，请在设置中重新选择。"
      case .filename: return "无法生成录屏文件名，请重试。"
      case .unreadable: return "录屏文件不完整，未加入暂存。请检查保存目录。"
      }
    }
  }

  // A localized date display may contain "/" (e.g. zh_CN on macOS), which
  // appendingPathComponent interprets as directories instead of one filename.
  static func outputURL(in folder: URL, date: Date = .now,
                        id: UUID = UUID()) throws -> URL {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    let name = "录屏-\(formatter.string(from: date))-\(id.uuidString.prefix(12)).mp4"
    guard folder.isFileURL else { throw OutputError.directory }
    let directory = folder.standardizedFileURL
    let manager = FileManager.default
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    guard (try directory.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true,
          manager.isWritableFile(atPath: directory.path) else { throw OutputError.directory }
    let file = directory.appendingPathComponent(name, isDirectory: false)
    guard file.deletingLastPathComponent().path == directory.path,
          !manager.fileExists(atPath: file.path) else { throw OutputError.filename }
    return file
  }

  static func validateRecording(_ file: URL) async throws {
    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard values.isRegularFile == true, (values.fileSize ?? 0) > 0 else {
      throw OutputError.unreadable
    }
    let asset = AVURLAsset(url: file)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let duration = try await asset.load(.duration)
    guard !tracks.isEmpty, duration.isNumeric, duration.seconds > 0,
          try await asset.load(.isPlayable) else { throw OutputError.unreadable }
  }

  static func canImport(_ model: Model) -> Bool {
    !model.busy && !model.isChoosing && !model.sharing && !model.translating &&
      !model.renaming && model.archiveScreen == nil && model.outcome == nil
  }

  // The first click only opens the controls. ScreenCaptureKit/permissions are
  // untouched until the user confirms a recording mode and audio setting.
  func configure(_ model: Model) {
    configure(model) { [weak self, weak model] choice in
      guard let self, let model else { return }
      self.start(model, mode: choice.mode, audio: choice.audio)
    }
  }

  private func configure(_ model: Model, confirmed: @escaping (RecordingOptionsPanel.Choice) -> Void) {
    if phase == .configuring { options?.front(); return }
    guard phase == .idle else { return }
    guard Self.canImport(model) else {
      model.present()
      model.error = "请先完成当前操作并返回暂存，再开始录屏。"
      return
    }
    guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else {
      model.present()
      model.error = "找不到要录制的显示器。"
      return
    }
    phase = .configuring
    model.isChoosing = true
    model.closePreview()
    model.hide()
    let panel = RecordingOptionsPanel(screen: screen) { [weak self, weak model] choice in
      guard let self, let model, self.phase == .configuring else { return }
      self.options = nil
      self.phase = .idle
      model.isChoosing = false
      if let choice { confirmed(choice) }
      else { model.present() }
    }
    options = panel
    panel.front()
  }

  func cancelConfiguration() { options?.cancel(nil) }

  #if INTEGRATION
  func configureFixture(_ model: Model, confirmed: @escaping (RecordingOptionsPanel.Choice) -> Void) {
    configure(model, confirmed: confirmed)
  }
  #endif

  func start(_ model: Model, mode: Mode = .display, audio: Bool) {
    guard phase == .idle else { return }
    guard Self.canImport(model) else {
      model.present()
      model.error = "请先完成当前操作并返回暂存，再开始录屏。"
      return
    }
    guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }),
      let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32
    else { model.present(); model.error = "找不到要录制的显示器。"; return }
    phase = .starting
    self.model = model
    guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
      finish(error: "请在系统设置 → 隐私与安全性 → 屏幕与系统录音中允许 Islet 后重试。")
      return
    }
    let folder = model.outputRoot
    model.error = ""
    model.closePreview()
    model.hide()
    Task {
      do {
        let config = SCStreamConfiguration()
        let filter: SCContentFilter
        if mode == .window {
          model.isChoosing = true
          defer { model.isChoosing = false }
          guard let selected = try await RecordingWindowPicker().select() else {
            finish(error: nil)
            model.present()
            return
          }
          guard selected.style == .window else {
            finish(error: "请只选择一个窗口。")
            return
          }
          filter = selected
          config.ignoreShadowsSingleWindow = true
        } else {
          var region: RecordingRegionPicker.Region?
          if mode == .region {
            model.isChoosing = true
            region = await RecordingRegionPicker().select()
            model.isChoosing = false
            guard region != nil else {
              finish(error: nil)
              model.present()
              return
            }
          }
          let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
          guard let display = content.displays.first(where: { $0.displayID == (region?.displayID ?? id) }) else {
            finish(error: "录屏失败，显示器已断开。")
            return
          }
          let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
          filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
          if let region {
            guard region.bounds.size == filter.contentRect.size else {
              finish(error: "显示器尺寸已变化，请重新框选。")
              return
            }
            config.sourceRect = region.rect
          }
        }
        try await beginCapture(filter: filter, config: config, folder: folder, mode: mode, audio: audio)
      } catch { finish(error: "录屏启动失败，" + error.localizedDescription) }
    }
  }

  private func beginCapture(filter: SCContentFilter, config: SCStreamConfiguration, folder: URL,
                            mode: Mode, audio: Bool) async throws {
    let pixels = CGFloat(filter.pointPixelScale)
    let area = mode == .region ? config.sourceRect : filter.contentRect
    guard pixels.isFinite, pixels > 0, area.width.isFinite, area.height.isFinite,
          area.width > 0, area.height > 0 else {
      throw OutputError.invalidRegion
    }
    let pixelSize = CGSize(width: area.width * pixels, height: area.height * pixels)
    guard pixelSize.width.isFinite, pixelSize.height.isFinite,
          pixelSize.width > 0, pixelSize.height > 0 else { throw OutputError.invalidRegion }
    let size = Self.dimensions(pixelSize)
    config.width = size.width
    config.height = size.height
    config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
    config.showsCursor = true
    config.capturesAudio = audio
    config.excludesCurrentProcessAudio = true
    config.captureMicrophone = false
    let url = try Self.outputURL(in: folder)
    let file = SCRecordingOutputConfiguration()
    file.outputURL = url
    file.outputFileType = .mp4
    file.videoCodecType = .h264
    let recording = SCRecordingOutput(configuration: file, delegate: self)
    let capture = SCStream(filter: filter, configuration: config, delegate: self)
    try capture.addRecordingOutput(recording)
    target = url
    stream = capture
    output = recording
    do {
      try await capture.startCapture()
      if stream === capture, phase == .starting {
        await waitForOutput(capture, during: .starting, failure: "录屏启动超时，请重试。")
      }
    }
    catch {
      guard stream === capture else { return }
      throw error
    }
  }

  #if INTEGRATION
  // The smoke harness uses the exact production setup, recording callbacks,
  // stop, MP4 validation and shelf delivery with a fixture-only filter.
  func startFixture(_ model: Model, filter: SCContentFilter, folder: URL,
                    mode: Mode, sourceRect: CGRect = .zero, audio: Bool) {
    guard phase == .idle else { return }
    phase = .starting
    self.model = model
    let config = SCStreamConfiguration()
    config.ignoreShadowsSingleWindow = mode == .window
    config.sourceRect = sourceRect
    Task {
      do {
        try await beginCapture(filter: filter, config: config, folder: folder, mode: mode, audio: audio)
      } catch { finish(error: "录屏启动失败，" + error.localizedDescription) }
    }
  }
  #endif

  nonisolated func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
    Task { @MainActor in
      guard output === recordingOutput, phase == .starting else { return }
      phase = .recording
      let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
      item.button?.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "停止录屏")
      item.button?.contentTintColor = .systemRed
      item.button?.toolTip = "正在录屏 · 点击停止并保存"
      item.button?.target = self
      item.button?.action = #selector(stop)
      indicator = item
    }
  }

  @objc func stop() {
    guard phase == .recording, let capture = stream else { return }
    phase = .saving
    indicator?.button?.isEnabled = false
    indicator?.button?.toolTip = "正在保存录屏"
    Task {
      do {
        try await capture.stopCapture()
        if stream === capture {
          await waitForOutput(capture, during: .saving, failure: "录屏保存超时，请检查保存目录。")
        }
      }
      catch {
        guard stream === capture else { return }
        guard phase == .saving else { return }
        phase = .recording
        indicator?.button?.isEnabled = true
        indicator?.button?.toolTip = "点击重试停止录屏"
        model?.present()
        model?.error = "停止录屏失败，请重试。" + error.localizedDescription
      }
    }
  }

  // stopCapture may return before the MP4 has been finalized.
  nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
    Task { @MainActor in
      guard output === recordingOutput, let file = target else { return }
      let stopped = phase == .saving
      phase = .saving
      // As soon as the output is finalized, retire the stream identity so an
      // old stop/error callback cannot finish or overwrite a new session.
      let finishedStream = stream
      stream = nil
      if !stopped, let finishedStream { Task { try? await finishedStream.stopCapture() } }
      indicator?.button?.isEnabled = false
      indicator?.button?.toolTip = "正在验证录屏文件"
      do {
        try await Self.validateRecording(file)
        guard output === recordingOutput else { return }
        finish(error: nil)
      } catch {
        guard output === recordingOutput else { return }
        finish(error: "录屏文件验证失败，" + error.localizedDescription)
      }
    }
  }

  nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
    Task { @MainActor in
      guard output === recordingOutput else { return }
      finish(error: "录屏失败，" + error.localizedDescription)
    }
  }

  nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
    Task { @MainActor in
      guard self.stream === stream else { return }
      // A system stop can still deliver a valid recording through the output delegate.
      phase = .saving
      indicator?.button?.isEnabled = false
      indicator?.button?.toolTip = "正在保存录屏"
      await waitForOutput(stream, during: .saving, failure: "录屏中断，请检查保存目录。" + error.localizedDescription)
    }
  }

  private func waitForOutput(_ capture: SCStream, during expected: Phase, failure: String) async {
    try? await Task.sleep(for: .seconds(15))
    guard stream === capture, phase == expected else { return }
    finish(error: failure)
  }

  private func finish(error: String?) {
    if let indicator { NSStatusBar.system.removeStatusItem(indicator) }
    indicator = nil
    if error != nil { stream?.stopCapture(completionHandler: nil) }
    stream = nil
    output = nil
    let file = target
    target = nil
    phase = .idle
    guard let model else { return }
    if let error {
      model.present()
      model.error = error
    } else if let file {
      Self.deliver(file, to: model)
    }
  }

  static func deliver(_ file: URL, to model: Model) {
    guard canImport(model), !model.editing, model.fileSearch == nil else {
      NSWorkspace.shared.activateFileViewerSelecting([file])
      return
    }
    model.add([file])
    model.present()
    model.showingLive = false
  }
}

struct RecordingButton: View {
  @ObservedObject var model: Model
  @ObservedObject var recorder: ScreenRecorder

  var body: some View {
    if recorder.phase == .idle || recorder.phase == .configuring {
      Button { recorder.configure(model) } label: {
        Image(systemName: "record.circle").font(.system(size: 15, weight: .medium))
          .frame(width: 28, height: 28).background(Color.primary.opacity(0.06), in: Circle())
      }.buttonStyle(.plain).fixedSize()
        .help("录屏 · 打开录制选项").accessibilityLabel("录屏")
        .disabled(recorder.phase == .idle && !ScreenRecorder.canImport(model))
    } else {
      Button { recorder.stop() } label: {
        if recorder.phase == .recording {
          Image(systemName: "stop.circle.fill").font(.system(size: 19)).foregroundStyle(.red)
        } else {
          ProgressView().controlSize(.small)
        }
      }.buttonStyle(.plain).frame(width: 28, height: 28)
        .disabled(recorder.phase != .recording).help("停止录屏并保存")
        .accessibilityLabel("停止录屏并保存")
    }
  }
}
