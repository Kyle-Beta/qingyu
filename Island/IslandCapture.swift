import AppKit
import ImageIO
import SwiftUI
import Translation
import Vision

@MainActor
final class IslandCapture: ObservableObject {
  @Published private(set) var selecting = false
  @Published private(set) var image: URL?
  // A fresh recognition (even at the same path) invalidates the previous search row.
  private(set) var textID = UUID()
  @Published private(set) var text = "" { didSet { textID = UUID() } }
  enum RecognitionState {
    case idle, reading, waiting, cancelled, timedOut, busy, failed, sourceChanged
  }
  @Published private(set) var recognitionState = RecognitionState.idle
  var reading: Bool { recognitionState == .reading || recognitionState == .waiting }
  var failed: Bool { [.timedOut, .busy, .failed, .sourceChanged].contains(recognitionState) }
  var canRetry: Bool {
    originalSource != nil && recognitionState != .sourceChanged && (failed || recognitionState == .cancelled)
  }
  var recognitionStatus: String {
    switch recognitionState {
    case .idle: text.isEmpty ? "未找到文字" : "已识别 \(text.count) 字"
    case .reading: "正在识别…"
    case .waiting: "本机识别较慢，正在等待…"
    case .cancelled: canRetry ? "已取消识别" : "已取消，请重新添加图片"
    case .timedOut: "识别超时"
    case .busy: "本机识别繁忙"
    case .failed: "识别失败"
    case .sourceChanged: "无法确认原图，请重新添加"
    }
  }
  private var selection: Task<Void, Never>?
  private var recognition: Task<Void, Never>?
  private var recognitionID: UUID?
  private weak var sourceModel: Model?
  private var sourceEntryID: UUID?
  private var originalSource: CaptureRedactions.OCRSource.Identity?
  private var sourceEntry: Entry? {
    sourceModel?.entries.first { $0.id == sourceEntryID && $0.url == image }
  }
  private let captureEditor = CaptureEditor()
  var recentImages:[NSImage] {captureEditor.recent}
  private var editor: SnipCapture?

  #if INTEGRATION
  let pictures = PinnedPictures(defaults: .standard)
  #else
  let pictures = PinnedPictures(defaults: .standard, sessionDirectory:
    URL.applicationSupportDirectory.appending(path: "local.kyle.DropIsland/PinSession", directoryHint: .isDirectory))
  #endif

  func pinClipboard(_ model: Model) {
    guard pictures.pinClipboard(.general) else {
      model.present()
      model.error = "剪贴板中没有可贴出的内容。"
      return
    }
    model.hide()
  }

