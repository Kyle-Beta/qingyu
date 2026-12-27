import AppKit

// Drive the real panel and Vision queue, replacing only the system detector.
// The detector cannot publish partial text while its first strip is blocked.
@MainActor
func checkOCRPanelDeadlines() async throws {
  let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 520, height: 480),
    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
  let host = panel.contentView!
  let board = NSPasteboard.withUniqueName()
  let generation = board.changeCount
  let previous = CaptureOCRView.translationProvider
  defer {
    CaptureOCRView.current(in: host)?.dismiss()
    CaptureOCRView.translationProvider = previous
    board.releaseGlobally()
  }
  var requests = [[String]]()
  CaptureOCRView.translationProvider = {
    .init(name: "Local fixture") { text, _ in
      requests.append(text)
      return ["测试"]
    }
  }
  func wait(until ready: () -> Bool) async throws {
    let limit = ContinuousClock.now + .seconds(5)
    while !ready(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
    precondition(ready(), "OCR panel did not reach the expected state")
  }
  func button(_ title: String, in dialog: CaptureOCRView) -> NSButton {
    dialog.subviews.compactMap { $0 as? NSButton }.first { $0.title == title && !$0.isHidden }!
  }
  func label(_ text: String, in dialog: CaptureOCRView) -> Bool {
    dialog.subviews.compactMap { $0 as? NSTextField }.contains { !$0.isHidden && $0.stringValue == text }
  }
  func checkLabels(_ dialog: CaptureOCRView) {
    dialog.layoutSubtreeIfNeeded()
    for field in dialog.subviews.compactMap({ $0 as? NSTextField }) where !field.isHidden {
      precondition(field.fittingSize.width <= field.frame.width, "Truncated OCR status")
    }
  }
  func show(height: Int, gate: DispatchSemaphore, value: String) -> CaptureOCRView {
    let image = CGContext(data: nil, width: 64, height: height, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    // Exercise the minimum-width side card, including its bottom note.
    let selection = CGRect(x: 12, y: 12, width: 224, height: 456)
    precondition(CaptureOCRView.cardFrame(selection: selection, in: host.bounds).width == 260)
    CaptureOCRView.present(in: host, selection: selection, pixels: image, excluding: .empty,
      copyBoard: board, translate: true)
    let dialog = CaptureOCRView.current(in: host)!
    dialog.recognitionFixture = (.milliseconds(250), { _, begin in
      try begin()
      precondition(gate.wait(timeout: .now() + 8) == .success)
      if height > 4096 { try begin() }
      return [CaptureLine(text: value, box: .zero)]
    })
    return dialog
  }

  let slow = "本机识别较慢，正在等待…"
  let cancelledGate = DispatchSemaphore(value: 0)
  let cancelled = show(height: 64, gate: cancelledGate, value: "Discarded")
  try await wait { label(slow, in: cancelled) }
  checkLabels(cancelled)
  let cancel = button("取消识别", in: cancelled)
  precondition(cancel.isEnabled && cancelled.bounds.contains(cancel.frame))
  precondition(cancelled.isReading && !cancelled.isTranslating && cancelled.recognizedText.isEmpty)
  cancel.performClick(nil)
  precondition(!cancelled.isReading && cancelled.superview == nil)

  let gate = DispatchSemaphore(value: 0)
  let dialog = show(height: 4200, gate: gate, value: "Local result")
  cancelledGate.signal()
  try await wait { label(slow, in: dialog) }
  precondition(dialog.isReading && dialog.recognizedText.isEmpty && requests.isEmpty)
  gate.signal()
  try await wait { !dialog.isReading }
  precondition(cancelled.recognizedText.isEmpty && dialog.recognizedText == "Local result")
  checkLabels(dialog)
  precondition(label("本机识别，请手动翻译", in: dialog))
  precondition(!dialog.isTranslating && requests.isEmpty && board.changeCount == generation)
  let editor = panel.firstResponder as! NSTextView
  precondition(editor.selectedRange() == NSRange(location: 0, length: 0))
  precondition(!editor.undoManager!.canUndo && editor.writingToolsBehavior == .none)
  button("AI 翻译", in: dialog).performClick(nil)
  try await wait { !dialog.isTranslating }
  precondition(requests == [["Local result"]] && dialog.translatedText == "测试")
  precondition(board.changeCount == generation)
  dialog.dismiss()
  precondition(editor.string.isEmpty && dialog.translatedText.isEmpty)
  let disconnectedGate = DispatchSemaphore(value: 0)
  let offline = show(height: 64, gate: disconnectedGate, value: "Offline")
  try await wait { label(slow, in: offline) }
  CaptureOCRView.translationProvider = { nil }
  disconnectedGate.signal()
  try await wait { !offline.isReading && label("AI 未连接", in: offline) }
  precondition(!button("AI 翻译", in: offline).isEnabled && offline.recognizedText == "Offline")
  precondition(requests.count == 1 && board.changeCount == generation)
  print("PASS · narrow OCR notes fit and a disconnected provider keeps translation disabled")
  print("PASS · cold OCR stays cancellable, discards a closed read and requires a fresh translation action")
}

@MainActor
func checkHiddenPinOCR() async throws {
  let pins = PinnedPictures()
  let board = NSPasteboard.withUniqueName()
  let generation = board.changeCount
  let previous = CaptureOCRView.translationProvider
  defer {
    pins.closeAll()
    CaptureOCRView.translationProvider = previous
    board.releaseGlobally()
  }
  let bounds = CGRect(x: 0, y: 0, width: 520, height: 480)
  let panel = EditorPanel(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
  panel.alphaValue = 0
  panel.ignoresMouseEvents = true
  let host = CaptureCanvas(frame: bounds)
  host.copyBoard = board
  panel.contentView = host
  let pixels = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
  let image = NSImage(cgImage: pixels, size: .zero)
  host.editPin(image, in: bounds)
  pins.attachPinFixture(image, editor: panel)
  let group = pins.activeGroup
  precondition(pins.annotating)

  var requests = [[String]]()
  var pending: CheckedContinuation<[String], Never>?
  var returned = false
  CaptureOCRView.translationProvider = {
    .init(name: "Pin fixture") { rows, _ in
      requests.append(rows)
      if requests.count > 1 { return ["Accepted"] }
      // Ignore cancellation like a provider that already sent the request.
      defer { returned = true }
      return await withCheckedContinuation { pending = $0 }
    }
  }
  func wait(until ready: () -> Bool) async throws {
    let limit = ContinuousClock.now + .seconds(5)
    while !ready(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
    precondition(ready(), "Unexpected hidden pin OCR state")
  }

  let started = DispatchGroup()
  started.enter()
  let gate = DispatchSemaphore(value: 0)
  CaptureOCRView.present(in: host, selection: bounds, pixels: pixels, excluding: .empty,
                         copyBoard: board, translate: true)
  let reading = CaptureOCRView.current(in: host)!
  reading.recognitionFixture = (.seconds(4), { _, begin in
    try begin()
    started.leave()
    precondition(gate.wait(timeout: .now() + 5) == .success)
    return [CaptureLine(text: "Discard", box: .zero)]
  })
  try await wait { started.wait(timeout: .now()) == .success }
  pins.toggleVisibility()
  gate.signal()
  precondition(!pins.annotating && reading.superview == nil && !reading.isReading)
  pins.toggleVisibility()
  precondition(pins.annotating && CaptureOCRView.current(in: host) == nil)

  CaptureOCRView.present(in: host, selection: bounds, pixels: pixels, excluding: .empty,
                         copyBoard: board)
  let dialog = CaptureOCRView.current(in: host)!
  dialog.recognitionFixture = (.seconds(4), { _, begin in
    try begin()
    return [CaptureLine(text: "Local", box: .zero)]
  })
  try await wait { !dialog.isReading }
  precondition(requests.isEmpty && reading.recognizedText.isEmpty)
  let editor = panel.firstResponder as! NSTextView
  precondition(panel.isVisible && editor.inputContext != nil)
  editor.insertText("Edited", replacementRange: NSRange(location: 0, length: 5))
  let translate = dialog.subviews.compactMap { $0 as? NSButton }.first { $0.title == "AI 翻译" }!
  translate.performClick(nil)
  try await wait { pending != nil }
  precondition(pins.createGroup("Other", activate: true))
  precondition(!pins.annotating && !dialog.isTranslating && dialog.recognizedText == "Edited")
  precondition(!panel.isVisible && editor.inputContext == nil)
  pending?.resume(returning: ["Stale"])
  try await wait { returned }
  pins.switchGroup(group)
  precondition(pins.annotating && dialog.translatedText.isEmpty && requests == [["Edited"]])
  precondition(panel.isVisible && editor.inputContext != nil)
  translate.performClick(nil)
  try await wait { !dialog.isTranslating }
  pins.toggleVisibility()
  precondition(dialog.translatedText == "Accepted" && dialog.recognizedText == "Edited")
  precondition(!panel.isVisible && editor.inputContext == nil)
  print("PASS · hidden pin suspends OCR input, switching back preserves edits and re-enables input")
  pins.closeAll()
  precondition(dialog.superview == nil && editor.string.isEmpty && dialog.translatedText.isEmpty)
  precondition(board.changeCount == generation)
  print("PASS · hidden pins cancel pending OCR and translation, preserve edits and clear text on close")
}
