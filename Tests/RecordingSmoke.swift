// Opt-in native smoke: records only its own generated window, never the user's
// screen or microphone. Run with screen-recording access already granted:
// swiftc -swift-version 5 -target arm64-apple-macos15 -D INTEGRATION Island/*.swift Tests/RecordingSmoke.swift -o /tmp/islet-recording-smoke
// /tmp/islet-recording-smoke
import AVFoundation
import ScreenCaptureKit
import SwiftUI

@main @MainActor
struct RecordingSmoke {
  static func main() async throws {
    guard CGPreflightScreenCaptureAccess() else {
      print("SKIP · ScreenCaptureKit access not granted; no permission request made")
      exit(77)
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    app.finishLaunching()
    guard let screen = NSScreen.main else { throw NSError(domain: "fixture display missing", code: 1) }
    let rect = CGRect(x: screen.visibleFrame.midX - 160, y: screen.visibleFrame.midY - 120, width: 320, height: 240)
    let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.level = .floating
    window.isOpaque = true
    window.backgroundColor = .systemBlue
    window.isReleasedWhenClosed = false
    window.title = "Islet Recording QA Fixture"
    let label = NSTextField(labelWithString: "SYNTHETIC RECORDING QA")
    label.font = .systemFont(ofSize: 18, weight: .bold)
    label.textColor = .white
    label.frame = CGRect(x: 8, y: 102, width: 304, height: 30)
    window.contentView?.addSubview(label)
    window.sharingType = .readOnly
    window.makeKeyAndOrderFront(nil)
    app.activate()
    defer { window.close() }

    try await Task.sleep(for: .seconds(1))
    let contents = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    guard let fixture = contents.windows.first(where: { $0.windowID == UInt32(window.windowNumber) &&
        $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier }),
        let displayNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32,
        let display = contents.displays.first(where: { $0.displayID == displayNumber }) else {
      throw NSError(domain: "fixture window not available in ScreenCaptureKit", code: 2)
    }
    let own = try await ScreenRecorder.excludedApplication(in: contents.applications)
    let fromProcess = try await ScreenRecorder.excludedApplication(in: [])
    precondition(own.processID == ProcessInfo.processInfo.processIdentifier && fromProcess.processID == own.processID)
    print("PASS · recording exclusion resolves the same process with and without the window list")

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("Islet-Recording-QA-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    for mode in ScreenRecorder.Mode.allCases {
      let recorder = ScreenRecorder()
      let model = Model()
      let folder = root.appendingPathComponent(mode.rawValue, isDirectory: true)
      // In display and region modes explicitly include only the QA window.
      // Real desktop windows, the dock, and desktop background are excluded.
      let filter = mode == .window ? SCContentFilter(desktopIndependentWindow: fixture)
        : SCContentFilter(display: display, including: [fixture])
      filter.includeMenuBar = false
      let region = CGRect(x: (filter.contentRect.width - 200) / 2,
                          y: (filter.contentRect.height - 160) / 2, width: 200, height: 160)
      recorder.startFixture(model, filter: filter, folder: folder, mode: mode,
                            sourceRect: mode == .region ? region : .zero, audio: false)
      for _ in 0..<180 {
        if recorder.phase != .starting { break }
        try await Task.sleep(for: .milliseconds(100))
      }
      guard recorder.phase == .recording else {
        throw NSError(domain: "录屏未成功启动: " + model.error, code: 3)
      }
      for index in 1...6 {
        label.stringValue = "SYNTHETIC QA FRAME " + String(index)
        window.backgroundColor = index.isMultiple(of: 2) ? .systemBlue : .systemPurple
        window.display()
        try await Task.sleep(for: .milliseconds(200))
      }
      recorder.stop()
      for _ in 0..<180 {
        if recorder.phase != .saving { break }
        try await Task.sleep(for: .milliseconds(100))
      }
      guard recorder.phase == .idle, model.error.isEmpty, let file = model.entries.last?.url else {
        throw NSError(domain: "录屏未保存到暂存: " + model.error, code: 4)
      }
      try await ScreenRecorder.validateRecording(file)
      let asset = AVURLAsset(url: file)
      let track = try await asset.loadTracks(withMediaType: .video).first!
      let formats = try await track.load(.formatDescriptions)
      precondition(formats.first.map(CMFormatDescriptionGetMediaSubType) == kCMVideoCodecType_H264)
      precondition(file.deletingLastPathComponent().path == folder.path)
      let audio = try await asset.loadTracks(withMediaType: .audio)
      precondition(audio.isEmpty)
      let duration = try await asset.load(.duration).seconds
      let size = try await track.load(.naturalSize)
      let source = mode == .region ? region : filter.contentRect
      let scale = CGFloat(filter.pointPixelScale)
      let expected = ScreenRecorder.dimensions(CGSize(width: source.width * scale, height: source.height * scale))
      precondition(size == CGSize(width: expected.width, height: expected.height))
      print("PASS · \(mode.rawValue): \(duration)s, \(size.width)x\(size.height), H.264 MP4, no audio, same output folder, shelf delivered")
    }
  }
}
