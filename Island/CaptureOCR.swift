import AppKit
import Combine
import NaturalLanguage
import Synchronization
import Vision

// Vision can block in the system's model compiler, even after cancellation.
// Keep synchronous work off Swift's cooperative pool. Limit outstanding requests
// so rapid searches and retries cannot build up threads behind the same detector.
enum CaptureVision {
  struct Timeout: Error {}
  struct Busy: Error {}
  // OperationQueue keeps even cancelled operations until its workers drain.
  // The waiting task owns this work. The queue borrows it only when it can
  // start, so a queued timeout never pins an image behind stalled workers.
  private final class Work: Sendable {
    let run: @Sendable () -> Void
    init(_ run: @escaping @Sendable () -> Void) { self.run = run }
  }

  private static let pending = Mutex((count: 0, searches: [BlockOperation]()))
  static let idleLimit: DispatchTimeInterval = .seconds(12)
  // Compiling the text model on a new build can take over 24 seconds.
  // Explicit image reads keep the original request on its worker.
  static let firstSegmentLimit: DispatchTimeInterval = .seconds(45)
  private static let queue: OperationQueue = {
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 2
    return queue
  }()

  // A cancelled search can remain in Vision's model compiler. Submit only
  // the first search to the shared workers and reserve one of the four
  // admission slots for interactive reads, even while queries change.
  private static func enqueue(_ operation: BlockOperation, priority: QualityOfService) throws {
    operation.qualityOfService = priority
    operation.completionBlock = {
      let next = pending.withLock { state -> BlockOperation? in
        state.count -= 1
        guard priority == .utility else { return nil }
        state.searches.removeFirst()
        return state.searches.first
      }
      if let next { queue.addOperation(next) }
    }
    let ready = try pending.withLock { state in
      guard state.count < 4 else { throw Busy() }
      if priority == .utility {
        guard state.searches.count < 3 else { throw Busy() }
        state.searches.append(operation)
      }
      state.count += 1
      return priority != .utility || state.searches.count == 1
    }
    if ready { queue.addOperation(operation) }
  }

  // Only searches still outside OperationQueue can return their slot now.
  // Submitted work keeps its slot until the operation actually finishes.
  private static func removeWaitingSearch(_ operation: BlockOperation) -> Bool {
    pending.withLock { state in
      guard let index = state.searches.firstIndex(of: operation), index > 0 else { return false }
      state.searches.remove(at: index)
      state.count -= 1
      return true
    }
  }

  typealias Read<Value> = @Sendable (VNRecognizeTextRequest, () throws -> Void) throws -> Value

  static func run<Value: Sendable>(
    priority: QualityOfService = .userInitiated,
    timeout: DispatchTimeInterval = idleLimit,
    firstLimit: DispatchTimeInterval? = nil,
    _ read: @escaping Read<Value>
  ) async throws -> Value {
    try await perform(priority: priority, timeout: timeout, firstLimit: firstLimit, onSlow: nil, read).value
  }

  // Queueing, file decoding and subsequent strips keep the idle limit.
  static func runForShelf<Value: Sendable>(
    timeout: DispatchTimeInterval = idleLimit,
    firstLimit: DispatchTimeInterval = firstSegmentLimit,
    onSlow: @escaping @Sendable () -> Void,
    _ read: @escaping Read<Value>
  ) async throws -> Value {
    try await perform(priority: .userInitiated, timeout: timeout, firstLimit: firstLimit,
                      onSlow: onSlow, read).value
  }

  // Propagate the slow flag with the value so that a delayed result never
  // starts a translation.
  static func runForPanel<Value: Sendable>(
    timeout: DispatchTimeInterval = idleLimit,
    firstLimit: DispatchTimeInterval = firstSegmentLimit,
    onSlow: @escaping @Sendable () -> Void,
    _ read: @escaping Read<Value>
  ) async throws -> (value: Value, slow: Bool) {
    try await perform(priority: .userInitiated, timeout: timeout, firstLimit: firstLimit,
                      onSlow: onSlow, read)
  }

  private enum Checkpoint { case timer, start, beginSegment, finish }
  private struct Timing {
    var deadline: DispatchTime
    var queued = true
    var firstDeadline: DispatchTime?
    var slow = false
    var finished = false
    var cancelRequest: (@Sendable () -> Void)?
  }

