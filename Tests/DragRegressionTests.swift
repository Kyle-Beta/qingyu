import AppKit

func checkDragRegression() {
  let left = CGRect(x: -1280, y: 0, width: 1280, height: 720)
  let right = CGRect(x: 0, y: 0, width: 1440, height: 900)
  let above = left.offsetBy(dx: 0, dy: left.height)
  let top = CGPoint(x: -900, y: left.maxY)
  precondition(WindowLayout.display(at: top, in: [right, left], frame: \.self) == left)
  precondition(WindowLayout.display(at: top, in: [left, above], frame: \.self) == above)
  precondition(WindowLayout.display(at: .init(x: 0, y: 250), in: [left, right], frame: \.self) == right)
  let adjacent = left.offsetBy(dx: left.width, dy: 0)
  for order in [[left, adjacent], [adjacent, left]] {
    for y in [left.maxY - 0.5, left.maxY, left.maxY + 0.5] {
      precondition(WindowLayout.display(at: .init(x: 0, y: y), in: order, frame: \.self) == adjacent)
      precondition(WindowLayout.display(at: .init(x: -0.25, y: y), in: order, frame: \.self) == left)
    }
  }
  let window = CGRect(x: -1200, y: 140, width: 1000, height: 800)
  let grab = CGPoint(x: -820, y: 927)
  var plain = SplitDragGesture(grab: grab, requiresShift: false)
  precondition(plain.hitsTitleBar(window))
  precondition(!plain.hitsTitleBar(window.offsetBy(dx: 0, dy: 100)))
  precondition(!plain.hitsTitleBar(window.offsetBy(dx: 1000, dy: 0)))
  precondition(plain.step(.flagsChanged, shift: true) == .wait)
  precondition(plain.step(.leftMouseUp, shift: false) == .cancel)

  var fast = SplitDragGesture(grab: grab, requiresShift: false)
  precondition(fast.step(.leftMouseDragged, shift: false) == .preview)
  precondition(fast.step(.leftMouseUp, shift: false) == .commit)

  var shifted = SplitDragGesture(grab: grab, requiresShift: true)
  precondition(shifted.step(.leftMouseDragged, shift: true) == .preview)
  precondition(shifted.step(.flagsChanged, shift: false) == .cancel)
  precondition(shifted.step(.leftMouseUp, shift: false) == .cancel)
  print("PASS · edge snap ignores clicks, preserves fast drags and cancels on Shift release")
}

@MainActor
func checkEdgeLayout(_ desktop: Desktop) async throws {
  let screen = NSScreen.main!
  let visible = screen.visibleFrame
  let corner = CGPoint(x: screen.frame.minX + 3, y: screen.frame.minY + 3)
  let frame = CGRect(x: visible.midX - 180, y: visible.midY - 120, width: 360, height: 240)
  let window = NSWindow(contentRect: frame, styleMask: [.resizable, .borderless],
                        backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  window.orderFrontRegardless()
  let split = desktop.split
  defer { split.dismiss(); window.orderOut(nil) }
  for trigger in [SplitController.Trigger.option, .shortcut] {
    window.setFrame(frame, display: true)
    split.show(holding: trigger, localWindow: window, at: corner)
    split.hover(.right, inside: true)
    precondition(split.selection == .right)
    split.release(option: trigger == .option)
    precondition(split.selection == .right && window.frame == frame)
    split.hover(.right, inside: false)
    precondition(split.selection == nil)
    split.dismiss()
    split.show(holding: trigger, localWindow: window, at: corner)
    guard let panel = NSApp.windows.first(where: { $0.title == "窗口分屏" && $0.isVisible }) else {
      fatalError("missing edge panel")
    }
    precondition(visible.contains(panel.frame) && !panel.ignoresMouseEvents)
    split.hover(.right, inside: true)
    let flags: NSEvent.ModifierFlags = trigger == .option ? .option : [.control, .option]
    for layout in [WindowLayout.right, .rightThird, .rightWide] {
      for kind in [NSEvent.EventType.keyDown, .keyUp] {
        let key = NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: flags, timestamp: 1,
          windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
          isARepeat: false, keyCode: 124)!
        precondition(split.key(key))
      }
      split.hover(.right, inside: false)
      split.hover(.left, inside: true)
      precondition(split.selection == layout && window.frame == frame)
    }
    split.release(option: trigger == .option)
    for _ in 0..<100 where window.frame == frame { try await Task.sleep(for: .milliseconds(10)) }
    let expected = WindowLayout.rightWide.frame(in: visible, current: frame, original: nil,
      gap: CGFloat(desktop.model.profile.splitGap))
    precondition(!panel.isVisible && window.frame == expected)
  }
  split.show(holding: .option, localWindow: window, at: corner)
  split.release(option: true)
  precondition(NSApp.windows.contains { $0.title == "窗口分屏" && $0.isVisible && !$0.ignoresMouseEvents })
  print("PASS · edge layout accepts held Option and shortcut cycling, release and click fallback")
}

