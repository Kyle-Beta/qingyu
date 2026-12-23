import AppKit
import SwiftUI
import Translation
import Vision

@MainActor
final class IslandCapture: ObservableObject {
  @Published private(set) var selecting = false
  @Published private(set) var image: URL?
  @Published private(set) var text = ""
  @Published private(set) var reading = false
  @Published private(set) var failed = false
  private var selection: Task<Void, Never>?
  private var recognition: Task<Void, Never>?
  private var editor: SnipCapture?

  let pictures = PinnedPictures()

  func pinClipboard(_ model: Model) {
    guard let image = NSImage(pasteboard: .general), pictures.pin(image) else {
      model.present()
      model.error = "剪贴板中没有可贴出的图片。"
      return
    }
    model.hide()
  }

  func start(_ model: Model, pin: Bool = false) {
    guard !selecting, !model.busy, !model.isChoosing, !model.sharing, !model.translating,
      model.archiveScreen == nil else { return }
    guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
      model.present()
      model.error = "请在系统设置 → 隐私与安全性 → 屏幕录制中允许Islet，重新打开后再试。"
      return
    }
    selecting = true
    model.isChoosing = true
    model.closePreview()
    model.hide()
    let target = model.scratch.appendingPathComponent("截图-" + UUID().uuidString.prefix(8) + ".png")
    selection = Task { [weak model] in
      guard let model else { return }
      var showPanel = true
      defer {
        editor = nil
        selection = nil
        selecting = false
        model.isChoosing = false
        if showPanel && !Task.isCancelled { model.present() }
      }
      do {
        try await Task.sleep(for: .milliseconds(180))
        let picker = SnipCapture(preferPin: pin, folder: model.outputRoot)
        editor = picker
        guard let edited = try await picker.capture() else {
          showPanel = false
          return
        }
        try Task.checkCancellation()
        switch edited.destination {
        case .shelf:
          try FileManager.default.createDirectory(at: model.scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
          try edited.data.write(to: target, options: .atomic)
          // Dismiss a previous export only on success, keeping its source entries.
          model.outcome = nil
          receive(target, model: model)
          model.showingLive = false
        case .pin:
          defer { try? FileManager.default.removeItem(at: target) }
          guard let image = NSImage(data: edited.data), pictures.pin(image) else {
            model.error = "未能贴出截图，请重试。"
            return
          }
          showPanel = false
        case .copy:
          defer { try? FileManager.default.removeItem(at: target) }
          guard ScreenshotMarkup.copy(edited.data) else {
            model.error = "无法复制截图，请重试。"
            return
          }
          showPanel = false
        case .save(let url):
          try edited.data.write(to: url, options: .atomic)
          try? FileManager.default.removeItem(at: target)
          showPanel = false
        }
      } catch {
        try? FileManager.default.removeItem(at: target)
        if !Task.isCancelled { model.error = "截图失败，" + error.localizedDescription }
      }
    }
  }

  func receive(_ url: URL, model: Model, systemFile: Bool = false) {
    guard !model.busy, model.outcome == nil,
      systemFile || url.deletingLastPathComponent().standardizedFileURL.path == model.scratch.standardizedFileURL.path
    else { return }
    resetOCR()
    model.add([url])
    image = url
    recognizeImage(at: url)
  }

  func renamed(to url: URL) {
    guard image != nil else { return }
    image = url
    if reading {
      recognition?.cancel()
      recognizeImage(at: url)
    }
  }

  private func recognizeImage(at url: URL) {
    reading = true
    recognition = Task { [weak self] in
      do {
        let result = try await Self.recognize(url)
        guard !Task.isCancelled else { return }
        self?.text = result
      } catch {
        guard !Task.isCancelled else { return }
        self?.failed = true
      }
      self?.reading = false
    }
  }