  private static func perform<Value: Sendable>(
    priority: QualityOfService, timeout: DispatchTimeInterval, firstLimit: DispatchTimeInterval?,
    onSlow: (@Sendable () -> Void)?, _ read: @escaping Read<Value>
  ) async throws -> (value: Value, slow: Bool) {
    try Task.checkCancellation()
    let operation = BlockOperation()
    // Only the final, mask-checked value can be published. An expired or cancelled
    // stream discards a late return without waiting for perform() to unwind.
    let (results, reply) = AsyncThrowingStream<(Value, Bool), Error>.makeStream()
    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
    let initial = DispatchTime.now() + timeout
    let timing = Mutex(Timing(deadline: initial))
    // A delayed timer must not let the worker renew an expired deadline or
    // publish a late result. Also carry the local-only flag with the value:
    // the main thread may process the slow notification after the result.
    @discardableResult @Sendable func advance(_ point: Checkpoint) throws -> Bool {
      let (notify, slow) = try timing.withLock { state -> (Bool, Bool) in
        guard !state.finished else {
          // A stale timer must not race a completed reply, and a cancelled
          // reader must not resume after the caller has already returned.
          if point == .timer { return (false, state.slow) }
          throw CancellationError()
        }
        let now = DispatchTime.now()
        let notify = now >= state.deadline
        if notify {
          guard let limit = state.firstDeadline, now < limit else { throw Timeout() }
          state.deadline = limit
          state.slow = true
        }
        if point == .beginSegment {
          // Queueing and all later segments keep the ordinary idle limit.
          state.firstDeadline = state.queued ? firstLimit.map { now + $0 } : nil
          state.deadline = min(now + timeout, state.firstDeadline ?? .distantFuture)
          state.queued = false
        }
        state.finished = point == .finish
        if point == .timer || point == .beginSegment { timer.schedule(deadline: state.deadline) }
        return (notify, state.slow)
      }
      if notify { onSlow?() }
      return slow
    }
    timer.setEventHandler {
      do { try advance(.timer) } catch { reply.finish(throwing: error) }
    }
    timer.schedule(deadline: initial)
    timer.activate()
    defer {
      timing.withLock {
        $0.finished = true
        $0.cancelRequest = nil
      }
      timer.cancel()
    }
    let work = Work { [weak operation] in
      guard let operation, !operation.isCancelled else { return }
      do {
        // Queued and rejected work needs no Vision request. Only cancel()
        // may run concurrently with the worker that owns this request.
        nonisolated(unsafe) let request = VNRecognizeTextRequest()
        timing.withLock { $0.cancelRequest = { request.cancel() } }
        guard !operation.isCancelled else { return }
        try advance(.start)
        let result = Result {
          try read(request) {
            guard !operation.isCancelled else { throw CancellationError() }
            try advance(.beginSegment)
          }
        }
        // A detector error can beat the timer callback after the hard limit.
        // Apply the same deadline to errors and successful results.
        let slow = try advance(.finish)
        reply.yield((try result.get(), slow))
        reply.finish()
      } catch {
        reply.finish(throwing: error)
      }
    }
    defer { withExtendedLifetime(work) {} }
    operation.addExecutionBlock { [weak work] in work?.run() }
    try enqueue(operation, priority: priority)
    do {
      var iterator = results.makeAsyncIterator()
      guard let result = try await iterator.next() else { throw CancellationError() }
      try Task.checkCancellation()
      return result
    } catch {
      if !removeWaitingSearch(operation) {
        operation.cancel()
        if let cancel = timing.withLock({ $0.cancelRequest }) {
          DispatchQueue.global(qos: .userInitiated).async(execute: cancel)
        }
      }
      throw error
    }
  }
}

struct CaptureLine: Sendable {
  let text: String
  let box: CGRect
  private static let span = 2560
  static func segmentCount(_ image: CGImage) -> Int {
    let height = image.height
    return height > 4096 && height > image.width ? (height + span - 1) / span : 1
  }

  static func read(
    _ image: CGImage, excluding redactions: CaptureRedactions = .empty,
    request: VNRecognizeTextRequest = VNRecognizeTextRequest(),
    beginSegment: () throws -> Void = {},
    onSegment: ((Int, Int) -> Void)? = nil
  ) throws -> [CaptureLine] {
    try Task.checkCancellation()
    request.recognitionLanguages = ["en-US", "zh-Hans"]
    request.automaticallyDetectsLanguage = true
    request.recognitionLevel = .accurate
    let height = image.height
    // Vision scales a very tall frame down until normal text is no longer legible.
    // Process overlapping strips serially so only one request is working at a time.
    // Use the same dimensions for every crop (including both ends) so Vision
    // can reuse its prepared model. Extend each side by at least 160 pixels.
    let margin = 160
    let count = segmentCount(image)
    let stripHeight = count == 1 ? height : span + 2 * margin
    var excluded = [CGRect]()
    var result = [CaptureLine]()
    var pending = [CaptureLine]()
    for index in 0..<count {
      try Task.checkCancellation()
      try beginSegment()
      onSegment?(index + 1, count)
      let start = index * height / count
      let top = min(height - stripHeight, max(0, start - margin))
      let bottom = top + stripHeight
      var current: [CaptureLine] = try autoreleasepool {
        try Task.checkCancellation()
        let rect = CGRect(x: 0, y: top, width: image.width, height: bottom - top)
        guard let strip = count == 1 ? image : image.cropping(to: rect) else {
          throw CocoaError(.fileReadCorruptFile)
        }
        try VNImageRequestHandler(cgImage: strip).perform([request])
        try Task.checkCancellation()
        guard let observations = request.results else { throw CocoaError(.fileReadUnknown) }
        return try observations.compactMap { obs in
          try Task.checkCancellation()
          // CGImage crops from the top. Vision and saved masks refer to the bottom.
          var box = obs.boundingBox
          if count > 1 {
            box.origin.y = (CGFloat(height - bottom) + box.minY * rect.height) / CGFloat(height)
            box.size.height *= rect.height / CGFloat(height)
          }
          if redactions.overlaps(box) {
            if count > 1 { excluded.append(box) }
            return nil
          }
          guard let text = obs.topCandidates(1).first?.string else { return nil }
          return CaptureLine(text: text, box: box)
        }
      }
      if index > 0 {
        // Prefer a gap observed by both strips to absorb small box shifts at a seam.
        // Ownership is geometric: identical lines at different heights are distinct.
        let center = CGFloat(height - start)
        let bands = (pending + current).map { $0.box }.filter {
          $0.minY * CGFloat(height) < center + 80 && $0.maxY * CGFloat(height) > center - 80
        }
        let seam = (0...80).lazy.compactMap { distance -> CGFloat? in
          for offset in [distance, -distance] {
            let y = (center + CGFloat(offset)) / CGFloat(height)
            if !bands.contains(where: { $0.minY <= y && y <= $0.maxY }) { return y }
          }
          return nil
        }.first ?? center / CGFloat(height)
        result.append(contentsOf: pending.filter { $0.box.midY >= seam })
        current.removeAll { $0.box.midY >= seam }
      }
      pending = current
    }
    result.append(contentsOf: pending)
    return excludingDuplicates(result, of: excluded, height: height)
  }