@MainActor
final class FixtureDrag: NSObject, NSDraggingInfo {
  init(_ pb: NSPasteboard) { draggingPasteboard = pb }
  let draggingPasteboard: NSPasteboard
  var draggingDestinationWindow: NSWindow? { nil }
  var draggingSourceOperationMask: NSDragOperation = .copy
  var draggingLocation: NSPoint { NSPoint(x: 245, y: 190) }
  var draggedImageLocation: NSPoint { draggingLocation }
  nonisolated var draggedImage: NSImage? { nil }
  var draggingSource: Any? { nil }
  var draggingSequenceNumber = 1
  func slideDraggedImage(to: NSPoint) {}
  nonisolated override func namesOfPromisedFilesDropped(atDestination: URL) -> [String]? { nil }
  var draggingFormation: NSDraggingFormation = .none
  var animatesToDestination: Bool = false
  var numberOfValidItemsForDrop: Int = 1
  func enumerateDraggingItems(
    options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
    searchOptions: [NSPasteboard.ReadingOptionKey: Any],
    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
  ) {}
  var springLoadingHighlight: NSSpringLoadingHighlight { .none }
  func resetSpringLoading() {}
}

@MainActor
func checkTopDrop(in root: URL) throws {
  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  let file = root.appendingPathComponent("顶端投放 #1.txt")
  try Data("drop".utf8).write(to: file)
  defer { try? FileManager.default.removeItem(at: file) }
  precondition(board.writeObjects([file as NSURL, "备注" as NSString]))
  let desktop = Desktop()
  let model = desktop.model
  let strip = DropArea(model: model, sensor: true)
  let card = DropArea(model: model, sensor: true)
  let drag = FixtureDrag(board)
  let point = NSPoint(x: 350, y: 720)
  var commits = 0
  card.didDrop = { commits += 1; desktop.dropCommitted = true }
  defer { desktop.endTracking() }

  // A late exit from the strip must not clear the highlighted card.
  precondition(strip.draggingEntered(drag) == .copy && card.draggingEntered(drag) == .copy)
  strip.draggingExited(drag)
  precondition(model.hover && !strip.performDragOperation(drag))
  desktop.tracking = Timer(timeInterval: 1, repeats: false) { _ in }
  desktop.temporary = true
  desktop.releaseDrag(at: point, now: 10)
  desktop.releaseDrag(at: point, now: 10.45)
  precondition(desktop.tracking != nil && desktop.temporary && model.files.isEmpty && model.draft.isEmpty)
  precondition(card.prepareForDragOperation(drag))
  drag.draggingSourceOperationMask = []
  precondition(card.performDragOperation(drag))
  precondition(!card.performDragOperation(drag))
  card.draggingEnded(drag)
  desktop.releaseDrag(at: point, now: 10.5)
  precondition(desktop.tracking == nil && !model.hover && commits == 1)
  precondition(model.files == [file] && model.draft == "备注" && !model.editing)
  precondition(model.shelfFeedback.contains("已放入 2 项"))

  desktop.temporary = false
  desktop.dropCommitted = false
  drag.draggingSourceOperationMask = .copy
  drag.draggingSequenceNumber += 1
  precondition(card.draggingEntered(drag) == .copy)
  card.draggingExited(drag)
  precondition(!card.prepareForDragOperation(drag) && !card.performDragOperation(drag))
  precondition(card.draggingEntered(drag) == .copy)
  drag.draggingSourceOperationMask = .move
  precondition(card.draggingUpdated(drag).isEmpty && !model.hover && !card.performDragOperation(drag))
  drag.draggingSourceOperationMask = .copy
  precondition(card.draggingEntered(drag) == .copy)
  desktop.tracking = Timer(timeInterval: 1, repeats: false) { _ in }
  desktop.releaseDrag(at: point, now: 20)
  desktop.releaseDrag(at: point, now: 21.1)
  precondition(desktop.tracking == nil && !model.hover && !card.performDragOperation(drag))

  // The final operation can change without a draggingUpdated callback.
  for operation in [NSDragOperation.move, .link] {
    drag.draggingSequenceNumber += 1
    drag.draggingSourceOperationMask = .copy
    precondition(card.draggingEntered(drag) == .copy)
    drag.draggingSourceOperationMask = operation
    precondition(!card.prepareForDragOperation(drag) && !card.performDragOperation(drag))
    card.draggingExited(drag)
    precondition(!model.hover && commits == 1 && !desktop.dropCommitted)
  }
  drag.draggingSourceOperationMask = .copy

  // Reading a rejected batch must not report a successful drop.
  board.clearContents()
  drag.draggingSequenceNumber += 1
  precondition(card.draggingEntered(drag) == .copy && card.prepareForDragOperation(drag))
  precondition(!card.performDragOperation(drag) && !model.error.isEmpty)
  precondition(model.shelfFeedback.isEmpty)
  precondition(!desktop.dropCommitted && commits == 1 && model.files == [file] && model.draft == "备注")
  // The next Finder-style drop must still work and report duplicates.
  let second = root.appendingPathComponent("顶端投放 #2.txt")
  try Data("next".utf8).write(to: second)
  defer { try? FileManager.default.removeItem(at: second) }
  board.clearContents()
  precondition(board.writeObjects([file as NSURL, second as NSURL]))
  drag.draggingSequenceNumber += 1
  precondition(card.draggingEntered(drag) == .copy)
  precondition(card.prepareForDragOperation(drag) && card.performDragOperation(drag))
  precondition(model.files == [file, second] && model.draft == "备注" && model.error.isEmpty)
  precondition(model.shelfFeedback == "已放入 1 项 · 另 1 项已在组内" && commits == 2)
  model.removeWithUndo([model.entries[0].id])
  let removal = model.clearNotice
  precondition(!removal.isEmpty && model.files == [second])
  board.clearContents()
  precondition(board.writeObjects([second as NSURL]))
  drag.draggingSequenceNumber += 1
  precondition(card.draggingEntered(drag) == .copy && card.performDragOperation(drag))
  precondition(model.shelfFeedback.contains("1 项已在组内") && model.clearNotice == removal)
  model.undoClear()
  precondition(model.files == [file, second] && commits == 3)
  print("PASS · inline duplicate receipt preserves undo of the preceding removal")
  print("PASS · top drop survives delayed release, commits once and skips cancelled or failed imports")
}