  nonisolated static func recognize(_ url: URL) async throws -> String {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["zh-Hans", "en-US", "zh-Hant"]
    request.usesLanguageCorrection = true
    try Task.checkCancellation()
    try VNImageRequestHandler(url: url, options: [:]).perform([request])
    try Task.checkCancellation()
    return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
      .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func copyText(to board: NSPasteboard = .general) -> Bool {
    guard !text.isEmpty else { return false }
    board.clearContents()
    return board.setString(text, forType: .string)
  }

  func appendText(to model: Model) {
    guard !text.isEmpty, !model.busy else { return }
    if !model.draft.isEmpty && !model.draft.hasSuffix("\n") { model.draft += "\n" }
    model.draft += text
    model.editing = true
    model.error = ""
  }

  func prune(_ urls: [URL]) {
    if let image, !urls.contains(image) { resetOCR() }
  }

  func resetOCR() {
    recognition?.cancel()
    recognition = nil
    image = nil
    text = ""
    failed = false
    reading = false
  }

  func stop() {
    pictures.closeAll()
    selection?.cancel()
    editor?.abort()
    resetOCR()
  }
}

struct CaptureButton: View {
  @ObservedObject var model: Model
  @ObservedObject var capture: IslandCapture
  var body: some View {
    Button { capture.start(model) } label: {
      Image(systemName: "camera.viewfinder").font(.system(size: 15, weight: .medium))
        .foregroundStyle(Color(nsColor: .labelColor))
        .frame(width: 28, height: 28).background(Color.primary.opacity(0.06), in: Circle())
    }.buttonStyle(.plain).accessibilityLabel("截图上岛")
      .contextMenu {
        Button("截屏贴图") { capture.start(model, pin: true) }
        Button("贴出剪贴板图片") { capture.pinClipboard(model) }
        Button("关闭全部贴图") { capture.pictures.closeAll() }
      }
      .help("截图上岛 "+(model.captureKey ? model.profile.shortcuts.capture.title : "")+" · 原地框选或点击窗口，选区旁标注，Esc 取消 · 右键贴图")
      .disabled(capture.selecting || model.busy || model.outcome != nil || model.archiveScreen != nil)
  }
}

struct CaptureActions: View {
  @State private var copied = false
  @ObservedObject var model: Model
  @ObservedObject var capture: IslandCapture
  var body: some View {
    if let url = capture.image, !model.editing,
      model.entries.contains(where: { $0.url == url && $0.id == model.selectedID }) {
      HStack(spacing: 8) {
        Image(systemName: "text.viewfinder").foregroundStyle(Mono.ink)
        Text(capture.reading ? "正在识别…" : capture.failed ? "识别失败" :
          capture.text.isEmpty ? "未找到文字" : "已识别 \(capture.text.count) 字")
          .lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(Color(nsColor: .labelColor))
        Spacer(minLength: 2)
        if capture.failed {
          Button("重试") { capture.receive(url, model: model, systemFile: true) }
        }
        if !capture.text.isEmpty {
          Button(copied ? "已复制" : "复制文字") {
            copied = capture.copyText()
            if !copied { model.error = "未能复制识别文字，请重试。" }
          }.foregroundStyle(Mono.ink).fontWeight(.medium)
          .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
          }.onChange(of: capture.image) { copied = false }
          Button("追加草稿") { capture.appendText(to: model) }
          Button("翻译") { model.translating = true }
            .translationPresentation(isPresented: $model.translating, text: capture.text)
        }
        Button("压缩截图") { model.start(.jpg, inputs: [url]) }
          .help("只压缩本次截图，保存为 JPG 副本")
      }.buttonStyle(CaptureActionStyle()).font(.system(size: 12)).frame(height: 24)
    }
  }
}

private struct CaptureActionStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .lineLimit(1)
      .padding(.horizontal, 8).frame(height: 24)
      .foregroundStyle(Color(nsColor: .labelColor))
      .background(Color.primary.opacity(configuration.isPressed ? 0.15 : 0.065),
                  in: RoundedRectangle(cornerRadius: 7))
  }
}
