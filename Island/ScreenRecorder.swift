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

  enum Phase { case idle, starting, recording, saving }
  @Published private(set) var phase: Phase = .idle
  private weak var model: Model?
  private var stream: SCStream?
  private var output: SCRecordingOutput?
  private var target: URL?
  private var indicator: NSStatusItem?

  static func dimensions(_ size: CGSize) -> (width: Int, height: Int) {
    // Fit H.264's frame limits while preserving the display aspect ratio.
    let scale = min(1, 4096 / size.width, 2304 / size.height)
    return (max(2, Int(size.width * scale) / 2 * 2), max(2, Int(size.height * scale) / 2 * 2))
  }

  static func canImport(_ model: Model) -> Bool {
    !model.busy && !model.isChoosing && !model.sharing && !model.translating &&
      !model.renaming && model.archiveScreen == nil && model.outcome == nil
  }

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
        let pixels = CGFloat(filter.pointPixelScale)
        let area = mode == .region ? config.sourceRect : filter.contentRect
        let size = Self.dimensions(CGSize(width: area.width * pixels, height: area.height * pixels))
        config.width = size.width
        config.height = size.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.showsCursor = true
        config.capturesAudio = audio
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = false
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = Date.now.formatted(.dateTime.year().month(.twoDigits).day().hour().minute().second()
          .locale(Locale(identifier: "zh_CN"))).replacingOccurrences(of: ":", with: "-")
        let url = folder.appendingPathComponent("录屏-\(stamp)-\(UUID().uuidString.prefix(6)).mp4")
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
      } catch { finish(error: "录屏启动失败，" + error.localizedDescription) }
    }
  }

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
      guard output === recordingOutput else { return }
      finish(error: nil)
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
    if recorder.phase == .idle {
      Menu {
        ForEach(ScreenRecorder.Mode.allCases, id: \.self) { mode in
          Menu(mode.rawValue) {
            Button("静音录制") { recorder.start(model, mode: mode, audio: false) }
            Button("录制系统声音") { recorder.start(model, mode: mode, audio: true) }
          }
        }
      } label: {
        Image(systemName: "record.circle").font(.system(size: 15, weight: .medium))
          .frame(width: 28, height: 28).background(Color.primary.opacity(0.06), in: Circle())
      }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("录屏 · 当前屏幕、框选区域或指定窗口").accessibilityLabel("录屏")
        .disabled(!ScreenRecorder.canImport(model))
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