@MainActor
func checkShakeTransfer(in root: URL) async throws {
  let screen = NSScreen.screens.first!
  let desktop = Desktop()
  let model = desktop.model
  let profile = model.profile
  let desktopPanel = IslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
  desktop.panel = desktopPanel
  desktopPanel.isReleasedWhenClosed = false
  desktopPanel.model = model
  desktopPanel.contentView = DropArea(model: model)
  model.profile.motion = false
  model.profile.sensitivity = 1
  model.shakeEnabled = true
  model.automatic = false
  model.notice.desktop = desktop
  model.notice.suspended = true
  model.live.organizationNotice("shake fixture", failed: true)
  var receipts = 0
  model.receivedDrop = { [weak desktop] in
    receipts += 1
    desktop?.receivedDrop(now: 100)
  }
  defer {
    desktop.endTracking()
    desktop.hide()
    model.profile = profile
  }
  let file = root.appendingPathComponent("摇晃投送.txt")
  try Data("shake".utf8).write(to: file)
  defer { try? FileManager.default.removeItem(at: file) }
  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  precondition(board.writeObjects([file as NSURL]))
  let drag = FixtureDrag(board)
  let from = NSPoint(x: screen.frame.midX, y: screen.frame.maxY - 188)
  let away = NSPoint(x: screen.frame.minX, y: screen.frame.minY)
  func startShake() -> (NSPanel, DropArea, TimeInterval) {
    desktop.beginTracking(at: from)
    // Exercise only the drag events, with no intervening timer sample.
    desktop.tracking?.invalidate()
    let now = ProcessInfo.processInfo.systemUptime
    desktop.dragGeneration = NSPasteboard(name: .drag).changeCount
    for (i, x) in [0, 64, -30, 32].enumerated() {
      if i == 2 { desktop.dragGeneration -= 1 }
      desktop.dragMoved(to: NSPoint(x: from.x + CGFloat(x), y: from.y), now: now + Double(i) * 0.03)
    }
    guard let window = desktop.shakePanel, window.isVisible, let area = window.contentView as? DropArea
    else { preconditionFailure("Missing event-driven shake receiver") }
    for x in [0.15, 0.27, 0.5, 0.74, 0.94] {
      let point = NSPoint(x: area.bounds.width * x, y: area.bounds.midY)
      precondition(area.hitTest(point) === area && area.registeredDraggedTypes.contains(.fileURL))
    }
    return (window, area, now + 0.09)
  }

  let (old, cancelled, first) = startShake()
  precondition(cancelled.draggingEntered(drag) == .copy)
  cancelled.draggingExited(drag)
  desktop.releaseDrag(at: away, now: first + 0.11)
  desktop.releaseDrag(at: away, now: first + 0.4)
  precondition(old.ignoresMouseEvents && desktop.shakePanel == nil)
  precondition(!cancelled.performDragOperation(drag) && cancelled.draggingEntered(drag).isEmpty)
  precondition(model.files.isEmpty && receipts == 0)

  model.automatic = true
  model.avoidFullScreen = false
  desktop.reveal(on: screen)
  precondition(desktop.temporary && desktopPanel.isVisible)
  // A brush against the top edge should not swallow a subsequent shake
  // outside the card during the temporary panel's dismissal delay.
  let lower = NSPoint(x: screen.frame.midX, y: screen.frame.minY + 80)
  let generation = desktop.dragGeneration + 1
  for (i, x) in [0, 64, -30, 32].enumerated() {
    let point = NSPoint(x: lower.x + CGFloat(x), y: lower.y)
    desktop.sampleDrag(at: point, generation: generation, now: Double(i) * 0.03)
  }
  precondition(!desktop.temporary && !desktopPanel.isVisible && desktop.shakePanel?.isVisible == true)
  desktop.endTracking()
  precondition(model.files.isEmpty && receipts == 0)

  model.profile.scene = .work
  model.quietApps = [:]
  drag.draggingSequenceNumber += 1
  let (window, area, last) = startShake()
  let overlap = NSPoint(x: from.x, y: screen.frame.maxY - 130)
  precondition(window.frame.contains(overlap))
  desktop.updateDrag(down: true, point: overlap)
  precondition(desktop.shakePanel === window && !desktopPanel.isVisible)
  desktop.releaseDrag(at: away, now: last + 0.11)
  precondition(desktop.shakePanel === window && !window.ignoresMouseEvents && model.files.isEmpty)
  precondition(area.draggingEntered(drag) == .copy)
  desktop.releaseDrag(at: away, now: last + 0.44)
  precondition(area.prepareForDragOperation(drag) && area.performDragOperation(drag))
  precondition(!area.performDragOperation(drag) && window.ignoresMouseEvents)
  desktop.releaseDrag(at: away, now: last + 0.48)
  await withCheckedContinuation { continuation in
    DispatchQueue.main.async { continuation.resume() }
  }
  precondition(receipts == 1 && model.files == [file] && desktop.dropCommitted)
  precondition(desktopPanel.isVisible && !model.showingLive && !model.editing)
  precondition(desktopPanel.screen == (model.preferredScreen ?? screen))
  precondition(model.shelfFeedback.contains("已放入 1 项") && !model.notice.isVisible)
  precondition(!desktopPanel.isKeyWindow)
  precondition(desktop.protectsDrop(at: 101.9) && !desktop.protectsDrop(at: 102))
  model.profile.scene = .present
  desktop.receivedDrop(now: 103)
  precondition(desktop.protectsDrop(at: 105.9) && !desktop.protectsDrop(at: 106))
  model.profile.scene = .work
  model.avoidFullScreen = true
  desktop.fullScreenFixture = desktopPanel.screen
  desktop.receivedDrop(now: 107)
  precondition(desktop.protectsDrop(at: 109.9) && !desktop.protectsDrop(at: 110))
  desktop.hide()
  precondition(!desktop.protectsDrop(at: 108))
  print("PASS · shake after top reveal, non-key shelf and quiet/full-screen receipt timing")
  print("PASS · fast shake, live shelf, cancellation, late enter, top overlap and a single confirmed import")
}