  func start(_ model: Model, pin: Bool = false, classic: Bool = false) {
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
    pictures.windows.forEach { $0.hideTools() }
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
        if !classic {
          let result = try await captureEditor.select(pin: pin)
          try Task.checkCancellation()
          guard case .finish(let image, let action) = result else {
            showPanel = false
            return
          }
          if action == .pin {
            showPanel = !pictures.pin(image)
            if !showPanel { captureEditor.remember(image) }
            if showPanel { model.error = "未能贴出截图，请重试。" }
            return
          }
          var destination = target
          if action == .save {
            let panel = NSSavePanel()
            panel.directoryURL = model.outputRoot
            panel.allowedContentTypes = [.png]
            panel.nameFieldStringValue = target.lastPathComponent
            NSApp.activate(ignoringOtherApps: true)
            guard panel.runModal() == .OK, let url = panel.url else { showPanel = false; return }
            destination = url
          } else if action == .quickSave {
            destination = model.outputRoot.appendingPathComponent(target.lastPathComponent)
          }
          guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                let encoded = await ScreenshotMarkup.encode(pixels, size: image.size, forCopy: action == .copy)
          else {
            throw IslandError("无法生成截图。")
          }
          try Task.checkCancellation()
          if action == .copy {
            guard Self.copy(png: encoded.png, tiff: encoded.tiff, generation: captureEditor.copyGeneration,
                            to: .general, model: model, redactions: .of(image)) else {
              captureEditor.remember(image)
              return
            }
          } else {
            try await Self.write(encoded.png, to: destination, action: action, redactions: .of(image))
            try Task.checkCancellation()
          }
          if action == .shelf {
            model.outcome = nil
            receive(target, model: model)
            model.showingLive = false
          }
          captureEditor.remember(image)
          showPanel = action == .shelf
          return
        }
        let picker = SnipCapture(preferPin: pin, folder: model.outputRoot)
        editor = picker
        guard let edited = try await picker.capture() else {
          showPanel = false
          return
        }
        try Task.checkCancellation()
        switch edited.destination {
        case .shelf:
          try await Self.write(edited.data, to: target, action: .shelf, redactions: picker.redactions)
          try Task.checkCancellation()
          // Dismiss a previous export only on success, keeping its source entries.
          model.outcome = nil
          receive(target, model: model)
          model.showingLive = false
        case .pin:
          defer { try? FileManager.default.removeItem(at: target) }
          let image = NSImage(data: edited.data)
          if let image { picker.redactions.attach(to: image) }
          guard let image, pictures.pin(image) else {
            model.error = "未能贴出截图，请重试。"
            return
          }
          showPanel = false
        case .copy:
          defer { try? FileManager.default.removeItem(at: target) }
          guard Self.copy(png: edited.data, tiff: edited.tiff, generation: edited.copyGeneration,
                          to: .general, model: model, redactions: picker.redactions) else {
            if let image = NSImage(data: edited.data) {
              picker.redactions.attach(to: image)
              captureEditor.remember(image)
            }
            return
          }
          showPanel = false
        case .save(let url):
          try await Self.write(edited.data, to: url, action: .save)
          try? FileManager.default.removeItem(at: target)
          showPanel = false
        }
      } catch {
        try? FileManager.default.removeItem(at: target)
        if !Task.isCancelled { model.error = "截图失败，" + error.localizedDescription }
      }
    }
  }

  static func copy(png: Data, tiff: Data?, generation: Int?, to board: NSPasteboard, model: Model,
                   redactions: CaptureRedactions = .empty) -> Bool {
    guard let generation,
      ScreenshotMarkup.write(png: png, tiff: tiff, to: board, ifUnchangedSince: generation,
                             redactions: redactions) else {
      model.error = generation != board.changeCount
        ? "剪贴板已更新，截图保留在回看中。" : "无法复制截图，请重试。"
      return false
    }
    return true
  }

  nonisolated static func write(_ data: Data, to url: URL, action: CaptureEditor.Destination,
                                redactions: CaptureRedactions = .empty) async throws {
    try Task.checkCancellation()
    if action == .quickSave || action == .shelf {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true, attributes: action == .shelf ? [.posixPermissions: 0o700] : nil)
    }
    try Task.checkCancellation()
    if action == .shelf && !redactions.isEmpty {
      // Publish the final name only once the pixels and exclusions are both ready.
      let stage = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
      try data.write(to: stage, options: .withoutOverwriting)
      defer { try? FileManager.default.removeItem(at: stage) }
      try redactions.store(on: stage)
      try Task.checkCancellation()
      try FileManager.default.moveItem(at: stage, to: url)
      return
    }
    try data.write(to: url, options: action == .quickSave ? .withoutOverwriting : .atomic)
  }

  func receive(_ url: URL, model: Model, systemFile: Bool = false) {
    let receivedAt = clock_gettime_nsec_np(CLOCK_REALTIME)
    let managed = url.deletingLastPathComponent().standardizedFileURL.path == model.scratch.standardizedFileURL.path
    guard !model.busy, model.outcome == nil, systemFile || managed else { return }
    resetOCR()
    model.add([url], refreshImages: false)
    guard let entry = model.entries.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL })
    else { return }
    sourceModel = model
    sourceEntryID = entry.id
    image = entry.url
    originalSource = entry.imageSource
    recognizeImage(at: entry.url, managed: managed || entry.imageSource?.managed == true,
                   receivedAt: min(receivedAt, entry.imageReceivedAt), inode: entry.receivedInode)
  }

  func renamed(to url: URL) {
    guard image != nil else { return }
    image = url
    if reading {
      // A rename before the first source check cannot safely transfer an
      // unverified path to a fresh request.
      guard let originalSource else {
        stopRecognition()
        recognitionState = .sourceChanged
        return
      }
      recognizeImage(at: url, managed: originalSource.managed)
    }
  }

  private func stopRecognition() {
    recognitionID = nil
    recognition?.cancel()
    recognition = nil
  }

  func cancelRecognition() {
    guard reading else { return }
    stopRecognition()
    recognitionState = .cancelled
  }

  func retryRecognition() {
    guard canRetry, let image, let originalSource else { return }
    // Reopen the current source and validate its masks again without re-adding
    // the file or inferring a different managed status after a rename.
    recognizeImage(at: image, managed: originalSource.managed)
  }

  #if INTEGRATION
  var recognitionOptions = RecognitionOptions()
  #else
  private let recognitionOptions = RecognitionOptions()
  #endif

  private func recognizeImage(at url: URL, managed: Bool, receivedAt: UInt64? = nil, inode: UInt64? = nil) {
    stopRecognition()
    let id = UUID()
    recognitionID = id
    recognitionState = .reading
    let expected = originalSource
    let options = recognitionOptions
    let onSlow: @Sendable () -> Void = { [weak self] in
      Task { @MainActor in
        guard let self, self.recognitionID == id, self.reading else { return }
        self.recognitionState = .waiting
      }
    }
    recognition = Task { [weak self] in
      let result: Result<String, Error>
      do {
        let (file, identity) = try await Self.openSource(
          url, managed: managed, receivedAt: expected == nil ? receivedAt : nil, inode: inode)
        guard !Task.isCancelled, self?.recognitionID == id else { return }
        // A preview may have completed during the open. Both readers must
        // agree on the same entry before handing any pixels to Vision.
        guard let entry = self?.sourceEntry, expected == nil || expected == identity,
          entry.imageSource == nil || entry.imageSource == identity else {
          throw CaptureRedactions.OCRSource.Changed()
        }
        entry.imageSource = identity
        self?.originalSource = identity
        result = .success(try await Self.recognize(file, matching: identity, options: options, onSlow: onSlow))
      } catch { result = .failure(error) }
      guard !Task.isCancelled, let self, self.recognitionID == id, self.image == url else { return }
      self.recognitionID = nil
      self.recognition = nil
      switch result {
      case .success(let text):
        guard let entry = self.sourceEntry, entry.imageSource == self.originalSource else {
          self.recognitionState = .sourceChanged
          return
        }
        self.text = text
        self.recognitionState = .idle
      case .failure(is CaptureRedactions.OCRSource.Changed): self.recognitionState = .sourceChanged
      case .failure(is CaptureVision.Timeout): self.recognitionState = .timedOut
      case .failure(is CaptureVision.Busy): self.recognitionState = .busy
      case .failure: self.recognitionState = self.originalSource == nil ? .sourceChanged : .failed
      }
    }
  }

  nonisolated private static func openSource(
    _ url: URL, managed: Bool, receivedAt: UInt64?, inode: UInt64? = nil
  ) async throws
    -> (CaptureRedactions.OCRSource, CaptureRedactions.OCRSource.Identity)
  {
    try Task.checkCancellation()
    let file = try CaptureRedactions.OCRSource(url, managed: managed)
    if let receivedAt { try file.validateReceived(at: receivedAt, inode: inode) }
    return (file, try file.identity())
  }

  struct OCRImageInfo {
    let orientation: CGImagePropertyOrientation
    let tiled: Bool

    init(properties: [CFString: Any], masked: Bool) throws {
      guard let width = properties[kCGImagePropertyPixelWidth] as? Int,
        let height = properties[kCGImagePropertyPixelHeight] as? Int,
        width > 0, height > 0
      else { throw CocoaError(.fileReadCorruptFile) }
      // Reject oversized input before asking ImageIO or Vision for a full bitmap.
      guard height <= 50_000_000 / width else { throw CocoaError(.fileReadTooLarge) }
      let raw = properties[kCGImagePropertyOrientation] ?? 1
      guard let number = raw as? Int, let value = UInt32(exactly: number),
        let orientation = CGImagePropertyOrientation(rawValue: value),
        !masked || orientation == .up
      else { throw CocoaError(.fileReadCorruptFile) }
      // Stored masks describe upright screenshots. There is no orientation tag
      // on their coordinates, so never guess how to rotate a mask.
      self.orientation = orientation
      tiled = orientation == .up && height > 4096 && height > width
    }
  }

  struct RecognitionOptions: Sendable {
    var timeout = CaptureVision.idleLimit
    var firstLimit = CaptureVision.firstSegmentLimit
    #if INTEGRATION
    // Replace only the detector. Keep the file descriptor, deadline, mask
    // filtering and post-read source validation in the production path.
    var detect: (@Sendable (CaptureRedactions) throws -> [CaptureLine])?
    #endif
  }

  nonisolated static func recognize(_ url: URL, managed: Bool = false) async throws -> String {
    let (file, identity) = try await openSource(url, managed: managed, receivedAt: nil)
    return try await recognize(file, matching: identity, options: .init(), onSlow: {})
  }

  nonisolated private static func recognize(
    _ file: CaptureRedactions.OCRSource, matching identity: CaptureRedactions.OCRSource.Identity,
    options: RecognitionOptions, onSlow: @escaping @Sendable () -> Void
  ) async throws -> String {
    return try await CaptureVision.runForShelf(
      timeout: options.timeout, firstLimit: options.firstLimit, onSlow: onSlow
    ) { request, begin in
      let redactions = try file.masks(matching: identity)
      let source = try file.source()
      // A single set of exclusions cannot identify which page of a
      // multi-frame image was marked. Never guess by selecting frame zero.
      guard redactions.isEmpty || CGImageSourceGetCount(source) == 1,
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
      else { throw CocoaError(.fileReadCorruptFile) }
      let info = try OCRImageInfo(properties: properties, masked: !redactions.isEmpty)
      guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
      else { throw CocoaError(.fileReadCorruptFile) }
      let lines: [String]
      if info.tiled {
        lines = try CaptureLine.read(image, excluding: redactions, request: request,
                                     beginSegment: begin).map(\.text)
      } else {
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US", "zh-Hant"]
        request.usesLanguageCorrection = true
        try begin()
        func detect() throws -> [String] {
          #if INTEGRATION
          if let read = options.detect {
            return try read(redactions).compactMap { redactions.overlaps($0.box) ? nil : $0.text }
          }
          #endif
          let handler = VNImageRequestHandler(cgImage: image, orientation: info.orientation, options: [:])
          try handler.perform([request])
          guard let observations = request.results else { throw CocoaError(.fileReadUnknown) }
          return observations.compactMap {
            redactions.overlaps($0.boundingBox) ? nil : $0.topCandidates(1).first?.string
          }
        }
        lines = try detect()
      }
      _ = try file.masks(matching: identity)
      return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }

  func copyText(to board: NSPasteboard = .general) -> Bool {
    CaptureOCRView.copyTransient(text, to: board)
  }

  func appendText(to model: Model) {
    guard !text.isEmpty, !model.busy else { return }
    if !model.draft.isEmpty && !model.draft.hasSuffix("\n") { model.draft += "\n" }
    model.draft += text
    model.editing = true
    model.error = ""
  }

  func prune() {
    // Another group can have a different entry (and different exclusions)
    // at the same path. Never transfer a result or pending read by URL alone.
    if image != nil, sourceEntry == nil { resetOCR() }
  }

  func resetOCR() {
    stopRecognition()
    sourceModel = nil
    sourceEntryID = nil
    originalSource = nil
    image = nil
    text = ""
    recognitionState = .idle
  }

  func stop() {
    pictures.saveSession()
    pictures.closeAll()
    selection?.cancel()
    captureEditor.cancel()
    editor?.abort()
    resetOCR()
  }
}

