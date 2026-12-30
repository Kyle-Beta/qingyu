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
  print("PASS · top drop survives delayed release, commits once and skips cancelled or failed imports")
}

@MainActor
func checkTopReceiver(_ desktop: Desktop, on screen: NSScreen, in root: URL) async throws {
  let panel = desktop.panel!
  let model = desktop.model
  let top = NSPoint(x: screen.frame.midX, y: screen.frame.maxY - 3)
  desktop.endTracking()
  desktop.armSensors()
  guard let topSensor = desktop.sensors.first(where: { $0.frame.contains(top) }) else {
    preconditionFailure("Missing top drop receiver")
  }
  desktop.updateDrag(down: true, point: top)
  precondition(desktop.temporary && panel.frame.contains(top))
  precondition(topSensor.frame == panel.frame && topSensor.level.rawValue > panel.level.rawValue)
  precondition(topSensor.contentView?.bounds.size == panel.frame.size)
  desktop.mostRecentTrigger = .distantPast
  desktop.updateDrag(down: false, point: top)
  precondition(!panel.isVisible)
  precondition(topSensor.frame == TopDropTarget.strip(in: screen.frame, size: model.cardSize))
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
  desktop.dragMoved(to: edge)
  precondition(!desktop.dragActive && desktop.sensors.isEmpty && !panel.isVisible)
  desktop.endTracking()
  desktop.dragGeneration -= 1
  desktop.dragMoved(to: edge, now: 15)
  precondition(desktop.dragActive && desktop.temporary && !desktop.sensors.isEmpty)
  desktop.releaseDrag(at: away, now: 15.02)
  precondition(desktop.tracking != nil && model.files.isEmpty)
  desktop.endTracking()
  desktop.hide()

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
  precondition(target.frame.maxY == edge.y && panel.isVisible && desktop.temporary)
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
