import ScreenCaptureKit

// No permission check or capture. Drive the production delegate paths in the
// orders ScreenCaptureKit can deliver them, including a missing completion.
private final class RecordingStreamStub: RecordingStream {
  var start: (@Sendable (Error?) -> Void)?
  var stop: (@Sendable (Error?) -> Void)?
  var stops = 0
  var rejectDetach = false
  var detached: SCRecordingOutput?

  func startCapture(completionHandler: (@Sendable (Error?) -> Void)?) { start = completionHandler }
  func stopCapture(completionHandler: (@Sendable (Error?) -> Void)?) {
    stops += 1
    stop = completionHandler
  }
  func removeRecordingOutput(_ recordingOutput: SCRecordingOutput) throws {
    if rejectDetach { throw NSError(domain: "RecordingFixture", code: 2) }
    detached = recordingOutput
  }
}

@MainActor
func checkRecordingRegression() async throws {
  let desktop = Desktop(), model = desktop.model, recorder = model.screenRecorder
  // close() clears input, rows and feedback. Seed only the in-memory session
  // so these keyboard-path checks never open a window or start indexing.
  func checkCommand(_ phase: ScreenRecorder.Phase) {
    precondition(recorder.phase == phase)
    let commands = desktop.commands, record = PaletteItem(.record, "屏幕录制", "record.circle")
    commands.input = .text("fixture")
    commands.rows = [record]
    for feedback in ["", "unchanged"] {
      commands.feedback = feedback
      commands.execute(record)
      precondition(recorder.phase == phase && commands.input?.text == "fixture")
      precondition(commands.rows.map(\.id) == [record.id] && commands.feedback == feedback)
    }
  }
  do {
    _ = try await ScreenRecorder.excludedApplication(in: [], fallback: { [] })
    preconditionFailure("An empty exclusion must never be used to record the display")
  } catch ScreenRecorder.OutputError.missingExclusion {}
  let bounds = CGRect(x: 0, y: 0, width: 160, height: 90)
  precondition(RecordingRegionPicker.valid(bounds, in: bounds))
  precondition(!RecordingRegionPicker.valid(bounds.offsetBy(dx: 1, dy: 0), in: bounds))
  precondition(!RecordingRegionPicker.valid(.infinite, in: bounds))
  precondition(RecordingRegionPicker.selection(from: .zero, to: CGPoint(x: CGFloat.infinity, y: 40), in: bounds) == nil)
  print("PASS · recording refuses empty self-exclusion and invalid capture coordinates")
  let large = CGRect(x: 120, y: 180, width: 3000, height: 1800)
  let wider = CGRect(x: 120, y: 180, width: 3001, height: 1800)
  precondition(RecordingRegionPicker.selectionDamage(from: large, to: large).isEmpty)
  let strip = RecordingRegionPicker.selectionDamage(from: large, to: wider)
  precondition(strip.count == 1 && strip[0].width <= 8 && strip[0].contains(CGPoint(x: large.maxX, y: large.midY)))
  let small = CGRect(x: 18, y: 24, width: 96, height: 48)
  for next: CGRect? in [nil, bounds, small.offsetBy(dx: -3, dy: 4), small.offsetBy(dx: 100, dy: 0)] {
    let changes = RecordingRegionPicker.selectionDamage(from: small, to: next)
    for x in 0..<220 {
      for y in 0..<92 {
        let point = CGPoint(x: x, y: y)
        func fill(_ rect: CGRect?) -> Int {
          guard let rect else { return 0 }
          return rect.contains(point) ? 2 : rect.insetBy(dx: -2, dy: -2).contains(point) ? 1 : 0
        }
        if fill(small) != fill(next) { precondition(changes.contains { $0.contains(point) }) }
      }
    }
  }
  print("PASS · recording drag invalidates changed strips, including reversed edges and erased outlines")

  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  let failed = NSError(domain: "RecordingFixture", code: 1)
  let picker = RecordingWindowPicker()
  do {
    _ = try await picker.awaitSelection {
      picker.contentSharingPickerStartDidFailWithError(failed)
      picker.contentSharingPickerStartDidFailWithError(NSError(domain: "RecordingFixture", code: 2))
    }
    preconditionFailure("Synchronous picker failures must resume the waiting request")
  } catch {
    precondition((error as NSError).code == failed.code)
  }
  print("PASS · immediate and duplicate recording picker failures resolve only once")

  func waitFor(_ condition: () -> Bool, line: UInt = #line) async throws {
    let limit = ContinuousClock.now + .seconds(4)
    while !condition(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
    precondition(condition(), "Recording lifecycle stalled", line: line)
  }
  func begin(_ stream: RecordingStreamStub, timeout: Duration = .milliseconds(250)) async throws -> SCRecordingOutput {
    model.error = ""
    let url = folder.appendingPathComponent(UUID().uuidString + ".mp4")
    return try await recorder.startFixture(model, stream: stream, timeout: timeout) { url }!
  }

  let hung = RecordingStreamStub()
  let aborted = try await begin(hung, timeout: .milliseconds(30))
  try await waitFor { recorder.phase == .idle }
  precondition(model.error.contains("启动超时") && hung.detached === aborted && hung.stops == 1)

  let slow = RecordingStreamStub()
  var resolved: CheckedContinuation<URL, Never>?
  let volume = Task {
    try await recorder.startFixture(model, stream: slow, timeout: .milliseconds(30)) {
      await withCheckedContinuation { resolved = $0 }
    } == nil
  }
  try await waitFor { resolved != nil && recorder.phase == .idle }
  let interrupted = RecordingStreamStub()
  interrupted.rejectDetach = true
  let current = try await begin(interrupted)
  resolved?.resume(returning: folder.appendingPathComponent("late.mp4"))
  let discarded = try await volume.value
  precondition(discarded && slow.start == nil && recorder.phase == .starting)
  let lateStart = hung.start!
  DispatchQueue.global(qos: .userInitiated).async { lateStart(nil) }
  recorder.recordingOutputDidStartRecording(aborted)
  recorder.recordingOutput(aborted, didFailWithError: failed)
  recorder.streamStopped(hung, error: failed)
  recorder.recordingOutputDidStartRecording(current)
  try await waitFor { recorder.phase == .recording && hung.stops == 2 }
  try await Task.sleep(for: .milliseconds(300))
  precondition(recorder.phase == .recording && model.error.isEmpty && interrupted.stops == 0)
  recorder.stop()
  recorder.stop()
  precondition(interrupted.stops == 1 && recorder.phase == .saving)
  recorder.streamStopped(interrupted, error: failed)
  interrupted.stop?(failed)
  try await waitFor { recorder.phase == .idle }
  precondition(model.error.contains("中断") && interrupted.stops == 1 && !recorder.stopIndicatorEnabled)
  print("PASS · recording startup deadline, late stream isolation and interruption during stop")

  let saving = RecordingStreamStub()
  let pending = try await begin(saving)
  recorder.recordingOutputDidStartRecording(pending)
  try await waitFor { recorder.phase == .recording }
  recorder.stop()
  let delayed = saving.stop
  try await waitFor { recorder.phase == .idle }
  precondition(model.error.contains("保存超时") && saving.detached === pending && saving.stops == 2)

  let retry = RecordingStreamStub()
  let final = try await begin(retry, timeout: .seconds(3))
  checkCommand(.starting)
  recorder.recordingOutputDidStartRecording(final)
  try await waitFor { recorder.phase == .recording }
  recorder.stop()
  checkCommand(.saving)
  print("PASS · pending recording commands preserve the search session and its feedback")
  let retryStop = retry.stop!
  DispatchQueue.global(qos: .userInitiated).async {
    delayed?(failed)
    retryStop(failed)
  }
  try await waitFor { recorder.phase == .recording }
  precondition(model.error.contains("重试"))
  recorder.stop()
  precondition(retry.stops == 2 && recorder.phase == .saving)
  recorder.recordingOutputDidFinishRecording(final)
  retry.stop?(failed)
  try await waitFor { recorder.phase == .idle }
  precondition(model.error.contains("验证失败") && model.entries.isEmpty)
  print("PASS · recording stop timeout, stop retry and invalid output isolation")

  // A timed-out start never created a stop button. If the output cannot be
  // detached, a late start is still possible and must stay under user control.
  let uncertain = RecordingStreamStub()
  uncertain.rejectDetach = true
  let late = try await begin(uncertain, timeout: .milliseconds(80))
  try await waitFor { recorder.phase == .recording }
  precondition(uncertain.stops == 1 && recorder.stopIndicatorEnabled && model.error.contains("可能仍在录制"))
  uncertain.stop?(failed)
  recorder.recordingOutputDidStartRecording(late)
  try await Task.sleep(for: .milliseconds(120))
  precondition(recorder.stopIndicatorEnabled && model.error.contains("可能仍在录制"))
  recorder.stop()
  precondition(uncertain.stops == 2)
  uncertain.stop?(nil)
  try await waitFor { recorder.phase == .idle }
  precondition(!recorder.stopIndicatorEnabled && uncertain.stops == 2 && model.error.contains("保存超时"))

  // A stream may own its pending callbacks. Keeping the callbacks alive
  // after the session ends must not retain the stream or its output.
  weak var released: RecordingStreamStub?
  let callbacks: [@Sendable (Error?) -> Void]
  do {
    let denied = RecordingStreamStub()
    denied.rejectDetach = true
    _ = try await begin(denied, timeout: .milliseconds(50))
    try await waitFor { recorder.phase == .recording }
    recorder.stop()
    denied.start?(failed)
    try await waitFor { recorder.phase == .idle }
    precondition(!recorder.stopIndicatorEnabled && denied.stops == 2 && model.error.contains("启动失败"))

    released = denied
    callbacks = [denied.start!, denied.stop!]
  }
  try await waitFor { released == nil }
  withExtendedLifetime(callbacks) {}
  print("PASS · background capture completions and released recording streams")

  let blocked = RecordingStreamStub()
  blocked.rejectDetach = true
  let active = try await begin(blocked)
  recorder.recordingOutputDidStartRecording(active)
  try await waitFor { recorder.phase == .recording }
  recorder.stop()
  let firstStop = blocked.stop
  try await waitFor { recorder.phase == .recording && blocked.stops == 2 }
  precondition(recorder.stopIndicatorEnabled && model.error.contains("可能仍在录制"))
  blocked.stop?(failed)
  recorder.stop()
  firstStop?(nil)
  try await waitFor { recorder.phase == .idle }
  precondition(!recorder.stopIndicatorEnabled && blocked.stops == 3 && model.entries.isEmpty)
  print("PASS · unconfirmed start and stop retain retry controls until capture is confirmed stopped")
}