struct CaptureButton: View {
  @ObservedObject var model: Model
  @ObservedObject var capture: IslandCapture
  var body: some View {
    Button { capture.start(model) } label: {
      IslandToolGlyph(symbol: "camera.viewfinder")
    }.buttonStyle(.plain).accessibilityLabel("截图上岛")
      .contextMenu {
        Button("截屏贴图") { capture.start(model, pin: true) }
        Button("贴出剪贴板内容") { capture.pinClipboard(model) }
        Button("经典截图") { capture.start(model, classic: true) }
      }
      .help("截图上岛 "+(model.captureKey ? model.profile.shortcuts.capture.title : "")+" · 拖动框选或点击窗口，回车复制，⌘↩ 上岛，Esc 取消 · 右键贴图")
      .disabled(capture.selecting || model.busy || model.outcome != nil || model.archiveScreen != nil)
  }
}

struct CaptureActions: View {
  @ObservedObject private var availability=AIAvailability.shared
  @AppStorage(CommandAI.verifiedKey) private var verifiedAI: Data?
  @State private var copied = false
  @ObservedObject var model: Model
  @ObservedObject var capture: IslandCapture
  var body: some View {
    if let url = capture.image, !model.editing,
      model.entries.contains(where: { $0.url == url && $0.id == model.selectedID }) {
      HStack(spacing: 8) {
        Image(systemName: "text.viewfinder").foregroundStyle(ButtonTheme.current.color)
        Text(capture.recognitionStatus)
          .lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(Color(nsColor: .labelColor))
        Spacer(minLength: 2)
        if capture.reading {
          Button("取消识别") { capture.cancelRecognition() }
        } else if capture.canRetry {
          Button("重试") { capture.retryRecognition() }.help("重新在本机识别这张截图")
        }
        if !capture.text.isEmpty {
          Button {
            copied = capture.copyText()
            if !copied { model.error = "未能复制识别文字，请重试。" }
          } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
              .frame(width: 16)
          }
          .accessibilityLabel(copied ? "已复制" : "复制文字")
          .help(copied ? "已复制" : "复制识别文字")
          .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
          }.onChange(of: capture.image) { copied = false }
          Button("追加草稿") { capture.appendText(to: model) }
          if verifiedAI != nil, availability.ready {
            Button {
              if let reason = model.quickAI(capture.text, "翻译为中文") { model.error = reason }
            } label: {
              Image(systemName: "character.bubble")
            }
            .accessibilityLabel("AI 翻译")
            .help("AI 翻译 · 识别的文字将发送给 AI 服务")
          }
        }
        Button("压缩截图") { model.start(.jpg, inputs: [url]) }
          .help("只压缩本次截图，保存为 JPG 副本")
      }.buttonStyle(.bordered).controlSize(.small).font(.system(size: 12)).frame(height: 24)
    }
  }
}