@MainActor
func checkShelfTransfers(in root: URL) async throws {
  let model = Model()
  let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
  let originalOutput = UserDefaults.standard.string(forKey: "outputRoot")
  let originalRemoval = model.removeAfterDrop
  defer {
    model.capture.resetOCR()
    model.removeAfterDrop = originalRemoval
    UserDefaults.standard.set(originalOutput, forKey: "outputRoot")
    try? FileManager.default.removeItem(at: directory)
  }
  model.outputRoot = directory
  let note = directory.appendingPathComponent("备注.txt")
  let photo = directory.appendingPathComponent("图片.png")
  let screenshot = directory.appendingPathComponent("截图.png")
  try Data("text".utf8).write(to: note)
  let image = try Worker.qrCode("shelf")
  try image.write(to: photo)
  try image.write(to: screenshot)
  model.add([note, photo])
  model.capture.receive(screenshot, model: model, systemFile: true)
  model.capture.cancelRecognition()
  let all = [note, photo, screenshot]
  let entries = model.entries
  let shot = entries[2]
  precondition(model.transferURLs == all && model.activeFileScope == "全部 3 项")
  model.selectFile(shot.id)
  model.selectFile(entries[1].id, modifiers: .command)
  let chosen = [photo, screenshot]
  precondition(model.transferURLs == chosen && model.files == all && model.activeFileScope == "所选 2 项")
  precondition(model.actions.contains(.jpg))
  model.capture.compressOnly(shot, in: model)
  precondition(!model.busy && model.transferURLs == chosen)
  var copied = [URL]()
  model.copyShelf { copied = $0; return true }
  precondition(copied == chosen)
  model.copyShelf(all: true) { copied = $0; return true }
  precondition(copied == all && model.transferURLs == chosen)
  model.shelfBadgeVisible = { true }
  for entry in entries { model.previews[entry.id] = NSImage(size: NSSize(width: 8, height: 8)) }
  precondition(model.releaseIdleThumbnails() == 1 && model.previews[entries[0].id] == nil)
  model.removeAfterDrop = true
  model.finishDrag(model.transferURLs)
  precondition(model.shelfURLs == [note])
  model.undoClear()
  model.capture.cancelRecognition()
  precondition(model.transferURLs == chosen && model.files == all)
  print("PASS · shelf and capsule export the same selection, preserve explicit copy-all and undo only dragged files")

  // A click on an obsolete screenshot command must never change the current batch.
  model.selectFile(entries[0].id)
  model.capture.compressOnly(shot, in: model)
  precondition(!model.busy && model.transferURLs == [note])
  model.selectFile(shot.id)
  model.selectFile(entries[0].id, modifiers: .command)
  precondition(!model.actions.contains(.jpg) && model.capture.activeEntry(in: model) === shot)
  model.capture.compressOnly(shot, in: model)
  await model.active?.value
  guard let output = model.outcome?.files, output.count == 1, output[0].pathExtension == "jpg"
  else { preconditionFailure("Missing screenshot JPG: \(model.error)") }
  precondition(model.transferURLs == output && model.activeFileScope == "所选 1 项")
  model.clearPage()
  precondition(model.shelfURLs == [note, photo] && model.outcome == nil)
  precondition((all + output).allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
  model.undoClear()
  precondition(model.transferURLs == [screenshot] && model.shelfURLs == all)
  model.deselectFiles()
  precondition(model.transferURLs == all)
  print("PASS · mixed screenshot compression and result removal target one source, leaving all originals and output on disk")
}

@MainActor
func checkTopReceiver(_ desktop: Desktop, on screen: NSScreen, in root: URL) async throws {
  let panel = desktop.panel!
  let model = desktop.model
  func windowFrame(_ target: NSRect) -> NSRect {
    TopDropTarget.windowFrame(for: target, in: screen.frame, displays: NSScreen.screens.map(\.frame))
  }
  let top = NSPoint(x: screen.frame.midX, y: screen.frame.maxY - 3)
  desktop.endTracking()
  desktop.armSensors()
  guard let topSensor = desktop.sensors.first(where: { $0.frame.contains(top) }) else {
    preconditionFailure("Missing top drop receiver")
  }
  desktop.updateDrag(down: true, point: top)
  precondition(desktop.temporary && panel.frame.contains(top))
  precondition(topSensor.frame == windowFrame(panel.frame) && topSensor.level.rawValue > panel.level.rawValue)
  precondition(topSensor.contentView?.bounds.size == topSensor.frame.size)
  desktop.mostRecentTrigger = .distantPast
  desktop.updateDrag(down: false, point: top)
  precondition(!panel.isVisible)
  precondition(topSensor.frame == windowFrame(TopDropTarget.strip(in: screen.frame, size: model.cardSize)))
  desktop.endTracking()
  desktop.show(on: screen)
  desktop.armSensors()
  let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
  guard let receiver = desktop.sensors.first(where: { $0.frame.contains(top) }),
        let destination = receiver.contentView as? DropArea else { preconditionFailure() }
  precondition(receiver.frame.contains(center) && receiver.frame.contains(panel.frame))
  desktop.dismissPopup()
  desktop.updateDrag(down: true, point: top)
  precondition(desktop.temporary && !desktop.restoring)
  try await Task.sleep(for: .milliseconds(300))
  precondition(panel.isVisible && desktop.temporary)
  // Simulate mouse polling beating the first destination callback.
  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  let drag = FixtureDrag(board)
  desktop.tracking = Timer(timeInterval: 1, repeats: false) { _ in }
  desktop.releaseDrag(at: center, now: 10)
  precondition(desktop.tracking != nil && receiver.isVisible)
  precondition(destination.draggingEntered(drag) == .copy)
  desktop.releaseDrag(at: center, now: 10.45)
  desktop.foldResultAt = 0
  desktop.updateHover()
  precondition(desktop.foldResultAt == 0 && panel.isVisible)
  desktop.foldResultAt = nil
  precondition(receiver.isVisible && desktop.tracking != nil && model.hover)
  destination.draggingEnded(drag)
  desktop.releaseDrag(at: center, now: 10.5)
  precondition(desktop.tracking == nil && !receiver.isVisible && !model.hover)
  precondition(!destination.performDragOperation(drag))
  desktop.hide()
  print("PASS · top receiver covers the card, reverses closing and waits for a late drag enter")

  // Tracking can stop without draggingExited, for example when sharing starts.
  desktop.armSensors()
  guard let cancelled = desktop.sensors.first(where: { $0.frame.contains(top) })?.contentView as? DropArea
  else { preconditionFailure() }
  drag.draggingSequenceNumber += 1
  precondition(cancelled.draggingEntered(drag) == .copy && model.hover)
  desktop.endTracking()
  precondition(!model.hover && !cancelled.prepareForDragOperation(drag))
  desktop.hide()

  // A drag coming from another space may have no observed mouse-down.
  // Do not open for a plain pointer move with no new drag pasteboard.
  let automatic = model.automatic
  model.automatic = true
  defer { model.automatic = automatic }
  let edge = NSPoint(x: screen.frame.midX, y: screen.frame.maxY)
  let away = NSPoint(x: screen.frame.minX, y: screen.frame.minY)
  desktop.dragGeneration = NSPasteboard(name: .drag).changeCount
  desktop.dragMoved(to: edge, now: 12)
  guard let primed = desktop.sensors.first(where: { $0.frame.contains(top) }),
        let preflight = primed.contentView as? DropArea else { preconditionFailure("Missing preflight receiver") }
  precondition(!desktop.dragActive && !panel.isVisible && !model.hover)
  desktop.releaseDrag(at: away, now: 12.03)
  precondition(desktop.tracking != nil && primed.isVisible)
  drag.draggingSequenceNumber += 1
  drag.draggingSourceOperationMask = .move
  precondition(preflight.draggingEntered(drag).isEmpty && !panel.isVisible)
  drag.draggingSourceOperationMask = .copy
  precondition(preflight.draggingUpdated(drag) == .copy && desktop.dragActive)
  precondition(panel.isVisible && desktop.temporary && model.hover && primed.frame == windowFrame(panel.frame))
  desktop.releaseDrag(at: edge, now: 12.2)
  desktop.resumeDrag(generation: desktop.dragGeneration)
  precondition(desktop.tracking != nil && primed.isVisible && preflight.prepareForDragOperation(drag))
  desktop.releaseDrag(at: edge, now: 12.4)
  desktop.resumeDrag(generation: desktop.dragGeneration + 1)
  precondition(desktop.tracking == nil && !primed.isVisible && !model.hover)
  desktop.hide()
  precondition(model.files.isEmpty)
  print("PASS · copy callback reveals a pre-armed receiver without a generation bump and survives button bounce")

  desktop.lastScreen = screen
  desktop.menuAnchor = NSRect(x: screen.frame.maxX - 55, y: screen.frame.maxY - 26, width: 24, height: 26)
  desktop.show(on: screen)
  precondition(desktop.menuAnchor != nil && !desktop.temporary)
  desktop.armSensors()
  desktop.updateDrag(down: true, point: edge)
  precondition(desktop.menuAnchor == nil && desktop.temporary && panel.frame.contains(top))
  precondition(desktop.sensors.filter { $0.frame == windowFrame(panel.frame) }.count == 1)
  desktop.endTracking()
  desktop.hide()
  print("PASS · menu popover relocates to the central drop target")
  desktop.dragGeneration = NSPasteboard(name: .drag).changeCount
  desktop.dragGeneration -= 1
  desktop.dragMoved(to: edge, now: 15)
  precondition(desktop.dragActive && desktop.temporary && !desktop.sensors.isEmpty)
  desktop.releaseDrag(at: away, now: 15.02)
  precondition(desktop.tracking != nil && model.files.isEmpty)
  desktop.endTracking()
  desktop.hide()

  // The first observable generation change may coincide with mouse-up.
  desktop.beginTracking(at: away)
  desktop.dragGeneration = NSPasteboard(name: .drag).changeCount - 1
  desktop.releaseDrag(at: edge, now: 18)
  guard let late = desktop.sensors.first(where: { $0.frame.contains(top) }),
        let lateArea = late.contentView as? DropArea else { preconditionFailure("Missing late receiver") }
  precondition(!panel.isVisible && !model.hover && desktop.tracking != nil)
  drag.draggingSequenceNumber += 1
  precondition(lateArea.draggingEntered(drag) == .copy && panel.isVisible && model.hover)
  lateArea.draggingExited(drag)
  desktop.releaseDrag(at: away, now: 18.3)
  precondition(desktop.tracking == nil && !late.isVisible && model.files.isEmpty && !model.hover)
  desktop.hide()
  print("PASS · a generation first seen on release arms a receiver without importing a cancelled drag")

  // On the very top pixel the mouse can be released before AppKit's first
  // enter. The user can move the pointer elsewhere before the next poll.
  let file = root.appendingPathComponent("顶端投放 #3.txt")
  try Data("top".utf8).write(to: file)
  defer { try? FileManager.default.removeItem(at: file) }
  precondition(board.writeObjects([file as NSURL]))
  desktop.armSensors()
  desktop.updateDrag(down: true, point: edge)
  guard let target = desktop.sensors.first(where: { $0.frame.contains(top) }),
        let area = target.contentView as? DropArea else { preconditionFailure() }
  precondition(target.frame == windowFrame(panel.frame) && panel.frame.maxY == edge.y && desktop.temporary)
  precondition(panel.isVisible)
  desktop.tracking = Timer(timeInterval: 1, repeats: false) { _ in }
  desktop.releaseDrag(at: edge, now: 20)
  desktop.releaseDrag(at: away, now: 20.05)
  precondition(target.isVisible && desktop.tracking != nil)
  drag.draggingSequenceNumber += 1
  precondition(area.draggingEntered(drag) == .copy && model.hover)
  desktop.releaseDrag(at: away, now: 20.3)
  precondition(area.prepareForDragOperation(drag) && area.performDragOperation(drag))
  desktop.releaseDrag(at: away, now: 20.4)
  precondition(desktop.tracking == nil && !target.isVisible && !model.hover)
  // Wait for the real post-drop presentation on the main queue.
  await withCheckedContinuation { continuation in
    DispatchQueue.main.async { continuation.resume() }
  }
  precondition(desktop.dropCommitted && !desktop.temporary && desktop.foldAfterDrop)
  precondition(panel.isVisible && panel.screen == (model.preferredScreen ?? screen))
  precondition(!model.showingLive && !model.editing && model.files == [file])
  model.showShelfFeedback("")
  model.clear()
  desktop.hide()
  print("PASS · exact-edge release commits to the visible shelf after the pointer moves away")
}
