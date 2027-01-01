import AVFoundation
import ScreenCaptureKit
import SwiftUI
import Synchronization

// Recording delegates and stream completions can arrive in either order.
// Keep the two asynchronous controls injectable for offline lifecycle tests.
protocol RecordingStream: AnyObject {
  func startCapture(completionHandler: (@Sendable (Error?) -> Void)?)
  func stopCapture(completionHandler: (@Sendable (Error?) -> Void)?)
  func removeRecordingOutput(_ recordingOutput: SCRecordingOutput) throws
}

extension SCStream: RecordingStream {}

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

  // Resolve the weak reference only on the main actor. ScreenCaptureKit may
  // invoke its callbacks on a background thread after a session has ended.
  @MainActor private final class StreamReference {
    weak var stream: RecordingStream?
    init(_ stream: RecordingStream) { self.stream = stream }
  }

  // Delegate callbacks only need identity. Include a generation so an old
  // queued callback cannot match a new output allocated at the same address.
  private nonisolated let generation = Atomic<UInt>(0)
  private nonisolated func identity(_ object: AnyObject?) -> (UInt, ObjectIdentifier?) {
    (generation.load(ordering: .acquiring), object.map(ObjectIdentifier.init))
  }

  private var stream: RecordingStream?
  private var stopConfirmed = false
  private var output: SCRecordingOutput?
  private var target: URL?
  private var indicator: NSStatusItem?
  private var stopWarning: String?
  private var options: RecordingOptionsPanel?
  private var timeout: Duration = .seconds(15)
  private var deadline: Task<Void, Never>? { didSet { oldValue?.cancel() } }

  static func dimensions(_ size: CGSize) -> (width: Int, height: Int) {
    // Fit H.264's frame limits while preserving the display aspect ratio.
    let scale = min(1, 4096 / size.width, 2304 / size.height)
    return (max(2, Int(size.width * scale) / 2 * 2), max(2, Int(size.height * scale) / 2 * 2))
  }

  enum OutputError: LocalizedError {
    case directory, filename, unreadable, invalidRegion, missingExclusion

    var errorDescription: String? {
      switch self {
      case .invalidRegion: return "录屏范围无效，请重新选择。"
      case .missingExclusion: return "无法排除轻屿窗口，请重新选择录屏范围。"
      case .directory: return "录屏导出目录不可写，请在设置中重新选择。"
      case .filename: return "无法生成录屏文件名，请重试。"
      case .unreadable: return "录屏文件不完整，未加入暂存。请检查保存目录。"
      }
    }
  }

  // A localized date display may contain "/" (e.g. zh_CN on macOS), which
  // appendingPathComponent interprets as directories instead of one filename.
  nonisolated static func outputURL(in folder: URL, date: Date = .now,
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

  nonisolated static func validateRecording(_ file: URL) async throws {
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

  // The setup panel has just been hidden. If the on-screen query omitted
  // this process, consult its own list before creating an exclusion filter.
  static func excludedApplication(
    in applications: [SCRunningApplication],
    fallback: () async throws -> [SCRunningApplication] = { try await SCShareableContent.currentProcess.applications }
  ) async throws -> SCRunningApplication {
    let pid = ProcessInfo.processInfo.processIdentifier
    if let own = applications.first(where: { $0.processID == pid }) { return own }
    guard let own = try await fallback().first(where: { $0.processID == pid }) else {
      throw OutputError.missingExclusion
    }
    return own
  }

  // The first click only opens the controls. ScreenCaptureKit/permissions are
  // untouched until the user confirms a recording mode and audio setting.
  func configure(_ model: Model) {
    configure(model) { [weak self, weak model] choice in
      guard let self, let model else { return }
      self.start(model, mode: choice.mode, audio: choice.audio, displayID: choice.displayID)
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
      else { model.reopenPanel() }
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

  private func start(_ model: Model, mode: Mode, audio: Bool, displayID: CGDirectDisplayID?) {
    guard phase == .idle else { return }
    guard Self.canImport(model) else {
      model.present()
      model.error = "请先完成当前操作并返回暂存，再开始录屏。"
      return
    }
    guard mode != .display || RecordingOptionsPanel.isAvailable(displayID) else {
      model.present()
      model.error = "显示器已断开，请重新选择录屏范围。"
      return
    }
    phase = .starting
    self.model = model
    guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
      finish(error: "请在系统设置 → 隐私与安全性 → 屏幕与系统录音中允许轻屿后重试。")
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
        var sourceDisplay = displayID
        if mode == .window {
          model.isChoosing = true
          defer { model.isChoosing = false }
          guard let selected = try await RecordingWindowPicker().select() else {
            finish(error: nil)
            model.reopenPanel()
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
              model.reopenPanel()
              return
            }
          }
          if let region { sourceDisplay = region.displayID }
          guard let (content, ownApp) = try await prepare({
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            return (content, try await Self.excludedApplication(in: content.applications))
          }) else { return }
          guard let display = content.displays.first(where: { $0.displayID == sourceDisplay }) else {
            finish(error: "录屏失败，显示器已断开。")
            return
          }
          filter = SCContentFilter(display: display, excludingApplications: [ownApp], exceptingWindows: [])
          if let region {
            guard region.bounds.size == filter.contentRect.size else {
              finish(error: "显示器尺寸已变化，请重新框选。")
              return
            }
            config.sourceRect = region.rect
          }
        }
        try await beginCapture(filter: filter, config: config, folder: folder, mode: mode, audio: audio,
                               sourceDisplay: sourceDisplay)
      } catch { finish(error: "录屏启动失败，" + error.localizedDescription) }
    }
  }

  // A late display query or a slow export volume must never start a recording
  // after the user has already been told it failed. Pickers have no deadline.
  private func prepare<T>(_ operation: () async throws -> T) async throws -> T? {
    let request = watch("录屏启动超时，请重试。")
    do {
      let result = try await operation()
      guard deadline == request else { return nil }
      deadline = nil
      return result
    } catch {
      guard deadline == request else { return nil }
      deadline = nil
      throw error
    }
  }

  private func beginCapture(filter: SCContentFilter, config: SCStreamConfiguration, folder: URL,
                            mode: Mode, audio: Bool, sourceDisplay: CGDirectDisplayID? = nil) async throws {
    let pixels = CGFloat(filter.pointPixelScale)
    let area = mode == .region ? config.sourceRect : filter.contentRect
    if mode == .region, !RecordingRegionPicker.valid(area, in: CGRect(origin: .zero, size: filter.contentRect.size)) {
      throw OutputError.invalidRegion
    }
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
    guard let url = try await prepare({
      try await Task.detached(priority: .userInitiated) { try Self.outputURL(in: folder) }.value
    }) else { return }
    if let sourceDisplay, !RecordingOptionsPanel.isAvailable(
      sourceDisplay, matching: mode == .region ? filter.contentRect.size : nil
    ) { throw OutputError.invalidRegion }
    let file = SCRecordingOutputConfiguration()
    file.outputURL = url
    file.outputFileType = .mp4
    file.videoCodecType = .h264
    let recording = SCRecordingOutput(configuration: file, delegate: self)
    let capture = SCStream(filter: filter, configuration: config, delegate: self)
    try capture.addRecordingOutput(recording)
    startCapture(capture, recording: recording, url: url)
  }

  private func startCapture(_ capture: RecordingStream, recording: SCRecordingOutput, url: URL) {
    target = url
    generation.wrappingAdd(1, ordering: .releasing)
    stream = capture
    stopConfirmed = false
    output = recording
    watch("录屏启动超时，请重试。")
    capture.startCapture { [weak self, reference = StreamReference(capture)] error in
      Task { @MainActor in
        guard let capture = reference.stream else { return }
        guard let self, self.stream === capture, !self.stopConfirmed else {
          // A previously timed-out start may have taken effect after stopCapture.
          if error == nil { capture.stopCapture(completionHandler: nil) }
          return
        }
        // A delayed startup failure is also terminal while the user retries
        // a stop after an unconfirmed start timed out.
        if let error {
          self.stopConfirmed = true
          self.finish(error: "录屏启动失败，" + error.localizedDescription)
        }
      }
    }
  }

  #if INTEGRATION
  var stopIndicatorEnabled: Bool { indicator?.button?.isEnabled == true }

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

  func startFixture(_ model: Model, stream: RecordingStream, timeout: Duration,
                    resolveURL: () async throws -> URL) async throws -> SCRecordingOutput? {
    precondition(phase == .idle)
    phase = .starting
    self.timeout = timeout
    self.model = model
    guard let url = try await prepare(resolveURL) else { return nil }
    let file = SCRecordingOutputConfiguration()
    file.outputURL = url
    let recording = SCRecordingOutput(configuration: file, delegate: self)
    startCapture(stream, recording: recording, url: url)
    return recording
  }
  #endif

  nonisolated func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
    let id = identity(recordingOutput)
    Task { @MainActor in
      guard identity(output) == id, phase == .starting else { return }
      showStop()
    }
  }

  private func showStop(warning: String? = nil) {
    deadline = nil
    phase = .recording
    let item = indicator ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "停止录屏")
    item.button?.contentTintColor = .systemRed
    item.button?.toolTip = warning == nil ? "正在录屏 · 点击停止并保存" : "录屏可能仍在进行 · 点击重试停止"
    item.button?.isEnabled = true
    item.button?.target = self
    item.button?.action = #selector(stop)
    indicator = item
    if let warning {
      stopWarning = warning
      model?.present()
      model?.error = warning
    }
  }

  private func clearStopWarning() {
    if let stopWarning, model?.error == stopWarning { model?.error = "" }
    stopWarning = nil
  }

  @objc func stop() {
    guard phase == .recording, let capture = stream else { return }
    requestStop(capture, request: waitForSave())
  }

  @discardableResult
  private func waitForSave(_ failure: String = "录屏保存超时，请检查保存目录。") -> Task<Void, Never> {
    if stopConfirmed { clearStopWarning() }
    phase = .saving
    indicator?.button?.isEnabled = false
    indicator?.button?.toolTip = "正在保存录屏"
    return watch(failure)
  }

  private func requestStop(_ capture: RecordingStream, request: Task<Void, Never>?) {
    capture.stopCapture { [weak self, reference = StreamReference(capture)] error in
      Task { @MainActor in
        guard let self, let capture = reference.stream, self.stream === capture,
              !self.stopConfirmed else { return }
        if let error {
          guard let request, self.deadline == request else { return }
          self.showStop(warning: "停止录屏失败，请重试。" + error.localizedDescription)
        } else {
          // A delayed success from an earlier stop still ends this stream.
          self.stopConfirmed = true
          self.waitForSave()
        }
      }
    }
  }

  // stopCapture may return before the MP4 has been finalized.
  nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
    let id = identity(recordingOutput)
    Task { @MainActor in
      guard identity(output) == id, let file = target, let finishedStream = stream else { return }
      clearStopWarning()
      let stopped = phase == .saving
      phase = .saving
      // As soon as the output is finalized, retire the stream identity so an
      // old stop/error callback cannot finish or overwrite a new session.
      stream = nil
      if !stopped { finishedStream.stopCapture(completionHandler: nil) }
      indicator?.button?.isEnabled = false
      indicator?.button?.toolTip = "正在验证录屏文件"
      watch("录屏文件验证超时，请检查保存目录。")
      do {
        try await Self.validateRecording(file)
        guard identity(output) == id else { return }
        finish(error: nil)
      } catch {
        guard identity(output) == id else { return }
        finish(error: "录屏文件验证失败，" + error.localizedDescription)
      }
    }
  }

  nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
    let id = identity(recordingOutput)
    Task { @MainActor in
      guard identity(output) == id, stream != nil else { return }
      if !stopConfirmed { stream?.stopCapture(completionHandler: nil) }
      stream = nil
      finish(error: "录屏失败，" + error.localizedDescription)
    }
  }

  nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
    let id = identity(stream)
    Task { @MainActor in
      guard let current = self.stream, identity(current) == id else { return }
      streamStopped(current, error: error)
    }
  }

  func streamStopped(_ capture: RecordingStream, error: Error) {
    guard stream === capture, !stopConfirmed else { return }
    // A system stop can still deliver a valid recording through the output delegate.
    stopConfirmed = true
    waitForSave("录屏中断，请检查保存目录。" + error.localizedDescription)
  }

  // Arm before calling ScreenCaptureKit. Its completion itself may never arrive.
  // Replacing a deadline cancels the old task and invalidates its callbacks.
  @discardableResult
  private func watch(_ failure: String) -> Task<Void, Never> {
    let task = Task { [weak self, timeout] in
      do { try await Task.sleep(for: timeout) } catch { return }
      guard !Task.isCancelled else { return }
      self?.finish(error: failure)
    }
    deadline = task
    return task
  }

  private func finish(error: String?) {
    deadline = nil
    if error != nil, !stopConfirmed, let stream, let output {
      do {
        try stream.removeRecordingOutput(output)
      } catch {
        // A timed-out start or stop can still be writing. Keep the controls
        // live even if the recovery stop itself also fails or never returns.
        showStop(warning: "无法确认录屏已停止，可能仍在录制。请点击红色停止按钮重试。")
        requestStop(stream, request: nil)
        return
      }
      stream.stopCapture(completionHandler: nil)
    }
    if let indicator { NSStatusBar.system.removeStatusItem(indicator) }
    indicator = nil
    clearStopWarning()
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
    if recorder.phase == .idle && !model.profile.toolVisible(.recording) {
      EmptyView()
    } else if recorder.phase == .idle || recorder.phase == .configuring {
      Button { recorder.configure(model) } label: {
        IslandToolGlyph(symbol: "record.circle")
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
        .disabled(recorder.phase != .recording).help(StatusAction.recording.title(recorder.phase))
        .accessibilityLabel(StatusAction.recording.title(recorder.phase))
    }
  }
}