  // The same line can have slightly different bounds in two Vision crops.
  // If either observation touches a mask, don't let its smaller copy through.
  // Index only geometry by vertical band, never the masked text itself.
  static func excludingDuplicates(_ lines: [CaptureLine], of excluded: [CGRect], height: Int)
    -> [CaptureLine]
  {
    guard !excluded.isEmpty, !lines.isEmpty else { return lines }
    let scale = CGFloat(height) / 128
    func bands(_ box: CGRect) -> ClosedRange<Int> {
      Int(box.minY * scale)...Int(box.maxY * scale)
    }
    var hidden = [Int: [CGRect]]()
    for box in excluded {
      for band in bands(box) { hidden[band, default: []].append(box) }
    }
    return lines.filter { line in
      let box = line.box
      for band in bands(box) {
        guard let masks = hidden[band] else { continue }
        for other in masks where box.intersects(other) {
          let shared = box.intersection(other)
          if shared.height >= 0.5 * min(box.height, other.height),
             shared.width >= 0.5 * min(box.width, other.width) { return false }
        }
      }
      return true
    }
  }
}

@MainActor
final class CaptureOCRView: NSView {
  struct TranslationProvider {
    let name: String
    let translate: @MainActor ([String], String) async throws -> [String]
  }
  static var translationProvider: () -> TranslationProvider? = { nil } {
    didSet { translationAvailabilityChanged() }
  }
  private static let availability = Notification.Name("IsletCaptureTranslationChanged")
  static func translationAvailabilityChanged() {
    NotificationCenter.default.post(name: availability, object: nil)
  }
  static func observeTranslationAvailability(_ update: @escaping @MainActor () -> Void) -> AnyCancellable {
    let center = NotificationCenter.default
    return center.publisher(for: availability)
      .merge(with: center.publisher(for: UserDefaults.didChangeNotification))
      .receive(on: RunLoop.main)
      .sink { _ in update() }
  }

  static func copyTransient(_ value: String, to board: NSPasteboard) -> Bool {
    let item = NSPasteboardItem()
    guard !value.isEmpty, item.setString(value, forType: .string),
      item.setData(Data(), forType: .init("org.nspasteboard.TransientType")) else { return false }
    board.clearContents()
    return board.writeObjects([item])
  }
  typealias PreparePixels = @MainActor () async throws -> CGImage
  typealias ApplyTranslation = ([CaptureLine], [String]) -> Void

  static func current(in host: NSView) -> CaptureOCRView? {
    host.subviews.first(where: { $0 is CaptureOCRView }) as? CaptureOCRView
  }

  static func present(
    in host: NSView, selection: CGRect, pixels: CGImage, excluding redactions: CaptureRedactions,
    copyBoard: NSPasteboard = .general, translate: Bool = false, prepare: PreparePixels? = nil,
    apply: ApplyTranslation? = nil
  ) {
    current(in: host)?.dismiss()
    let overlay = CaptureOCRView(frame: host.bounds)
    overlay.selection = selection
    overlay.copyBoard = copyBoard
    overlay.apply = apply
    overlay.autoresizingMask = [.width, .height]
    host.addSubview(overlay)
    host.window?.makeFirstResponder(overlay)
    overlay.read(pixels, excluding: redactions, translate: translate, prepare: prepare)
  }

  private var selection = CGRect.zero
  private var card = CGRect.zero
  private let original = Pane(title: "识别文字", symbol: "text.viewfinder")
  private let translation = Pane(title: "译文", symbol: "character.bubble")
  private let close = NSButton()
  private let status = NSTextField(labelWithString: "正在识别…")
  private let spinner = NSProgressIndicator()
  private let progress = NSProgressIndicator()
  private let readButton = NSButton()
  private var retryRead: (() -> Void)?
  private var readID = UUID()
  private var segments = 1
  private var slowRead = false
  #if INTEGRATION
  // Simulate a blocked detector without relying on the system's model cache.
  var recognitionFixture: (timeout: DispatchTimeInterval, read: CaptureVision.Read<[CaptureLine]>)?
  #endif
  private let note = NSTextField(labelWithString: "")
  private let translateButton = NSButton()
  private let applyButton = NSButton()
  private var copyBoard: NSPasteboard = .general
  private var apply: ApplyTranslation?
  var firstOverflow: (([CaptureLine], [String]) -> Int?)?
  var prepareApply: (([CaptureLine]) -> Void)?
  private var lines: [CaptureLine] = []
  private var translatedSource: String?
  private var service = CaptureOCRView.translationProvider()
  private var availabilityObserver: AnyCancellable?
  private var job: Task<Void, Never>?
  private(set) var isReading = false
  private(set) var isTranslating = false
  var recognizedText: String { original.editor?.string ?? "" }
  var translatedText: String { translation.editor?.string ?? "" }

