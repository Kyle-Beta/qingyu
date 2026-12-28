import AppKit
import Synchronization

// Keep the detector on the real Vision worker until the test deliberately
// releases it. The main actor can cancel, rename or clean memory meanwhile.
private final class ShelfDetector: Sendable {
  private let gate = DispatchSemaphore(value: 0)
  private let counts = Mutex((started: 0, returned: 0))
  var starts: Int { counts.withLock { $0.started } }
  var returned: Bool { counts.withLock { $0.returned > 0 } }
  func release() { gate.signal() }
  func read(_ lines: [CaptureLine]) -> [CaptureLine] {
    counts.withLock { $0.started += 1 }
    precondition(gate.wait(timeout: .now() + 12) == .success)
    counts.withLock { $0.returned += 1 }
    return lines
  }
}

@MainActor
func checkShelfVision(in scratch: URL) async throws {
  func wait(_ condition: () -> Bool, line: UInt = #line) async throws {
    let limit = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
    precondition(condition(), "Shelf OCR state timed out at \(line)")
  }
  let model = Model()
  let capture = model.capture
  let folder = scratch.appendingPathComponent("shelf-vision-\(UUID().uuidString)", isDirectory: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  model.scratch = folder.appendingPathComponent("managed", isDirectory: true)
  try FileManager.default.createDirectory(at: model.scratch, withIntermediateDirectories: true)
  let url = model.scratch.appendingPathComponent("source.png")
  let bitmap = CGContext(data: nil, width: 120, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  let png = NSBitmapImageRep(cgImage: bitmap.makeImage()!).representation(using: .png, properties: [:])!
  try png.write(to: url)
  let hidden = CaptureLine(text: "hidden", box: CGRect(x: 0.1, y: 0.2, width: 0.2, height: 0.1))
  let visible = CaptureLine(text: "visible", box: CGRect(x: 0.1, y: 0.6, width: 0.2, height: 0.1))
  let fresh = CaptureLine(text: "fresh", box: visible.box)
  let masks = try CaptureRedactions.restore([hidden.box])
  try masks.store(on: url)
  let defaults = capture.recognitionOptions
  guard case .seconds(let idle) = defaults.timeout, idle == 12,
    case .seconds(let first) = defaults.firstLimit, first == 45 else {
    preconditionFailure("Unexpected shelf OCR budget")
  }
  // A cancelled search may still be compiling a model on its worker. Further
  // keystrokes must not consume both workers or all four admission slots.
  let compiling = ShelfDetector()
  let search = Task {
    try await CaptureVision.run(priority: .utility) { _, begin in
      try begin()
      return compiling.read([hidden])
    }
  }
  try await wait { compiling.starts == 1 }
  search.cancel()
  do {
    _ = try await search.value
    preconditionFailure("Cancelled search published a result")
  } catch is CancellationError {}
  weak var queuedMasks: CaptureRedactions?
  for _ in 0..<3 {
    do {
      let pending = try CaptureRedactions.restore([hidden.box])
      queuedMasks = pending
      _ = try await CaptureVision.run(priority: .utility, timeout: .milliseconds(80)) { _, _ in
        pending.isEmpty
      }
      preconditionFailure("Overlapping searches took the foreground worker")
    } catch is CaptureVision.Timeout {}
    precondition(queuedMasks == nil, "Expired search retained its captured input")
  }
  try await withThrowingTaskGroup(of: Bool.self) { group in
    for _ in 0..<3 {
      group.addTask {
        do {
          return try await CaptureVision.run(priority: .utility, timeout: .seconds(5)) { _, _ in
            preconditionFailure("Cancelled search reached Vision")
          }
        } catch is CaptureVision.Busy { return true }
        catch is CancellationError { return false }
      }
    }
    guard try await group.next() == true else { preconditionFailure("No reserved OCR slot") }
    capture.recognitionOptions = .init(timeout: .seconds(2)) { _ in [hidden, visible] }
    capture.receive(url, model: model)
    try await wait { !capture.reading }
    precondition(capture.text == "visible" && !compiling.returned)
    group.cancelAll()
    for try await busy in group { precondition(!busy) }
  }
  compiling.release()
  let resumed = try await CaptureVision.run(priority: .utility) { _, _ in compiling.returned }
  precondition(resumed)
  print("PASS · cancelled and queued searches reserve foreground OCR capacity and recover after release")

  // An already expired segment must report a timeout even when the detector
  // throws before the timer runs. Preserve ordinary errors inside the budget.
  for expired in [true, false] {
    capture.recognitionOptions = .init(firstLimit: expired ? .nanoseconds(0) : .seconds(4)) { _ in
      throw CocoaError(.fileReadUnknown)
    }
    capture.receive(url, model: model)
    try await wait { !capture.reading }
    precondition(capture.recognitionState == (expired ? .timedOut : .failed))
    precondition(capture.canRetry && capture.text.isEmpty)
  }
  print("PASS · shelf OCR distinguishes deadline expiry from an in-budget detector failure")

  // Reproduce a 27-second model compilation on a scaled clock. The old
  // 24-second cutoff expired before the first strip could finish.
  let tick = 40
  let cold = ShelfDetector()
  capture.recognitionOptions = .init(
    timeout: .milliseconds(idle * tick), firstLimit: .milliseconds(first * tick)
  ) { loaded in
    precondition(loaded.savedBoxes == masks.savedBoxes)
    return cold.read([hidden, visible])
  }
  capture.receive(url, model: model)
  try await wait { cold.starts == 1 }
  let ready = ContinuousClock.now + .milliseconds(27 * tick)
  try await wait { capture.recognitionState == .waiting }
  model.memoryCleanup.start(model)
  try await wait { !model.memoryCleanup.running }
  try await ContinuousClock().sleep(until: ready)
  precondition(capture.recognitionState == .waiting && capture.text.isEmpty && !capture.canRetry)
  cold.release()
  try await wait { !capture.reading }
  precondition(cold.starts == 1 && !capture.failed && capture.text == "visible")
  print("PASS · shelf OCR survives a scaled 27-second cold start and cleanup with one masked request")

  let expired = ShelfDetector()
  capture.recognitionOptions = .init(timeout: .milliseconds(250), firstLimit: .milliseconds(550)) { _ in
    expired.read([visible])
  }
  capture.receive(url, model: model)
  try await wait { capture.recognitionState == .timedOut }
  precondition(capture.failed && capture.canRetry && capture.text.isEmpty && expired.starts == 1)
  let selected = model.selectedID
  capture.recognitionOptions = defaults
  capture.recognitionOptions.detect = { _ in [hidden, fresh] }
  capture.retryRecognition()
  try await wait { !capture.reading }
  expired.release()
  try await wait { expired.returned }
  precondition(capture.text == "fresh" && model.selectedID == selected && model.entries.count == 1)

  let old = ShelfDetector()
  capture.recognitionOptions.detect = { _ in old.read([visible]) }
  capture.receive(url, model: model)
  try await wait { old.starts == 1 }
  let renamed = folder.appendingPathComponent("renamed.png")
  try FileManager.default.moveItem(at: url, to: renamed)
  capture.recognitionOptions.detect = { _ in [hidden, fresh] }
  model.syncRenamed([RenameStep(from: url, to: renamed, stamp: nil)])
  try await wait { !capture.reading }
  old.release()
  try await wait { old.returned }
  precondition(capture.image == renamed && capture.text == "fresh" && !capture.failed)
  print("PASS · timed out and renamed shelf reads cannot overwrite a later masked result")

  let stopped = ShelfDetector()
  capture.recognitionOptions = .init(timeout: .milliseconds(250), firstLimit: .seconds(4)) { _ in
    stopped.read([visible])
  }
  // Re-enter through the managed directory and move the file while cancelled.
  try FileManager.default.moveItem(at: renamed, to: url)
  model.syncRenamed([RenameStep(from: renamed, to: url, stamp: nil)])
  capture.receive(url, model: model)
  try await wait { capture.recognitionState == .waiting }
  capture.cancelRecognition()
  precondition(!capture.reading && capture.canRetry && capture.recognitionState == .cancelled)
  stopped.release()
  try await wait { stopped.returned }
  try FileManager.default.createSymbolicLink(at: renamed, withDestinationURL: url)
  model.syncRenamed([RenameStep(from: url, to: renamed, stamp: nil)])
  capture.recognitionOptions = defaults
  capture.recognitionOptions.detect = { _ in preconditionFailure("Followed a managed link on retry") }
  capture.retryRecognition()
  try await wait { !capture.reading }
  precondition(capture.failed && capture.text.isEmpty)
  try FileManager.default.removeItem(at: renamed)
  print("PASS · cancelled shelf OCR can retry locally without downgrading managed source checks")

  let changed = ShelfDetector()
  capture.recognitionOptions.detect = { _ in changed.read([visible]) }
  capture.receive(url, model: model)
  try await wait { changed.starts == 1 }
  try CaptureRedactions.excludeAll.store(on: url)
  changed.release()
  try await wait { !capture.reading }
  precondition(capture.failed && capture.text.isEmpty)
  try masks.store(on: url)
  let cleared = ShelfDetector()
  capture.recognitionOptions.detect = { _ in cleared.read([visible]) }
  capture.retryRecognition()
  try await wait { cleared.starts == 1 }
  model.clear()
  cleared.release()
  try await wait { cleared.returned }
  precondition(capture.image == nil && capture.text.isEmpty && !capture.reading && !capture.canRetry)
  print("PASS · changed masks and cleared shelf items discard in-flight recognition")

  // Equal PNG bytes, and even identical masks, do not authorize a replacement
  // at the same path. A changed exclusion on the original inode must also stop
  // the detector before it sees any pixels. Only a fresh import may rebind it.
  enum Change: CaseIterable {
    case replaced, removedMask, weakerMask, movedReplacement, busy, cancelledBeforeOpen
    case renamedBeforeOpen, changedBeforeOpen, external, undo, implicitCommand
  }
  try FileManager.default.createDirectory(at: model.scratch, withIntermediateDirectories: true)
  for change in Change.allCases {
    let item = Model()
    item.scratch = model.scratch
    let source = (change == .external ? folder : item.scratch).appendingPathComponent("\(change).png")
    var destination = source
    try png.write(to: source, options: .atomic)
    try masks.store(on: source)
    let ocr = item.capture
    ocr.recognitionOptions.detect = { loaded in
      precondition(loaded.savedBoxes == masks.savedBoxes)
      if change == .busy { throw CaptureVision.Busy() }
      throw CaptureVision.Timeout()
    }
    ocr.receive(source, model: item, systemFile: change == .external)
    if change == .cancelledBeforeOpen { ocr.cancelRecognition() }
    if change != .cancelledBeforeOpen && change != .renamedBeforeOpen && change != .changedBeforeOpen {
      try await wait { !ocr.reading }
      precondition(ocr.canRetry && ocr.recognitionState == (change == .busy ? .busy : .timedOut))
    }
    if change == .undo { item.clearPage() }
    if change == .movedReplacement || change == .renamedBeforeOpen {
      destination = folder.appendingPathComponent("moved-\(change).png")
      try FileManager.default.moveItem(at: source, to: destination)
      item.syncRenamed([RenameStep(from: source, to: destination, stamp: nil)])
    }
    switch change {
    case .renamedBeforeOpen: break
    case .removedMask:
      precondition(removexattr(source.path, CaptureRedactions.pasteboardType.rawValue, XATTR_NOFOLLOW) == 0)
    case .weakerMask:
      try CaptureRedactions.restore([visible.box]).store(on: source)
    default:
      try png.write(to: destination, options: .atomic)
      if change == .movedReplacement { try masks.store(on: destination) }
    }
    ocr.recognitionOptions.detect = { _ in preconditionFailure("Adopted changed source in \(change)") }
    if change == .undo { item.undoClear() }
    else if change == .implicitCommand { ocr.receive(destination, model: item, systemFile: true) }
    else { ocr.retryRecognition() }
    try await wait { !ocr.reading }
    precondition(!ocr.canRetry && ocr.text.isEmpty && (ocr.failed || ocr.recognitionState == .cancelled))
    if change == .renamedBeforeOpen {
      // The user can explicitly reauthorize this real rename, even though
      // the original identity had not yet been read at the time of the move.
      item.add([destination])
      ocr.recognitionOptions.detect = { _ in [hidden, visible] }
      ocr.receive(destination, model: item, systemFile: true)
      try await wait { !ocr.reading }
      precondition(!ocr.failed && ocr.text == "visible")
    }
  }
  print("PASS · shelf retries, early cancellation, renames, undo and implicit commands retain source and mask identity")

  // Switching to another entry at the very same path must also retire the
  // search revision and retry authorization, including during a blocked read.
  enum GroupRead: CaseIterable { case complete, timedOut, cancelled, pending }
  for state in GroupRead.allCases {
    let item = Model(), detector = ShelfDetector()
    item.scratch = model.scratch
    let source = item.scratch.appendingPathComponent("group-\(state).png")
    try png.write(to: source)
    try CaptureRedactions.excludeAll.store(on: source)
    let previous = item.groupName
    item.add([source])
    let previousID = item.selectedID
    item.switchGroup("Other")
    try png.write(to: source, options: .atomic)
    let ocr = item.capture
    ocr.recognitionOptions.detect = { _ in
      switch state {
      case .complete: return [visible]
      case .timedOut: throw CaptureVision.Timeout()
      case .cancelled, .pending: return detector.read([visible])
      }
    }
    ocr.receive(source, model: item)
    switch state {
    case .complete: try await wait { ocr.text == visible.text }
    case .timedOut: try await wait { ocr.canRetry && ocr.recognitionState == .timedOut }
    case .cancelled, .pending:
      try await wait { detector.starts == 1 }
      if state == .cancelled {
        ocr.cancelRecognition()
        precondition(ocr.canRetry)
      }
    }
    let revision = ocr.textID
    item.switchGroup(previous)
    precondition(item.selectedID == previousID && item.entries.first?.url == source)
    precondition(ocr.image == nil && ocr.text.isEmpty && ocr.textID != revision)
    precondition(!ocr.canRetry && ocr.recognitionState == .idle)
    if detector.starts > 0 {
      detector.release()
      try await wait { detector.returned }
      precondition(ocr.text.isEmpty && ocr.recognitionState == .idle)
    }
  }
  print("PASS · switching shelf groups invalidates same-path OCR results, retries and pending reads")

  // All replacement targets predate receipt, so checking only the opened
  // image's ctime would silently adopt a different, unmarked screenshot.
  enum PathChange: CaseIterable {
    case stableLink, fileToLink, parent, linkTargetParent, linkChain
  }
  let files = FileManager.default
  for change in PathChange.allCases {
    let root = folder.appendingPathComponent("path-\(change)")
    let parent = root.appendingPathComponent("parent")
    let other = root.appendingPathComponent("other")
    for location in [parent, other] {
      try files.createDirectory(at: location, withIntermediateDirectories: true)
      try png.write(to: location.appendingPathComponent("image.png"))
    }
    let first = parent.appendingPathComponent("image.png")
    let second = other.appendingPathComponent("image.png")
    try masks.store(on: first)
    let target = root.appendingPathComponent("target.png")
    let alias = root.appendingPathComponent("alias.png")
    try files.createSymbolicLink(at: target, withDestinationURL: first)
    try files.createSymbolicLink(at: alias, withDestinationURL: target)
    let path = change == .parent || change == .fileToLink ? first : alias
    let item = Model()
    item.scratch = model.scratch
    item.setShelfPanelVisible(true)
    let ocr = item.capture
    ocr.recognitionOptions.detect = { loaded in
      precondition(change == .stableLink && loaded.savedBoxes == masks.savedBoxes)
      return [hidden, visible]
    }
    ocr.receive(path, model: item, systemFile: true)
    switch change {
    case .stableLink:
      // The received link still anchors its own directory even if a
      // completely unrelated file has appeared next to it.
      try png.write(to: root.appendingPathComponent("sibling.png"))
    case .fileToLink, .linkChain:
      let swapped = change == .fileToLink ? first : target
      try files.removeItem(at: swapped)
      try files.createSymbolicLink(at: swapped, withDestinationURL: second)
    case .parent, .linkTargetParent:
      try files.moveItem(at: parent, to: root.appendingPathComponent("old"))
      try files.moveItem(at: other, to: parent)
      // A sibling write updates both directory clocks and must not make the
      // replacement look like a harmless metadata change.
      try png.write(to: parent.appendingPathComponent("sibling.png"))
    }
    let entry = item.entries.first!
    await item.preview(entry)
    try await wait { !ocr.reading }
    if change == .stableLink {
      precondition(ocr.text == "visible" && item.previews[entry.id] != nil)
    } else {
      precondition(ocr.recognitionState == .sourceChanged && ocr.text.isEmpty)
      precondition(entry.imageSource == nil && item.previews[entry.id] == nil)
    }
  }
  print("PASS · first shelf OCR and preview reject swapped links and parent directories but allow stable external links")
}