  override init(frame: CGRect) {
    super.init(frame: frame)
    original.owner = self
    translation.owner = self
    close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "关闭")
    close.isBordered = false
    close.contentTintColor = .secondaryLabelColor
    close.toolTip = "返回截图编辑 (Esc)"
    close.target = self
    close.action = #selector(dismiss)
    status.textColor = .secondaryLabelColor
    status.alignment = .center
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isDisplayedWhenStopped = false
    progress.style = .bar
    progress.isIndeterminate = false
    progress.controlSize = .small
    progress.setAccessibilityLabel("已识别分段")
    readButton.bezelStyle = .rounded
    readButton.target = self
    readButton.action = #selector(readAction)
    note.font = .systemFont(ofSize: 12)
    note.textColor = .secondaryLabelColor
    note.lineBreakMode = .byTruncatingTail
    translateButton.target = self
    translateButton.action = #selector(translateResult)
    translateButton.bezelStyle = .rounded
    applyButton.isHidden = true
    applyButton.title = "应用到截图"
    applyButton.bezelStyle = .rounded
    applyButton.bezelColor = ButtonTheme.current.nsColor
    applyButton.target = self
    applyButton.action = #selector(applyResult)
    for view in [original, close, status, spinner, progress, readButton, note] {
      addSubview(view)
    }
    availabilityObserver = Self.observeTranslationAvailability { [weak self] in
      guard let self, self.superview != nil else { return }
      let provider = Self.translationProvider()
      let changed = self.service?.name != provider?.name
      self.service = provider
      if changed { self.refresh() }
    }
  }

  required init?(coder: NSCoder) { fatalError() }
  deinit { job?.cancel() }

  private func showSegment(_ part: Int, of total: Int) {
    guard isReading, superview != nil, total == segments, part > Int(progress.doubleValue) else { return }
    // Report only the position. Never display partial text until overlapping
    // observations from all strips have been checked against the masks.
    status.stringValue = "正在识别第 \(part) / \(total) 段"
    progress.doubleValue = Double(part - 1)
  }

  @objc private func readAction() {
    if let retryRead { retryRead() } else { dismiss() }
  }

  private func read(
    _ pixels: CGImage, excluding redactions: CaptureRedactions, translate: Bool, prepare: PreparePixels?
  ) {
    // Pin an explicit translation to the provider chosen before OCR began.
    // A network/configuration notification can update the button while we wait.
    let requestedService = translate ? service : nil
    let id = UUID()
    readID = id
    retryRead = nil
    slowRead = false
    status.stringValue = "正在识别…"
    progress.doubleValue = 0
    isReading = true
    segments = CaptureLine.segmentCount(pixels)
    if segments > 1 {
      progress.maxValue = Double(segments)
      showSegment(1, of: segments)
    }
    refresh()
    let report: @Sendable (Int, Int) -> Void = { [weak self] part, total in
      guard part > 1 || total == 1 else { return }
      Task { @MainActor in
        guard let self, self.readID == id, self.isReading else { return }
        if total > 1 { self.showSegment(part, of: total) }
        // Prepare an empty editor while Vision works, separately from the
        // first frame and final text layout. Never expose a partial result.
        if part == 2 || total == 1 { self.original.prepareEditor() }
      }
    }
    let onSlow: @Sendable () -> Void = { [weak self] in
      Task { @MainActor in
        guard let self, self.readID == id, self.isReading, self.superview != nil else { return }
        self.slowRead = true
        // A later strip may already have reported progress on the main actor.
        if self.progress.doubleValue == 0 { self.status.stringValue = "本机识别较慢，正在等待…" }
        self.refresh()
      }
    }
    job = Task { [weak self] in
      let result: Result<(value: [CaptureLine], slow: Bool), Error>
      var prepared: CGImage?
      do {
        // Never send the unmarked source to Vision if composition failed. Start
        // the Vision timeout only after the same-size marked image is ready.
        try Task.checkCancellation()
        let image = try await prepare?() ?? pixels
        try Task.checkCancellation()
        guard image.width == pixels.width, image.height == pixels.height else {
          throw CocoaError(.fileReadCorruptFile)
        }
        prepared = image
        let detect: CaptureVision.Read<[CaptureLine]> = { request, begin in
          try CaptureLine.read(image, excluding: redactions, request: request,
                               beginSegment: begin, onSegment: report)
        }
        #if INTEGRATION
        let (timeout, reader) = self?.recognitionFixture ?? (CaptureVision.idleLimit, detect)
        #else
        let (timeout, reader) = (CaptureVision.idleLimit, detect)
        #endif
        result = .success(try await CaptureVision.runForPanel(timeout: timeout, onSlow: onSlow, reader))
      } catch {
        result = .failure(error)
      }
      guard !Task.isCancelled, let self, self.readID == id, self.superview != nil else { return }
      self.isReading = false
      self.job = nil
      switch result {
      case .success(let response):
        // The worker owns the deadline. Suppress automatic translation even if
        // the UI was busy and hasn't received its slow notification yet.
        self.slowRead = response.slow
        self.lines = response.value.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if self.lines.isEmpty {
          self.status.stringValue = "未识别到文字，请调整选区"
        } else {
          self.original.load(self.lines.map(\.text).joined(separator: "\n"))
          self.addSubview(self.translateButton)
          self.addSubview(self.applyButton)
        }
      case .failure(let error):
        switch error {
        case is CaptureVision.Timeout: self.status.stringValue = "识别超时，请重试"
        case is CaptureVision.Busy: self.status.stringValue = "本机识别繁忙，请稍后重试"
        default: self.status.stringValue = "识别失败，请重试"
        }
        // A retry is local only. Require a new translation action, even
        // if an earlier attempt requested translation or the provider changed.
        let retryPixels = prepared ?? pixels
        let retryPreparation = prepared == nil ? prepare : nil
        self.retryRead = { [weak self] in
          self?.read(retryPixels, excluding: redactions, translate: false, prepare: retryPreparation)
        }
      }
      self.refresh()
      if !self.lines.isEmpty {
        self.original.focus()
        if let requestedService {
          if !self.slowRead {
            self.startTranslation(using: requestedService)
          } else if self.service != nil {
            self.setNote("本机识别，请手动翻译")
          }
        }
      }
    }
  }

  nonisolated private static func rows(_ value: String) -> [String] {
    value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
  }

  // Keep user-inserted blank rows locally. Language detection and splitting can
  // both be expensive for long or heavily formatted input.
  nonisolated private static func prepare(_ source: String) async throws
    -> (rows: [String], indices: [Int], texts: [String], target: String)
  {
    try Task.checkCancellation()
    let rows = rows(source)
    let indices = rows.indices.filter { !rows[$0].trimmingCharacters(in: .whitespaces).isEmpty }
    try Task.checkCancellation()
    let language = NLLanguageRecognizer.dominantLanguage(for: source)
    let target = language?.rawValue.hasPrefix("zh") == true ? "英文" : "简体中文"
    return (rows, indices, indices.map { rows[$0] }, target)
  }

  @objc private func translateResult() {
    guard let service else { return }
    startTranslation(using: service)
  }

  private func startTranslation(using service: TranslationProvider) {
    guard !isReading, !isTranslating, !lines.isEmpty, let editor = original.editor,
      !editor.hasMarkedText(), translation.editor?.hasMarkedText() != true,
      service.name == self.service?.name else { return }
    // UTF-16 units are a cheap lower bound on UTF-8 bytes. Reject huge pastes
    // without copying the entire NSTextStorage or recomputing every control.
    let tooLong = "文字超过 100 KB，请分段处理。"
    guard (editor.textStorage?.length ?? 0) <= 100_000 else {
      setNote(tooLong)
      return
    }
    let source = recognizedText
    guard source.utf8.count <= 100_000 else {
      setNote(tooLong)
      return
    }
    if let target = translation.editor, window?.firstResponder === target { window?.makeFirstResponder(editor) }
    let selection = editor.selectedRange()
    isTranslating = true
    if translation.superview == nil { addSubview(translation, positioned: .below, relativeTo: status) }
    prepareApply?(lines)
    status.stringValue = "正在准备翻译…"
    refresh()
    job = Task { [weak self] in
      do {
        let prepared = try await Self.prepare(source)
        try Task.checkCancellation()
        guard self?.superview != nil else { return }
        guard !prepared.indices.isEmpty, !editor.hasMarkedText() else {
          self?.isTranslating = false
          self?.job = nil
          self?.refresh()
          return
        }
        let target = prepared.target
        self?.status.stringValue = "正在翻译为" + target + "…"
        let values = try await service.translate(prepared.texts, target)
        guard !Task.isCancelled, let self, self.superview != nil else { return }
        self.isTranslating = false
        self.job = nil
        // An IME can start composing before didChangeText delivers the edit.
        guard self.recognizedText == source, !editor.hasMarkedText() else {
          self.refresh("原文已修改，请重新翻译")
          return
        }
        guard values.count == prepared.indices.count else {
          self.refresh("翻译行数不匹配，请重试")
          return
        }
        var rows = prepared.rows
        for (index, value) in zip(prepared.indices, values) { rows[index] = value }
        self.translatedSource = source
        self.translation.title.stringValue = "译文 · " + target
        self.translation.load(rows.joined(separator: "\n"))
        self.refresh()
        // Don't steal a selection or caret the user moved while waiting.
        if self.window?.firstResponder === editor,
           selection.length == 0, editor.selectedRange() == selection {
          self.translation.focus()
        }
      } catch {
        guard !Task.isCancelled, let self, self.superview != nil else { return }
        self.job = nil
        self.isTranslating = false
        self.service = Self.translationProvider()
        self.refresh(error.localizedDescription)
      }
    }
  }

  // Plain-text paste may retain controls, braille blanks and AppKit's
  // attachment placeholder. None can replace a line on their own.
  nonisolated static func hasVisibleText<S: StringProtocol>(_ text: S) -> Bool {
    text.unicodeScalars.contains { scalar in
      let properties = scalar.properties
      return !properties.isWhitespace && !properties.isDefaultIgnorableCodePoint
        && properties.generalCategory != .control && properties.generalCategory != .format
        && scalar.value != 0x2800 && scalar.value != 0xFFFC
    }
  }

  // Refresh runs on every edit. Do not allocate a String per pasted line
  // or walk the rest of a paste after it exceeds the number of OCR boxes.
  nonisolated static func translationRows(_ value: String, count: Int) -> [Substring]? {
    var text = value
    text.makeContiguousUTF8()
    let bytes = text.utf8
    var start = bytes.startIndex, cursor = start
    var result = [Substring]()
    while cursor != bytes.endIndex {
      let byte = bytes[cursor]
      let index = cursor
      bytes.formIndex(after: &cursor)
      // Newlines are ASCII LF–CR, NEL (C2 85), LS or PS (E2 80 A8/A9).
      guard (10...13).contains(byte)
        || ((byte == 0xc2 || byte == 0xe2) && Character(text.unicodeScalars[index]).isNewline)
      else { continue }
      guard result.count + 1 < count, hasVisibleText(text[start..<index]) else { return nil }
      result.append(text[start..<index])
      if byte >= 0xc2 {
        cursor = text.unicodeScalars.index(after: index)
      } else if byte == 13 && cursor != bytes.endIndex && bytes[cursor] == 10 {
        bytes.formIndex(after: &cursor)
      }
      start = cursor
    }
    guard result.count + 1 == count, hasVisibleText(text[start...]) else { return nil }
    result.append(text[start...])
    return result
  }

  private var applicableRows: [Substring]? {
    guard apply != nil, !isTranslating, let translatedSource, translatedSource == recognizedText else { return nil }
    return Self.translationRows(translatedText, count: lines.count)
  }

  @objc private func applyResult() {
    guard let apply, let editor = translation.editor, !editor.hasMarkedText(),
      original.editor?.hasMarkedText() == false,
      let parts = applicableRows else { return }
    let rows = parts.map(String.init)
    if let index = firstOverflow?(lines, rows), parts.indices.contains(index) {
      // Keep the original UTF-16 range, including preceding emoji and CRLF.
      let part = parts[index]
      let range = NSRange(part.startIndex..<part.endIndex, in: part.base)
      window?.makeFirstResponder(editor)
      editor.setSelectedRange(range)
      editor.scrollRangeToVisible(range)
      refresh("第 \(index + 1) 行译文过长，请缩短")
      return
    }
    apply(lines, rows)
    dismiss()
  }

  private func cancelTranslation() {
    // Ignore a late answer even if the service doesn't support cancellation.
    job?.cancel()
    job = nil
    isTranslating = false
  }

  private func edited(_ pane: Pane) {
    if pane === original && isTranslating { cancelTranslation() }
    refresh()
  }

  // Hiding a pinned picture keeps its editor alive. Don't start or finish
  // a translation in a hidden window, or discard already edited text.
  func suspendForHiddenPin() {
    if isReading {
      dismiss()
    } else if isTranslating {
      cancelTranslation()
      refresh("翻译已取消")
    }
  }

  private func refresh(_ message: String? = nil) {
    // There are no text controls to update until a complete result exists.
    // Avoid initializing offscreen buttons or pulling AppKit text input into
    // the first progress frame, including failed and cancelled reads.
    if lines.isEmpty {
      translation.isHidden = true
      let segmented = isReading && segments > 1
      readButton.isHidden = !(segmented || (isReading && slowRead) || retryRead != nil)
      readButton.title = retryRead == nil ? "取消识别" : "重新识别"
      readButton.toolTip = retryRead == nil ? "取消识别并返回截图编辑 (Esc)" : "仅在本机重新识别当前选区"
      if isReading && !segmented { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
      if isReading { setNote(slowRead ? "仅本机识别，可取消" : "本机识别") }
      else { setNote(retryRead == nil ? "按 Esc 返回截图" : "仅在本机重试") }
      needsLayout = true
      return
    }
    let hasTranslation = translatedSource != nil
    let stale = hasTranslation && translatedSource != recognizedText
    original.scroll?.isHidden = false
    translation.isHidden = !hasTranslation && !isTranslating
    translation.scroll?.isHidden = isTranslating
    for pane in [original, translation] {
      pane.copyButton.isEnabled = pane.scroll?.isHidden == false && (pane.editor?.textStorage?.length ?? 0) > 0
    }
    status.isHidden = !isTranslating
    readButton.isHidden = true
    if isTranslating { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    translateButton.title = hasTranslation ? "重新翻译" : "AI 翻译"
    translateButton.isEnabled = !isTranslating && service != nil
      && (recognizedText as NSString).rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted).location != NSNotFound
    translateButton.toolTip = service.map { "仅将当前原文发送给 " + $0.name + "，不发送截图" }
      ?? "请在设置中测试 AI 连接"
    applyButton.isHidden = !hasTranslation || apply == nil
    applyButton.isEnabled = applicableRows != nil
    applyButton.toolTip = "按原文位置逐行覆盖，需保留 \(lines.count) 行非空译文。可用 ⌘Z 撤销"
    translateButton.bezelColor = applyButton.isHidden || !applyButton.isEnabled ? ButtonTheme.current.nsColor : nil
    let hint: String
    if let message { hint = message }
    else if isTranslating { hint = "仅发送文字" }
    else if stale { hint = "原文已修改，请重新翻译" }
    else if !applyButton.isHidden && !applyButton.isEnabled { hint = "应用需保留 \(lines.count) 行译文" }
    else if service == nil { hint = "AI 未连接" }
    else { hint = hasTranslation ? "原文和译文均可编辑" : "本机识别 · 可编辑" }
    setNote(hint)
    needsLayout = true
  }

  private func setNote(_ hint: String) {
    note.stringValue = hint
    note.toolTip = hint
  }

  private func clearResult() {
    availabilityObserver = nil
    job?.cancel()
    job = nil
    isReading = false
    isTranslating = false
    spinner.stopAnimation(nil)
    apply = nil
    firstOverflow = nil
    prepareApply = nil
    retryRead = nil
    lines = []
    translatedSource = nil
    original.clear()
    translation.clear()
  }

  override func viewWillMove(toSuperview newSuperview: NSView?) {
    if newSuperview == nil { clearResult() }
    super.viewWillMove(toSuperview: newSuperview)
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil, window != nil { clearResult() }
    super.viewWillMove(toWindow: newWindow)
  }

  @objc func dismiss() {
    guard let host = superview else { return }
    window?.makeFirstResponder(host)
    removeFromSuperview()
  }

  private final class Pane: NSView {
    weak var owner: CaptureOCRView?
    let title: NSTextField
    let copyButton = NSButton()
    private let icon = NSImageView()
    private(set) var scroll: NSScrollView?
    var editor: ResultTextView? { scroll?.documentView as? ResultTextView }

    init(title: String, symbol: String) {
      self.title = NSTextField(labelWithString: title)
      super.init(frame: .zero)
      self.title.font = .systemFont(ofSize: 14, weight: .semibold)
      icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      icon.contentTintColor = ButtonTheme.current.nsColor
      copyButton.title = "复制"
      copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
      copyButton.imagePosition = .imageOnly
      copyButton.bezelStyle = .rounded
      copyButton.controlSize = .small
      copyButton.toolTip = "复制所选文字，未选择时复制本栏全文 (⌘C)"
      copyButton.setAccessibilityLabel("复制" + title)
      copyButton.target = self
      copyButton.action = #selector(copyResult)
      addSubview(icon)
      addSubview(self.title)
    }

    // Never start a text input session for the hidden translation pane.
    func prepareEditor() {
      guard scroll == nil else { return }
      let scroll = ResultTextView.scrollableTextView()
      let editor = scroll.documentView as! ResultTextView
      scroll.borderType = .noBorder
      scroll.drawsBackground = false
      scroll.autohidesScrollers = true
      scroll.frame = textFrame
      scroll.isHidden = true
      editor.pane = self
      editor.writingToolsBehavior = .none
      editor.isAutomaticTextCompletionEnabled = false
      editor.drawsBackground = false
      editor.isEditable = true
      editor.isSelectable = true
      editor.isRichText = false
      editor.allowsUndo = true
      editor.isContinuousSpellCheckingEnabled = false
      editor.isGrammarCheckingEnabled = false
      editor.isAutomaticDataDetectionEnabled = false
      editor.isAutomaticLinkDetectionEnabled = false
      editor.isAutomaticTextReplacementEnabled = false
      editor.isAutomaticSpellingCorrectionEnabled = false
      editor.isAutomaticQuoteSubstitutionEnabled = false
      editor.isAutomaticDashSubstitutionEnabled = false
      editor.textContainerInset = NSSize(width: 6, height: 9)
      editor.font = .systemFont(ofSize: 14)
      editor.textColor = .labelColor
      editor.setAccessibilityLabel(title.stringValue)
      self.scroll = scroll
      // Setting a selection on a hidden empty view can synchronously load
      // the system's input services. Wait until there is actual text.
      addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError() }

    func load(_ value: String) {
      prepareEditor()
      guard let editor else { return }
      if copyButton.superview == nil { addSubview(copyButton) }
      editor.string = value
      editor.undoManager?.removeAllActions()
      moveToStart(editor)
      editor.scrollRangeToVisible(editor.selectedRange())
    }

    func clear() {
      guard let editor else { return }
      editor.string = ""
      editor.undoManager?.removeAllActions()
    }

    func focus() {
      guard let editor else { return }
      window?.makeFirstResponder(editor)
      moveToStart(editor)
      // The first caret was positioned while the scroll view was hidden.
      // Report its coordinates after layout, only for the still-focused editor.
      DispatchQueue.main.async { [weak editor] in
        guard let editor, let window = editor.window, window.isVisible,
          window.firstResponder === editor, !editor.hasMarkedText() else { return }
        editor.inputContext?.invalidateCharacterCoordinates()
      }
    }

    private func moveToStart(_ editor: ResultTextView) {
      let start = NSRange(location: 0, length: 0)
      if editor.selectedRange() != start { editor.setSelectedRange(start) }
    }

    @objc @discardableResult func copyResult() -> Bool {
      guard let owner, let editor, owner.superview != nil, copyButton.isEnabled else { return false }
      let range = editor.selectedRange()
      let value = range.length > 0 ? (editor.string as NSString).substring(with: range) : editor.string
      // Also mark cuts and edited translations as transient, just like local OCR.
      let copied = CaptureOCRView.copyTransient(value, to: owner.copyBoard)
      owner.refresh(copied ? "已复制" : "复制失败，请重试")
      return copied
    }

    private var textFrame: NSRect {
      NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - 40))
    }

    override func layout() {
      super.layout()
      let w = bounds.width, h = bounds.height
      let reserved = owner?.original === self ? 30.0 : 0.0
      icon.frame = NSRect(x: 2, y: h - 30, width: 19, height: 19)
      copyButton.frame = NSRect(x: w - 36 - reserved, y: h - 34, width: 36, height: 28)
      title.frame = NSRect(x: 27, y: h - 31, width: max(0, copyButton.frame.minX - 31), height: 20)
      scroll?.frame = textFrame
    }

    override func draw(_ dirtyRect: NSRect) {
      let field = NSBezierPath(roundedRect: textFrame.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
      NSColor.textBackgroundColor.setFill()
      field.fill()
      NSColor.separatorColor.setStroke()
      field.stroke()
    }
  }

  private final class ResultTextView: NSTextView {
    weak var pane: Pane?
    private let localUndo = UndoManager()
    override var undoManager: UndoManager? { localUndo }
    override var needsPanelToBecomeKey: Bool { true }
    // AppKit asks even during scrollableTextView() construction. A context for
    // a hidden, empty editor can start deferred input services mid-recognition.
    // Use the completed OCR lines, not the editable string (it can be cleared).
    override var inputContext: NSTextInputContext? {
      // Ordering out a pin keeps its views and edited text alive.
      guard window?.isVisible == true, !isHiddenOrHasHiddenAncestor,
        pane?.owner?.lines.isEmpty == false else { return nil }
      return super.inputContext
    }
    override func didChangeText() {
      super.didChangeText()
      if let pane { pane.owner?.edited(pane) }
    }
    override func cancelOperation(_ sender: Any?) {
      if hasMarkedText() { super.cancelOperation(sender) } else { pane?.owner?.dismiss() }
    }
    override func copy(_ sender: Any?) { pane?.copyResult() }
    override func cut(_ sender: Any?) {
      guard selectedRange().length > 0, pane?.copyResult() == true else { return }
      insertText("", replacementRange: selectedRange())
    }
    override func paste(_ sender: Any?) {
      guard let value = pane?.owner?.copyBoard.string(forType: .string) else { return }
      insertText(value, replacementRange: selectedRange())
    }
    // Native text menus and dragging can export text without the transient flag.
    override func dragSelection(with event: NSEvent, offset: NSSize, slideBack: Bool) -> Bool { false }
    override func menu(for event: NSEvent) -> NSMenu? {
      let menu = NSMenu()
      menu.autoenablesItems = false
      let selected = selectedRange().length > 0
      func item(_ name: String, _ action: Selector, _ key: String, enabled: Bool = true) {
        let item = menu.addItem(withTitle: name, action: action, keyEquivalent: key)
        item.target = self
        item.isEnabled = enabled
      }
      item("剪切", #selector(cut(_:)), "x", enabled: selected)
      item(selected ? "复制所选文字" : "复制全文", #selector(copy(_:)), "c", enabled: !string.isEmpty)
      item("粘贴", #selector(paste(_:)), "v")
      menu.addItem(.separator())
      item("全选", #selector(selectAll(_:)), "a")
      return menu
    }
    override func keyDown(with event: NSEvent) {
      if pane?.owner?.handleKey(event) != true { super.keyDown(with: event) }
    }
  }

  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
  override func cancelOperation(_ sender: Any?) { dismiss() }
  override func mouseDown(with event: NSEvent) {
    if !card.contains(convert(event.locationInWindow, from: nil)) { dismiss() }
  }
  override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
  override func otherMouseDown(with event: NSEvent) { mouseDown(with: event) }
  override func keyDown(with event: NSEvent) { handleKey(event) }
  override func performKeyEquivalent(with event: NSEvent) -> Bool { handleKey(event) }

  @discardableResult func handleKey(_ event: NSEvent) -> Bool {
    let editor = window?.firstResponder as? ResultTextView
    if editor?.hasMarkedText() == true { return false }
    if event.keyCode == 53 { dismiss(); return true }
    guard let editor, editor.pane?.owner === self else { return true }
    let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
    let key = event.charactersIgnoringModifiers?.lowercased()
    if key == "z" && (flags == .command || flags == [.command, .shift]) {
      editor.breakUndoCoalescing()
      if flags.contains(.shift) { editor.undoManager?.redo() } else { editor.undoManager?.undo() }
      return true
    }
    if flags == .command {
      switch key {
      case "a": editor.selectAll(nil)
      case "c": editor.copy(nil)
      case "x": editor.cut(nil)
      case "v": editor.paste(nil)
      default: return !(123...126).contains(event.keyCode)
      }
      return true
    }
    // Let AppKit handle typing, IME, selection and line breaks in either editor.
    return flags.contains(.command) && !(123...126).contains(event.keyCode)
  }

  static func cardFrame(selection: CGRect, in bounds: CGRect, expanded: Bool = false) -> CGRect {
    let area = bounds.insetBy(dx: min(12, bounds.width / 12), dy: min(12, bounds.height / 12))
    var frame = CGRect(origin: area.origin, size: NSSize(
      width: min(396, area.width), height: min(expanded ? 428 : 252, area.height)))
    let selection = selection.intersection(bounds)
    guard !selection.isEmpty else { return frame }
    frame.origin.y = min(area.maxY, max(area.minY + frame.height, selection.maxY)) - frame.height
    if selection.maxX + 12 + frame.width <= area.maxX {
      frame.origin.x = selection.maxX + 12
    } else if selection.minX - 12 - frame.width >= area.minX {
      frame.origin.x = selection.minX - 12 - frame.width
    } else {
      frame.origin.x = min(area.maxX - frame.width, max(area.minX, selection.maxX - frame.width))
      if selection.maxY + 12 + frame.height <= area.maxY {
        frame.origin.y = selection.maxY + 12
      } else if selection.minY - 56 - frame.height >= area.minY {
        frame.origin.y = selection.minY - 56 - frame.height
      } else if max(area.maxX - selection.maxX, selection.minX - area.minX) >= 272 {
        // Prefer a narrower card to covering the selected text.
        let onRight = area.maxX - selection.maxX >= selection.minX - area.minX
        frame.origin.x = onRight ? selection.maxX + 12 : area.minX
        frame.size.width = (onRight ? area.maxX : selection.minX - 12) - frame.minX
      }
    }
    return frame
  }

  override func layout() {
    super.layout()
    card = Self.cardFrame(selection: selection, in: bounds, expanded: !translation.isHidden)
    let x = card.minX, y = card.minY, top = card.maxY, right = card.maxX
    let separateNote = !applyButton.isHidden && card.width < 374
    let bodyHeight = max(4, card.height - (separateNote ? 74 : 52))
    let h = translation.isHidden ? bodyHeight : floor((bodyHeight - 4) / 2)
    original.frame = NSRect(x: x + 12, y: top - 4 - h, width: max(0, card.width - 24), height: h)
    translation.frame = original.frame.offsetBy(dx: 0, dy: -h - 4)
    close.frame = NSRect(x: right - 36, y: top - 37, width: 26, height: 26)
    let center = (isTranslating ? translation : original).frame.midY - 20
    status.frame = NSRect(x: x + 14, y: center - 10, width: max(0, card.width - 28), height: 20)
    progress.isHidden = !isReading || segments <= 1 || h < 110
    let progressWidth = min(210, max(0, card.width - 56))
    progress.frame = NSRect(x: card.midX - progressWidth / 2, y: center + 18, width: progressWidth, height: 10)
    spinner.isHidden = h < 110 || !progress.isHidden
    spinner.frame = NSRect(x: card.midX - 8, y: center + 14, width: 16, height: 16)
    applyButton.frame = NSRect(x: right - 120, y: y + 8, width: 111, height: 32)
    let end = applyButton.isHidden ? right - 9 : applyButton.frame.minX - 2
    translateButton.frame = NSRect(x: end - 99, y: y + 8, width: 99, height: 32)
    readButton.frame = translateButton.frame
    let noteWidth = separateNote ? card.width - 30 : translateButton.frame.minX - x - 20
    note.frame = NSRect(x: x + 15, y: y + (separateNote ? 44 : 15), width: max(0, noteWidth), height: 18)
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    let surface = NSBezierPath(roundedRect: card, xRadius: 16, yRadius: 16)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
    shadow.shadowOffset = NSSize(width: 0, height: -4)
    shadow.shadowBlurRadius = 16
    shadow.set()
    NSColor.windowBackgroundColor.setFill()
    surface.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSColor.separatorColor.setStroke()
    surface.stroke()
  }
}
