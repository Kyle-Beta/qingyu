import AppKit
import Combine
import SwiftUI

struct DragSource: NSViewRepresentable {
  let urls: [URL]
  var rowID: UUID?
  var onSelect: ((NSEvent.ModifierFlags) -> Void)?
  var onClick: (() -> Void)? = nil
  var onSuccess: (([URL]) -> Void)? = nil
  func makeNSView(context: Context) -> Source { Source() }
  func updateNSView(_ nsView: Source, context: Context) {
    nsView.urls = urls
    nsView.rowID = rowID
    nsView.onSelect = onSelect
    nsView.onClick = onClick
    nsView.onSuccess = onSuccess
  }
  final class Source: NSView, NSDraggingSource {
    var urls: [URL] = []
    var rowID: UUID?
    var draggedID: UUID?
    var onSelect: ((NSEvent.ModifierFlags) -> Void)?
    var insertion: NSRect? {
      didSet { if insertion != oldValue { needsDisplay = true } }
    }
    override func draw(_ dirtyRect: NSRect) {
      guard let insertion else { return }
      NSColor.controlAccentColor.setFill()
      insertion.fill()
    }
    var onClick: (() -> Void)?
    var onSuccess: (([URL]) -> Void)?
    var downAt: NSPoint?
    var batch: [URL] = []
    static var draggingOut = false
    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
      Self.draggingOut = true
    }
    func draggingSession(
      _ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation
    ) {
      Self.draggingOut = false
      draggedID = nil
      let sent = batch
      batch = []
      if operation.contains(.copy), !sent.isEmpty {
        let notify = onSuccess
        DispatchQueue.main.async { notify?(sent) }
      }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
      if rowID != nil, window?.firstResponder is NSTextView { window?.makeFirstResponder(nil) }
      downAt = event.locationInWindow
      batch = urls
      draggedID = rowID
    }
    override func mouseUp(with event: NSEvent) {
      guard downAt != nil else { return }
      defer { downAt = nil; batch = []; draggedID = nil }
      if batch == urls, draggedID == rowID, bounds.contains(convert(event.locationInWindow, from: nil)) {
        onSelect?(event.modifierFlags)
        onClick?()
      }
    }
    override func mouseDragged(with event: NSEvent) {
      guard let start = downAt, !urls.isEmpty,
        hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 3
      else { return }
      downAt = nil
      // A capture or paste may have changed the shelf while the mouse was held.
      guard batch == urls, draggedID == rowID else { batch = []; return }
      let point = convert(event.locationInWindow, from: nil)
      let items = Self.dragItems(batch, at: point)
      beginDraggingSession(with: items, event: event, source: self)
    }

    static func dragItems(_ urls: [URL], at point: NSPoint) -> [NSDraggingItem] {
      // The drag pasteboard still needs one writer per file. Only draw the top
      // four icons in the stack, avoiding Finder lookups for the hidden ones.
      urls.enumerated().map { i, url in
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let frame = NSRect(
          x: point.x - 16 + CGFloat(min(i, 3)) * 3, y: point.y - 16, width: 32, height: 32)
        if i < 4 {
          item.setDraggingFrame(frame, contents: NSWorkspace.shared.icon(forFile: url.path))
        } else {
          item.draggingFrame = frame
        }
        return item
      }
    }
    func draggingSession(
      _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
      context == .withinApplication && draggedID != nil ? [.copy, .move] : .copy
    }
  }
}

final class IslandPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  var model: Model!
  override func cancelOperation(_ sender: Any?) {
    if model.showingMemory && !model.memoryBrowser.selected.isEmpty { model.memoryBrowser.clearSelection() }
    else if model.showingMemory && !model.memoryBrowser.query.isEmpty { model.memoryBrowser.query = "" }
    else if model.showingMemory { model.showingMemory = false }
    else if model.fileSearch != nil { model.fileSearch = nil }
    else { model.hide() }
  }
  func handleFileKey(_ event: NSEvent) -> Bool {
    guard event.type == .keyDown else { return false }
    let editor = firstResponder as? NSTextView
    guard editor?.hasMarkedText() != true else { return false }
    let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if model.showingMemory, flags == .command, event.charactersIgnoringModifiers == "f" {
      if let editor { editor.selectAll(nil) }
      else { model.memoryBrowser.focusRequest += 1 }
      return true
    }
    if editor == nil, !model.showingLive, !model.editing, model.fileSearch == nil,
       model.canSwitchGroup, !model.clearNotice.isEmpty, flags == .command, event.keyCode == 6 {
      if !event.isARepeat { model.undoClear() }
      return true
    }
    guard model.canFindFile, model.canEditShelf else { return false }
    if editor == nil, model.fileSearch == nil {
      if flags == .command && event.keyCode == 0 { model.selectAllFiles(); return true }
      if flags.isEmpty, [51, 117].contains(event.keyCode), model.canRemoveSelection {
        if !event.isARepeat { model.removeWithUndo(model.selectionIDs) }
        return true
      }
    }
    if flags == .command && event.charactersIgnoringModifiers == "f" {
      if model.fileSearch != nil, let editor { editor.selectAll(nil) }
      else { model.findFile() }
      return true
    }
    if model.fileSearch != nil && flags.isEmpty {
      if event.keyCode == 53 { model.fileSearch = nil; return true }
      if event.keyCode == 36 || event.keyCode == 76 {
        if let id = model.selectedID { model.locateFile(id) }
        return true
      }
    }
    guard editor == nil || model.fileSearch != nil,
      event.keyCode == 125 || event.keyCode == 126 else { return false }
    let offset = event.keyCode == 125 ? 1 : -1
    if flags.isEmpty || (flags == .shift && model.fileSearch == nil) {
      model.stepSelection(offset, extending: flags == .shift)
      return true
    }
    if flags == .option, model.fileSearch == nil, let id = model.selectedID {
      model.moveEntry(id, by: offset)
      return true
    }
    return false
  }
  override func sendEvent(_ event: NSEvent) {
    model.noteShelfInteraction(event.type, keyCode: event.type == .keyDown ? event.keyCode : 0,
      modifiers: event.modifierFlags, editingText: firstResponder is NSTextView)
    if !handleFileKey(event) { super.sendEvent(event) }
  }
  func shouldPasteInEditor(_ responder: NSResponder?, board: NSPasteboard) -> Bool {
    guard let editor = responder as? NSTextView else { return false }
    // Field editors include the archive password field. Never route their
    // paste action through the recoverable draft, even for a non-text paste.
    if editor.isFieldEditor || !model.editing || model.archiveScreen != nil { return true }
    return board.availableType(from: [.string]) != nil
  }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.modifierFlags.intersection(Shortcut.mask) == .command, event.keyCode == 40,
       (firstResponder as? NSTextView)?.hasMarkedText() != true {
      model.openCommands(nil)
      return true
    }
    if handleFileKey(event) { return true }
    if model.fileSearch != nil {
      let global = event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
        && [",", "o", "q"].contains(event.charactersIgnoringModifiers ?? "")
      if !global { return super.performKeyEquivalent(with: event) }
    }
    if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
      && event.charactersIgnoringModifiers == ","
    {
      model.openSettings()
      return true
    }
    if !model.showingLive, !(firstResponder is NSTextView), !model.busy, model.archiveScreen == nil,
      !model.editing || model.outcome != nil
    {
      if event.keyCode == 49,
        event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
        !model.files.isEmpty
      {
        if !event.isARepeat { model.togglePreview(model.previewIndex) }
        return true
      }
      if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
        && event.charactersIgnoringModifiers == "c" && !model.files.isEmpty
      {
        model.copyShelf()
        return true
      }
    }
    if event.keyCode == 53 && !model.translating {
      if model.showingMemory, (firstResponder as? NSTextView)?.hasMarkedText() == true {
        return super.performKeyEquivalent(with: event)
      }
      cancelOperation(nil)
      return true
    }
    if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
      switch event.charactersIgnoringModifiers {
      case "n" where model.empty && !model.busy:
        model.editing = true
        model.error = ""
        return true
      case "o":
        model.choose()
        return true
      case "v":
        if shouldPasteInEditor(firstResponder, board: .general) {
          return super.performKeyEquivalent(with: event)
        }
        model.accept(.general)
        return true
      case "q":
        if !model.busy { NSApp.terminate(nil) }
        return true
      default: break
      }
    }
    return super.performKeyEquivalent(with: event)
  }
}

final class DropArea: NSView {
  let model: Model
  var compact = false
  var onEnter: (() -> Void)?
  var didDrop: (() -> Void)?
  var presentDrop: ((NSScreen?) -> Void)?
  private(set) var shakeAnimation: ShakeAnimation?

  func installShakeBadge(size: NSSize) {
    compact = true
    // Size the receiver before installing autoresizing children. Otherwise
    // AppKit shrinks the backdrop by the difference from the full shelf.
    setFrameSize(size)
    let animation = ShakeAnimation(
      enabled: model.motion && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
      speed: model.profile.speed)
    shakeAnimation = animation
    let badge = NSHostingView(rootView: ShakeBadge(animation: animation))
    badge.sizingOptions = []
    badge.frame = bounds
    badge.autoresizingMask = [.width, .height]
    addSubview(badge)
  }

  init(model: Model, sensor: Bool = false) {
    self.model = model
    let frame = NSRect(origin: .zero, size: model.cardSize)
    super.init(frame: frame)
    if !sensor {
      let hosting = NSHostingView(rootView: IslandView(model: model))
      hosting.sizingOptions = []
      // Keep the drag gap above the glass card transparent.
      // Animate a child layer, independent of AppKit's window backing and SwiftUI layout.
      let card = NSView(frame: frame)
      card.wantsLayer = true
      card.autoresizingMask = []
      hosting.frame = card.bounds
      hosting.autoresizingMask = [.width, .height]
      card.addGlass(radius: 22)
      card.addSubview(hosting)
      addSubview(card)
    }
    registerForDraggedTypes([.fileURL, .URL, .string] + Model.pasteImageFormats.map { $0.0 })
  }
  required init?(coder: NSCoder) { fatalError() }
  // Only the transient shake window is a single drop target. Its SwiftUI
  // animation must not become a separate drag destination under the cursor.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard shakeAnimation != nil else { return super.hitTest(point) }
    return !isHidden && frame.contains(point) ? self : nil
  }

  override func draw(_ dirtyRect: NSRect) {
    if shakeAnimation != nil || (!compact && subviews.isEmpty) {
      // Keep the window hittable before the first animation frame is drawn.
      NSColor(white: 0, alpha: 0.012).setFill()
      bounds.fill()
      return
    }
    if compact { return }
    // Keep the gap above the visible card hit-testable during a drag.
    let cardHeight = model.cardSize.height
    if bounds.height > cardHeight {
      NSColor(white: 0, alpha: 0.01).setFill()
      NSRect(x: 0, y: cardHeight, width: bounds.width, height: bounds.height - cardHeight).fill()
    }
  }
  private var externalSequence: Int?
  var receivingExternalDrag: Bool { externalSequence != nil }
  private var canImport: Bool {
    !model.busy && !model.sharing && !model.isChoosing && !model.translating
      && (shakeAnimation == nil || window?.ignoresMouseEvents != true)
  }

  private func leaveExternalDrag() {
    externalSequence = nil
    shakeAnimation?.target(nil)
    if model.hoverTarget == ObjectIdentifier(self) { model.hoverTarget = nil }
  }

  private func updateExternalDrag(_ sender: NSDraggingInfo) -> NSDragOperation {
    // The source can clear its mask in the last update after mouse-up.
    // Never promote a move-only drag or a new sequence to a copy.
    let sameSession = externalSequence == sender.draggingSequenceNumber
    guard canImport, DropTracking.permitsCopy(sender.draggingSourceOperationMask,
      negotiated: sameSession && canFinishImport(sender), buttonDown: NSEvent.pressedMouseButtons & 1 != 0) else {
      leaveExternalDrag()
      return []
    }
    externalSequence = sender.draggingSequenceNumber
    shakeAnimation?.target(model.groupName)
    if !compact && model.hoverTarget != ObjectIdentifier(self) {
      model.hoverTarget = ObjectIdentifier(self)
    }
    if !sameSession { onEnter?() }
    return .copy
  }

  private func canFinishImport(_ sender: NSDraggingInfo) -> Bool {
    // An empty mask on release can follow a negotiated copy, but a source
    // explicitly restricted to moving or linking must still be respected.
    let mask = sender.draggingSourceOperationMask
    return canImport && externalSequence == sender.draggingSequenceNumber
      && (mask.isEmpty || mask.contains(.copy))
      && (compact || model.hoverTarget == ObjectIdentifier(self))
  }
  private weak var insertionRow: DragSource.Source?
  private func clearInsertion() {
    insertionRow?.insertion = nil
    insertionRow = nil
  }

  // Only rows within this shelf are move destinations. External drags still
  // use the existing file import path, including its whole-batch checks.
  private func reorder(_ sender: NSDraggingInfo, commit: Bool) -> NSDragOperation {
    guard !compact, model.canFindFile, model.canEditShelf, model.fileSearch == nil,
          let source = sender.draggingSource as? DragSource.Source, source.window === window,
          let id = source.draggedID, id == source.rowID,
          sender.draggingSourceOperationMask.contains(.move),
          let row = hitTest(convert(sender.draggingLocation, from: nil)) as? DragSource.Source,
          let target = row.rowID, target != id,
          !(model.selectionIDs.contains(id) && model.selectionIDs.contains(target)) else {
      clearInsertion()
      return []
    }
    let point = row.convert(sender.draggingLocation, from: nil)
    let grid = model.profile.grid
    let lower = (point.y > row.bounds.midY) == row.isFlipped
    let after = grid ? point.x > row.bounds.midX : lower
    if commit {
      clearInsertion()
      return model.reorderFiles(from: id, urls: source.batch, around: target, after: after) ? .move : []
    }
    if insertionRow !== row { clearInsertion(); insertionRow = row }
    row.insertion = grid
      ? NSRect(x: after ? row.bounds.width - 3 : 0, y: 0, width: 3, height: row.bounds.height)
      : NSRect(x: 0, y: after == row.isFlipped ? row.bounds.height - 3 : 0, width: row.bounds.width, height: 3)
    return .move
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    if sender.draggingSource is DragSource.Source { return reorder(sender, commit: false) }
    return updateExternalDrag(sender)
  }
  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    if sender.draggingSource is DragSource.Source { return reorder(sender, commit: false) }
    return updateExternalDrag(sender)
  }
  override func draggingExited(_ sender: NSDraggingInfo?) {
    if let sender, let externalSequence, sender.draggingSequenceNumber != externalSequence { return }
    clearInsertion()
    leaveExternalDrag()
  }
  override func draggingEnded(_ sender: NSDraggingInfo) {
    draggingExited(sender)
  }
  override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
    if sender.draggingSource is DragSource.Source { return reorder(sender, commit: false) == .move }
    return canFinishImport(sender)
  }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    if sender.draggingSource is DragSource.Source { return reorder(sender, commit: true) == .move }
    guard canFinishImport(sender) else { return false }
    leaveExternalDrag()
    let screen = model.preferredScreen ?? window?.screen
    let success = model.accept(sender.draggingPasteboard) { [shakeAnimation, model] total, duplicates in
      let receipt = ShakePrompt.accepted(group: model.groupName, total: total, duplicates: duplicates)
      let message = [receipt.title, receipt.detail].compactMap { $0 }.joined(separator: " · ")
      shakeAnimation?.accept(group: model.groupName, total: total, duplicates: duplicates)
      model.showShelfFeedback(message, source: shakeAnimation == nil ? .shelf : .drop, on: screen)
    }
    if success {
      didDrop?()
    } else {
      model.showShelfFeedback("", source: shakeAnimation == nil ? .shelf : .drop)
    }
    // A regular collapsed shelf uses the compact drop area too. It must
    // remain clickable after a drop. Only the transient shake receiver retires.
    if shakeAnimation != nil { window?.ignoresMouseEvents = true }
    DispatchQueue.main.async {
      if let presentDrop = self.presentDrop {
        presentDrop(screen)
      } else {
        self.model.present()
      }
      if success { self.model.receivedDrop() }
    }
    return success
  }
}

#if !INTEGRATION
  @main
#endif
@MainActor
final class Desktop: NSObject, NSApplicationDelegate {
  let model = Model()
  private var editingCapture: some Publisher<Bool, Never> {
    model.capture.$selecting.combineLatest(model.capture.pictures.$annotating)
      .map { $0 || $1 }.removeDuplicates()
  }
  let recovery = ShelfRecovery()
  let screenEvents = ScreenEvents()
  var foldResultAt: TimeInterval?
  var panel: IslandPanel!
  var capsule: NSPanel?
  var lastScreen: NSScreen?
  var hoverSince: TimeInterval?
  var lastInsidePanel: TimeInterval = 0
  var peeking = false
  private var lastPageWasLive = UserDefaults.standard.object(forKey: "lastPanelWasLive") as? Bool ?? true
  var foldAfterDrop = false
  private var dropVisibleUntil: TimeInterval = 0
  var localInput: Any?
  let quickLook = IslandPreview()
  lazy var commands = CommandPalette(self)
  lazy var split = SplitController(self)
  lazy var preferences = IslandPreferences(model: model)
  private var checkingInstall = false
  private var pendingUpdate: InstalledUpdate.Prepared?
  private var updateFailure: String?
  let hotkey = IslandHotkey()
  let extras: [ShortcutAction:IslandHotkey] = [
    .live: IslandHotkey(extra: 4), .pause: IslandHotkey(extra: 5),
    .clear: IslandHotkey(extra: 6), .draft: IslandHotkey(extra: 7), .pinCapture: IslandHotkey(extra: 8),
    .commands: IslandHotkey(extra: 9), .split: IslandHotkey(extra: 10)
  ]
  let clipboardHotkey = IslandHotkey(clipboard: true)
  let captureHotkey = IslandHotkey(capture: true)
  private var expiry: Task<Void, Never>?
  var recentShelf = false
  func revealBriefly() {
    guard model.minimalCapsule else { return }
    let duration = model.profile.duration
    model.badgeUntil = Date().addingTimeInterval(Double(duration))
    expiry?.cancel()
    expiry = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(duration)) } catch { return }
      guard let self else { return }
      self.model.badgeUntil = nil
      self.refreshBadge()
    }
  }
  lazy var clips = ClipboardController(model: model)
  var subscriptions = Set<AnyCancellable>()
  var status: NSStatusItem!
  var menuAnchor: NSRect?
  private var closing: UUID?
  var noticeObstacle: NSRect? {
    // A closing menu panel is already on its way out. Avoiding it for one
    // animation would make a copy confirmation jump upwards as the menu closes.
    if panel?.isVisible == true { return closing == nil ? panel.frame : nil }
    return capsule.flatMap { $0.isVisible ? $0.frame : nil }
  }
  var monitor: Any?
  var temporary = false
  var timer: Timer?
  var mostRecentTrigger = Date.distantPast
  var restoring = false
  // The clear receivers are armed while dragging, before the pointer enters.
  // A click or a window move alone never reveals the shelf.
  var sensors: [NSPanel] = []
  private var statusReceiver: NSPanel?
  private var previousDragPoint: NSPoint?
  private var dragOrigin: NSPoint?
  var tracking: Timer?
  private var releasedAt: TimeInterval?
  private var lastDragEventAt: TimeInterval?
  var dragGeneration = NSPasteboard(name: .drag).changeCount
  var dragActive = false
  var dropCommitted = false
  var shake = HorizontalShake()
  var shakePanel: NSPanel?
  var lastInsideShake: TimeInterval = 0
  private var suppressedTop: (screen: NSScreen, until: TimeInterval)?
  #if INTEGRATION
  var fullScreenFixture: NSScreen?
  #endif
  var canTrack: Bool {
    (model.automatic || model.shakeEnabled) && !model.busy && !model.sharing && !model.isChoosing
      && !model.translating
  }
  static func main() {
    let args = CommandLine.arguments
    if args.count == 5 && args[1] == InstalledUpdate.helperFlag, let parent = pid_t(args[2]) {
      // Keep the updater headless until it needs to display an error. Registering
      // the old executable with AppKit while swapping its bundle can collide with
      // the new instance's LaunchServices identity.
      Task {
        await InstalledUpdate.runHelper(pid: parent, stage: URL(fileURLWithPath: args[3]),
          version: args[4], current: Bundle.main.bundleURL)
        exit(EXIT_SUCCESS)
      }
      RunLoop.main.run()
      return
    }
    if args.count == 3 && ["--island-event", "--island-ai"].contains(args[1]) {
      var payload = args[2]
      if args[1] == "--island-ai" {
        var data = Data()
        let input = FileHandle.standardInput
        while let chunk = try? input.read(upToCount: 65536), !chunk.isEmpty {
          if data.count <= 4_194_304 { data.append(chunk) }
        }
        payload = SessionLink.event(payload, data: data, parent: getppid())
      }
      DistributedNotificationCenter.default().postNotificationName(
        IslandLive.event, object:payload, userInfo:nil, deliverImmediately:true)
      return
    }
    let app = NSApplication.shared
    let delegate = Desktop()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    model.notice.desktop = self
    let memorySession = MemorySessionMonitor.shared
    panel = IslandPanel(
      contentRect: NSRect(origin: .zero, size: model.cardSize),
      styleMask: [.borderless], backing: .buffered, defer: false)
    panel.model = model
    panel.animationBehavior = .none
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    let area = DropArea(model: model)
    configureDropArea(area)
    panel.contentView = area
    panel.title = "Islet"
    model.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
      guard let self, self.panel.isVisible, !self.temporary, self.closing == nil,
            self.panel.frame.size != self.model.cardSize, let display = self.panel.screen else { return }
      let size = self.model.cardSize
      self.panel.contentView?.subviews.first?.frame = NSRect(origin: .zero, size: size)
      let frame = self.menuAnchor.map {
        TopDropTarget.popup(button: $0, visible: display.visibleFrame, size: size)
      } ?? TopDropTarget.panel(in: display.frame, visible: display.visibleFrame,
                               safeTop: display.safeAreaInsets.top, dragging: false, size: size)
      self.panel.setFrame(frame, display: true)
      self.fitTopSensors(to: self.menuAnchor == nil ? frame : nil)
    }.store(in: &subscriptions)
    model.hide = { [weak self] in self?.dismissPopup() }
    model.present = { [weak self] in self?.show() }
    model.reopenPanel = { [weak self] in self?.openPanel() }
    model.shelfBadgeVisible = { [weak self] in self?.capsule?.isVisible == true }
    model.openHistory = { [weak self] in
      guard let self, !self.model.isChoosing, !self.model.sharing else { return }
      self.clips.toggle()
    }
    model.openClipSettings = { [weak self] in
      guard let self else { return }
      self.clips.dismiss()
      self.hide()
      self.preferences.show(clipboard: true)
    }
    model.quickAI = { [weak self] text,task in self?.commands.startAI(text,task:task) }
    model.openCommands = { [weak self] input in self?.commands.toggle(input) }
    model.runStatusAction = { [weak self] action in
      guard let self else { return }
      if action == .split {
        self.split.show(localWindow: self.preferences.visibleWindow)
        return
      }
      self.runStatusAction(action)
    }
    model.openToolbarSettings = { [weak self] in
      self?.clips.dismiss()
      self?.hide()
      self?.preferences.show(pane: .toolbar)
    }
    model.openDiskCleanup = { [weak self] in
      guard let self else { return }
      self.clips.dismiss()
      self.hide()
      self.preferences.show(pane: .disk)
    }
    model.openSettings = { [weak self] in
      guard let self else { return }
      self.clips.dismiss()
      self.hide()
      self.preferences.show()
    }
    model.installUpdate = { [weak self] version, url in
      guard let self else { return .init("当前不能自动更新。") }
      return await self.downloadAndInstall(version: version, url: url)
    }
    model.openTerminalUpdate = { [weak self] in
      guard let self else { return "当前不能启动终端更新。" }
      return await self.openTerminalUpdate()
    }
    model.failureReady = { [weak self] in
      guard let self else { return }
      if self.model.quiet && !self.panel.isVisible { return }
      if let screen = self.lastScreen ?? NSScreen.main, self.obscured(screen) { return }
      if !self.panel.isVisible && self.model.capsuleEnabled {
        self.refreshBadge()
        return
      }
      self.show()
    }
    model.resultReady = { [weak self] in
      guard let self else { return }
      if self.model.quiet && !self.panel.isVisible { return }
      if let screen = self.lastScreen ?? NSScreen.main, self.obscured(screen) { return }
      self.recentShelf = self.panel.isVisible
      if !self.panel.isVisible && self.model.capsuleEnabled {
        self.revealBriefly()
        self.refreshBadge()
        return
      }
      self.show()
      if self.model.capsuleEnabled && !self.model.pinned {
        self.foldResultAt = ProcessInfo.processInfo.systemUptime + 4
      }
    }
    model.receivedDrop = { [weak self] in self?.receivedDrop() }
    model.refreshCapsule = { [weak self] in self?.refreshBadge() }
    model.togglePreview = { [weak self] in self?.preview($0) }
    model.closePreview = { [weak self] in self?.quickLook.close() }
    model.live.changed = { [weak self] in
      guard let self, !self.panel.isVisible else { return }
      self.refreshBadge()
    }
    let soundEnabled = { UserDefaults.standard.object(forKey: "reminderSound") as? Bool ?? true }
    model.live.acceptEvent = { [weak model] ai in
      guard let model else { return false }
      return ai ? model.profile.ai : model.profile.terminal
    }
    model.live.allowSound = { [weak model] id in
      guard let model, !model.quiet else { return false }
      if id.hasPrefix("web.") { return model.profile.webSound }
      if id.hasPrefix("job.") { return model.profile.taskSound }
      if id.hasPrefix("codex") || id.hasPrefix("claude") { return model.profile.aiSound }
      return model.profile.fileSound
    }
    model.live.playReminder = {
      guard soundEnabled() else { return }
      NSSound(named: "Glass")?.play()
    }
    model.live.listen()
    model.organizer.processing = { [weak model] in
      guard let model else { return true }
      return model.busy || model.sharing || model.capture.selecting || model.renaming
    }
    // A batch re-reads the snapshot before each move. Normalize the shelf
    // only once per change, even with thousands of protected files.
    var held: Set<String>?
    var pending: [URL] = []
    model.$entries.combineLatest(model.$parked, model.$outcome, model.$clearNotice)
      .sink { _ in held = nil }
      .store(in: &subscriptions)
    model.organizer.protectedPaths = { [weak self] in
      guard let self else { return [] }
      if let held, pending == self.screenEvents.pending { return held }
      pending = self.screenEvents.pending
      let paths = Set((self.model.referencedFiles + pending).map { $0.standardizedFileURL.path })
      held = paths
      return paths
    }
    model.organizer.notify = { [weak model] message, failed in
      model?.live.organizationNotice(message, failed: failed)
    }
    installBadge()
    model.$profile.map(\.buttonTheme).removeDuplicates().sink { theme in
      ButtonTheme.current = theme
    }.store(in: &subscriptions)
    model.$profile.map(\.theme).removeDuplicates().sink { theme in
      NSApp.appearance = theme == .system ? nil : NSAppearance(named: theme == .light ? .aqua : .darkAqua)
    }.store(in: &subscriptions)
    model.$profile.combineLatest(model.$quietApps, model.$fixedScreen).dropFirst()
      .receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshBadge() }.store(in: &subscriptions)
    #if !INTEGRATION
    if UserDefaults.standard.bool(forKey: "webAlertsEnabled") { model.live.webAlerts.start() }
    model.$minimalCapsule.dropFirst().sink { enabled in
      UserDefaults.standard.set(!enabled, forKey: "alwaysShowShelf")
    }.store(in: &subscriptions)
    model.$captureKey.dropFirst().sink { enabled in
      UserDefaults.standard.set(!enabled, forKey: "disableCaptureKey")
    }.store(in: &subscriptions)
    model.$restoreShelf.dropFirst().sink { enabled in
      UserDefaults.standard.set(!enabled, forKey: "disableShelfRecovery")
    }.store(in: &subscriptions)
    recovery.start(model)
    #endif
    // Both shelf clear buttons depend on the nested capture and pin editors.
    editingCapture.dropFirst().sink { [weak model] _ in
      model?.objectWillChange.send()
    }.store(in: &subscriptions)
    // An existing notice must leave the screen before screenshot capture,
    // recording setup or session suspension, even if the main panel was closed.
    editingCapture.combineLatest(model.screenRecorder.$phase, memorySession.$active)
      .map { editing, phase, active in editing || phase != .idle || !active }
      .removeDuplicates()
      .sink { [weak self] suspended in
        guard let self else { return }
        self.model.notice.suspended = suspended
        if suspended && self.model.badgeNotice != nil { self.capsule?.orderOut(nil) }
        // Published properties still contain the previous value inside this sink.
        DispatchQueue.main.async { [weak self] in self?.refreshBadge() }
      }.store(in: &subscriptions)
    model.$minimalCapsule.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
      self?.model.badgeUntil = nil
      self?.refreshBadge()
    }.store(in: &subscriptions)
    model.$entries.dropFirst().sink { [weak self] entries in
      self?.recentShelf = !entries.isEmpty
    }.store(in: &subscriptions)
    model.$draft.dropFirst().sink { [weak self] text in
      if !text.isEmpty { self?.recentShelf = true }
    }.store(in: &subscriptions)
    let bar = NSMenu()
    let editingMenu = NSMenu(title: "编辑")
    for (name, key, selector) in [
      ("撤销", "z", "undo:"), ("重做", "Z", "redo:"), ("剪切", "x", "cut:"), ("复制", "c", "copy:"),
      ("粘贴", "v", "paste:"), ("全选", "a", "selectAll:"),
    ] {
      editingMenu.addItem(
        withTitle: name, action: NSSelectorFromString(selector), keyEquivalent: key)
    }
    let edit = NSMenuItem()
    bar.addItem(edit)
    edit.submenu = editingMenu
    NSApp.mainMenu = bar
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.servicesProvider = self
    _ = AIAvailability.shared
    CaptureOCRView.translationProvider = { CommandAI.captureProvider() }
    screenEvents.start(self)
    clips.start()
    captureHotkey.pressed = { [weak self] in self?.beginCapture(pin: false, fromShortcut: true) }
    clipboardHotkey.pressed = { [weak self] in self?.model.openHistory() }
    hotkey.pressed = { [weak self] in
      guard let self, !self.model.isChoosing else { return }
      if self.panel.isVisible && self.panel.isKeyWindow && self.closing == nil { self.dismissPopup() } else { self.openPanel() }
    }
    extras[.commands]?.pressed = { [weak self] in self?.openCommands() }
    split.start()
    model.$profile.map(\.splitWithOption).removeDuplicates().sink { [weak self] enabled in
      self?.split.watchOption(enabled)
    }.store(in: &subscriptions)
    extras[.split]?.pressed = { [weak self] in self?.split.show(holding: .shortcut) }
    extras[.split]?.released = { [weak self] in self?.split.release() }
    extras[.pinCapture]?.pressed = { [weak self] in self?.beginCapture(pin: true, fromShortcut: true) }
    extras[.live]?.pressed = { [weak self] in
      self?.show()
      self?.model.showingMemory = false
      self?.model.showingLive = true
    }
    extras[.pause]?.pressed = { [weak self] in self?.clips.state.toggleRecording() }
    extras[.draft]?.pressed = { [weak self] in
      guard let self, !self.model.busy, self.model.archiveScreen == nil, self.model.outcome == nil else { return }
      self.show()
      self.model.showingLive = false
      self.model.editing = true
    }
    extras[.clear]?.pressed = { [weak self] in
      guard let self, NSApp.modalWindow == nil, self.model.canClearFromShortcut else { return }
      self.show()
      guard self.panel.isVisible else { return }
      self.model.showingLive = false
      self.model.clearPage()
    }
    let enabled = model.$hotkeyEnabled.combineLatest(model.$clipHotkey, model.$captureKey)
    enabled.combineLatest(model.$profile.map(\.shortcuts).removeDuplicates(), model.$recording, editingCapture)
      .sink { [weak self] flags, keys, recording, editing in
        guard let self else { return }
        // Unregistering a held shortcut also discards its key-up callback.
        self.split.cancelTrigger()
        // Release old bindings first so importing a permutation cannot cause a collision.
        for listener in [self.hotkey, self.clipboardHotkey, self.captureHotkey] + Array(self.extras.values) {
          _ = listener.register(false)
        }
        // Leave shortcuts such as ⇧⌘S to the screenshot editor while it owns input.
        guard recording == nil, !editing else { return }
        self.model.failedExtras = []
        for (action, listener) in self.extras {
          if let key = keys.extra[action], !listener.register(true, shortcut: key) { self.model.failedExtras.insert(action) }
        }
        self.model.hotkeyFailed = !self.hotkey.register(flags.0, shortcut: keys.panel)
        self.model.clipKeyFailed = !self.clipboardHotkey.register(flags.1, shortcut: keys.clipboard)
        self.model.captureKeyFailed = !self.captureHotkey.register(flags.2, shortcut: keys.capture)
      }.store(in: &subscriptions)
    model.$capsuleEnabled.receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshBadge() }
      .store(in: &subscriptions)
    status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    if let b = status.button {
      b.image = IslandMark.template
      b.toolTip = "Islet · 点击展开，右键查看选项"
      b.target = self
      b.action = #selector(toggle)
      b.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }
    localInput = NSEvent.addLocalMonitorForEvents(matching: [
      .leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel,
    ]) { [weak self] event in
      if event.type == .keyDown, let model = self?.model, let action = model.recording {
        if event.keyCode == 53 { model.recording = nil; return nil }
        var keys = model.profile.shortcuts
        keys[action] = Shortcut(event)
        guard keys.valid else {
          model.shortcutMessage = "请用不重复的组合键，包含至少两个修饰键（含 ⌘ 或 ⌃）和一个字母或数字。"
          return nil
        }
        model.profile.shortcuts = keys
        model.recording = nil
        model.shortcutMessage = ""
        return nil
      }
      if event.type == .keyDown, let self, !self.model.capture.selecting,
         !self.model.capture.pictures.annotating, self.model.clipHotkey,
         Shortcut(event) == self.model.profile.shortcuts.clipboard {
        if !event.isARepeat { self.model.openHistory() }
        return nil
      }
      if event.type == .leftMouseDown || event.type == .rightMouseDown {
        self?.clips.dismissIfOutside(event.window)
        if let self, self.menuAnchor != nil, event.window !== self.panel,
           event.window !== self.status.button?.window, event.window?.parent !== self.panel,
           event.window?.level == .normal, !self.model.pinned, !self.model.isChoosing,
           !self.model.translating, !self.model.sharing { self.dismissPopup() }
      }
      if event.window === self?.panel {
        self?.foldResultAt = nil
        self?.foldAfterDrop = false
        self?.peeking = false
      }
      return event
    }
    model.$profile.map { ($0.edgeSnap, $0.automatic || $0.shakeEnabled) }.removeDuplicates(by: ==)
      .sink { [weak self] options in
        self?.updateMouseMonitor(edgeSnap: options.0, trackDrops: options.1)
      }.store(in: &subscriptions)
    setInteractionRate(fast: false)
    #if !INTEGRATION
    if !UserDefaults.standard.bool(forKey: "didShowIsletGuide") && model.empty && !panel.isVisible {
      UserDefaults.standard.set(true, forKey: "didShowIsletGuide")
      preferences.show(guide: true)
    } else { openPanel() }
    #else
    openPanel()
    #endif
    #if !INTEGRATION
    model.capture.pictures.restoreSession()
    InstalledUpdate.acknowledgeLaunch(CommandLine.arguments, current: Bundle.main.bundleURL)
    #endif
  }

  private func updateMouseMonitor(edgeSnap: Bool, trackDrops: Bool) {
    if let monitor { NSEvent.removeMonitor(monitor) }
    // A drag can cross into this space without a matching mouse-down.
    var events: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
    if trackDrops || edgeSnap { events.insert(.leftMouseDragged) }
    if edgeSnap {
      events.formUnion([.leftMouseUp, .flagsChanged])
    } else {
      split.cancelDrag()
    }
    monitor = NSEvent.addGlobalMonitorForEvents(matching: events) {
      [weak self] event in
      guard let self else { return }
      if event.type != .leftMouseDown && event.type != .rightMouseDown {
        if event.type == .leftMouseDragged, trackDrops {
          self.dragMoved(to: SplitController.location(of: event))
        }
        if edgeSnap { self.split.trackDrag(event) }
        return
      }
      let click = SplitController.location(of: event)
      if event.type == .leftMouseDown, self.tracking != nil {
        // A distinct mouse-down ends the previous release grace period.
        self.endTracking()
      }
      guard !self.clips.containsClick(at: click) else { return }
      if self.menuAnchor?.contains(click) == true ||
          (self.panel.isVisible && self.panel.frame.contains(click)) { return }
      self.clips.dismiss()
      if event.type == .leftMouseDown {
        if edgeSnap { self.split.beginDrag(event) }
        self.beginTracking(at: click)
      }
      guard !self.model.pinned, !self.model.isChoosing, !self.model.translating,
        !self.temporary, self.panel.isVisible
      else { return }
      self.dismissPopup()
    }
  }

  private var fastInteraction = false
  func setInteractionRate(fast: Bool) {
    guard timer != nil || NSApp.delegate === self else { return }
    guard timer == nil || fastInteraction != fast else { return }
    fastInteraction = fast
    timer?.invalidate()
    let timer = Timer(timeInterval: fast ? 0.1 : 0.65, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        if self.tracking == nil { self.checkDrag() }
        if self.fastInteraction { self.updateHover() }
      }
    }
    self.timer = timer
    timer.tolerance = fast ? 0.025 : 0.14
    RunLoop.main.add(timer, forMode: .common)
  }

  func beginTracking(at point: NSPoint? = nil) {
    guard canTrack, tracking == nil else {
      return
    }
    dropCommitted = false
    dragOrigin = point ?? NSEvent.mouseLocation
    if let point, model.shakeEnabled {
      shake.begin(at: point, now: ProcessInfo.processInfo.systemUptime)
    }
    let highRate = Timer(timeInterval: 1.0 / 90, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.checkDrag() }
    }
    tracking = highRate
    RunLoop.main.add(highRate, forMode: .common)
  }

  // The global button state and pointer are sampled independently of the
  // drag event. A short drag can cross the strip between two timer ticks.
  func dragMoved(to point: NSPoint, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    guard canTrack, !DragSource.Source.draggingOut else { return }
    if releasedAt != nil { resumeDrag(generation: NSPasteboard(name: .drag).changeCount) }
    if tracking == nil { beginTracking(at: point) }
    guard !dropCommitted else { return }
    lastDragEventAt = now
    // A complete reversal may occur between timer ticks. Retain these
    // points even when the drag pasteboard has not been published yet.
    let generation = dragActive ? dragGeneration : NSPasteboard(name: .drag).changeCount
    if !dragActive && generation == dragGeneration { prepareTopReceiver(near: point, now: now) }
    sampleDrag(at: point, generation: generation, now: now, source: .event)
  }

  func configureDropArea(_ area: DropArea) {
    area.didDrop = { [weak self] in self?.dropCommitted = true }
    area.presentDrop = { [weak self] screen in self?.show(on: screen, dropResult: true) }
  }

  func receivedDrop(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    recentShelf = true
    foldAfterDrop = !model.editing && !model.files.isEmpty
    lastInsidePanel = now
    // The inline receipt is the only confirmation when banners are suppressed.
    let quiet = model.quiet || panel.screen.map(obscured) == true
    dropVisibleUntil = now + (quiet ? 3 : 2)
  }

  func protectsDrop(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
    foldAfterDrop && now < dropVisibleUntil
  }

  private func makeReceiver(_ frame: NSRect, compact: Bool, enter: (() -> Void)? = nil) -> NSPanel {
    let sensor = NSPanel(
      contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    sensor.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
    sensor.collectionBehavior = [
      .canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary,
    ]
    sensor.isOpaque = false
    sensor.hasShadow = compact
    sensor.animationBehavior = .none
    sensor.backgroundColor = .clear
    sensor.hidesOnDeactivate = false
    sensor.isReleasedWhenClosed = false
    let area = DropArea(model: model, sensor: true)
    if compact { area.installShakeBadge(size: frame.size) }
    area.onEnter = enter
    configureDropArea(area)
    sensor.contentView = area
    sensor.setFrame(frame, display: true)
    sensor.orderFrontRegardless()
    if compact {
      sensor.display()
      bounce(sensor, from: 0.88, content: area.subviews.first)
      // Submit the receiver now, even if mouse-up comes before the next tick.
      CATransaction.flush()
    }
    return sensor

  }

  private func trackShake(at point: NSPoint, now: TimeInterval, source: HorizontalShake.Source) {
    if let target = shakePanel {
      if target.frame.contains(point) {
        lastInsideShake = now
      } else if now - lastInsideShake > 0.3 {
        (target.contentView as? DropArea)?.draggingExited(nil)
        target.orderOut(nil)
        shakePanel = nil
        shake = HorizontalShake()
      }
      return
    }
    // Shaking a file is an explicit request, including in full-screen apps.
    // Only automatic prompts and the passive top strip follow avoidFullScreen.
    guard !(panel.isVisible && panel.frame.contains(point)),
      shake.record(point, at: now, sensitivity: model.sensitivity, dragConfirmed: dragActive, source: source),
      let screen = WindowLayout.display(at: point, in: NSScreen.screens, frame: \.frame)
    else { return }
    if temporary { finishTemporaryDrop() }
    let frame = ShakeTarget.frame(at: point, in: screen.frame)
    shakePanel = makeReceiver(receiverFrame(frame, on: screen), compact: true)
    lastInsideShake = now
  }

  private func prepareTopReceiver(near point: NSPoint, now: TimeInterval) {
    guard model.automatic, previousDragPoint != point || suppressedTop != nil else { return }
    previousDragPoint = point
    guard let screen = NSScreen.screens.first(where: {
      DropTracking.approaching(point, in: $0.frame, size: model.cardSize)
    }), !hasReceiver(on: screen) else { return }
    if let suppressedTop, suppressedTop.screen == screen, now < suppressedTop.until { return }
    guard !obscured(screen) else {
      suppressedTop = (screen, now + 0.2)
      return
    }
    suppressedTop = nil
    armReceiver(on: screen)
  }

  private func hasReceiver(on screen: NSScreen) -> Bool {
    sensors.contains { $0.screen == screen }
  }

  private func receiverFrame(_ target: NSRect, on screen: NSScreen) -> NSRect {
    TopDropTarget.windowFrame(for: target, in: screen.frame, displays: NSScreen.screens.map(\.frame))
  }

  private func armReceiver(on screen: NSScreen) {
    guard !hasReceiver(on: screen) else { return }
    let card = panel.isVisible && closing == nil && menuAnchor == nil ? panel.frame : nil
    let frame = TopDropTarget.receiver(in: screen.frame, size: model.cardSize, card: card)
    let sensor = makeReceiver(receiverFrame(frame, on: screen), compact: false) { [weak self] in
      self?.enteredReceiver(on: screen)
    }
    sensors.append(sensor)
  }

  private func enteredReceiver(on screen: NSScreen) {
    guard !dropCommitted, model.automatic, canTrack else { return }
    // An actual matching AppKit destination callback is authoritative even
    // when the drag pasteboard generation has not changed between polls.
    dragActive = true
    dragGeneration = NSPasteboard(name: .drag).changeCount
    reveal(on: screen)
  }

  func armSensors() {
    for screen in NSScreen.screens where !hasReceiver(on: screen) && !obscured(screen) {
      armReceiver(on: screen)
    }
    // Accept a direct drop onto the visible menu bar icon as well. Cover only
    // the actual icon, never the gap between it and the center of the screen.
    guard statusReceiver == nil, let button = status?.button, let window = button.window,
      window.isVisible, let screen = window.screen, hasReceiver(on: screen) else { return }
    let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
    guard !frame.isEmpty, screen.frame.contains(frame),
      screen.frame.maxY - frame.maxY <= NSStatusBar.system.thickness,
      !sensors.contains(where: { $0.frame.intersects(frame) }) else { return }
    statusReceiver = makeReceiver(receiverFrame(frame, on: screen), compact: false) { [weak self] in
      self?.enteredReceiver(on: screen)
    }
  }

  // Keep the same AppKit destination from the top pixel through the bottom
  // of the revealed card, including over the SwiftUI editor and scroll views.
  private func fitTopSensors(to card: NSRect?) {
    for sensor in sensors {
      guard let screen = sensor.screen else { continue }
      let target = TopDropTarget.receiver(in: screen.frame, size: model.cardSize, card: card)
      let frame = receiverFrame(target, on: screen)
      if sensor.frame != frame { sensor.setFrame(frame, display: true) }
    }
  }

  func endTracking() {
    tracking?.invalidate()
    tracking = nil
    releasedAt = nil
    lastDragEventAt = nil
    previousDragPoint = nil
    dragOrigin = nil
    dragActive = false
    suppressedTop = nil
    shake = HorizontalShake()
    for sensor in sensors {
      // A cancelled drag may never send an exit to the old window.
      (sensor.contentView as? DropArea)?.draggingExited(nil)
      sensor.orderOut(nil)
    }
    sensors.removeAll()
    (statusReceiver?.contentView as? DropArea)?.draggingExited(nil)
    statusReceiver?.orderOut(nil)
    statusReceiver = nil
    guard let receiver = shakePanel else { return }
    (receiver.contentView as? DropArea)?.draggingExited(nil)
    receiver.ignoresMouseEvents = true
    shakePanel = nil
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
      if let animation = (receiver.contentView as? DropArea)?.shakeAnimation,
        let accepted = animation.acceptedAt
      {
        let remaining = accepted + animation.collapseDuration - ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, remaining)) { receiver.orderOut(nil) }
      } else {
        receiver.orderOut(nil)
      }
    }
  }

  func releaseDrag(at point: NSPoint, now: TimeInterval) {
    if tracking != nil {
      if !dropCommitted {
        // A fresh drag event can arrive ahead of the system button state.
        // Keep the receiver in place while the source is still moving.
        if let lastDragEventAt, now - lastDragEventAt < 0.09 { return }
        // A fast release may be the first poll to see the drag pasteboard
        // change. Allow a late enter, but never import data on mouse-up.
        if !dragActive, releasedAt == nil, model.automatic, !DragSource.Source.draggingOut {
          let generation = NSPasteboard(name: .drag).changeCount
          if generation != dragGeneration {
            dragGeneration = generation
            armSensors()
          }
        }
        // The first enter may follow mouse-up. Once entered, allow AppKit
        // time to deliver prepare/perform even if the pointer has moved.
        let entered = model.hover || (shakePanel?.contentView as? DropArea)?.receivingExternalDrag == true
        let nearShake = shakePanel.map { $0.frame.contains(point) || now - lastInsideShake < 0.18 } ?? false
        if releasedAt != nil || entered || nearShake ||
          statusReceiver?.frame.contains(point) == true ||
          sensors.contains(where: { TopDropTarget.contains(point, inReceiver: $0.frame) }) {
          let start = releasedAt ?? now
          releasedAt = start
          if DropTracking.waitForDrop(sinceRelease: now - start, entered: entered) { return }
          model.hoverTarget = nil
        }
      }
      dragGeneration = NSPasteboard(name: .drag).changeCount
      endTracking()
    }
    if temporary && !dropCommitted { updateDrag(down: false, point: point) }
  }

  func resumeDrag(generation: Int) {
    guard releasedAt != nil else { return }
    // Button polling can briefly report up during a trackpad drag. Retain
    // the negotiated receiver until a new gesture or generation is observed.
    if !dropCommitted && generation == dragGeneration {
      releasedAt = nil
    } else {
      endTracking()
    }
  }

  func checkDrag() {
    guard canTrack else {
      if tracking != nil { endTracking() }
      return
    }
    if NSEvent.pressedMouseButtons & 1 == 0 {
      if tracking != nil || temporary {
        releaseDrag(at: NSEvent.mouseLocation, now: ProcessInfo.processInfo.systemUptime)
      }
      return
    }
    if releasedAt != nil { resumeDrag(generation: NSPasteboard(name: .drag).changeCount) }
    if tracking == nil { beginTracking() }
    guard !dropCommitted, !DragSource.Source.draggingOut else { return }
    let generation = dragActive ? dragGeneration : NSPasteboard(name: .drag).changeCount
    sampleDrag(at: NSEvent.mouseLocation, generation: generation, now: ProcessInfo.processInfo.systemUptime)
  }

  func sampleDrag(at point: NSPoint, generation: Int, now: TimeInterval,
                  source: HorizontalShake.Source = .poll) {
    if !dragActive, generation != dragGeneration {
      dragGeneration = generation
      dragActive = true
      if model.automatic { armSensors() }
    } else if !dragActive, let origin = dragOrigin,
              abs(point.x - origin.x) + abs(point.y - origin.y) >= 5 {
      prepareTopReceiver(near: point, now: now)
    }
    if dragActive && model.automatic { updateDrag(down: true, point: point) }
    if model.shakeEnabled { trackShake(at: point, now: now, source: source) }
  }

  func reveal(on screen: NSScreen) {
    // A suppressed top-edge reveal must not dismiss a shake receiver or
    // erase a gesture in progress near the top of a full-screen window.
    if temporary && panel.isVisible && panel.screen == screen {
      mostRecentTrigger = Date()
      return
    }
    // Avoid enumerating every window at the 90 Hz drag sampling rate.
    let now = ProcessInfo.processInfo.systemUptime
    if let suppressedTop, suppressedTop.screen == screen, now < suppressedTop.until { return }
    if obscured(screen) {
      suppressedTop = (screen, now + 0.2)
      return
    }
    // A drag may cross from a suppressed full-screen space onto this desktop.
    if dragActive && model.automatic { armReceiver(on: screen) }
    (shakePanel?.contentView as? DropArea)?.draggingExited(nil)
    shakePanel?.orderOut(nil)
    shakePanel = nil
    shake = HorizontalShake()
    mostRecentTrigger = Date()
    if panel.isVisible && closing == nil && panel.screen == screen && menuAnchor == nil { return }
    if !temporary || panel.screen != screen {
      if !temporary { restoring = panel.isVisible && closing == nil }
      show(on: screen, forDrop: true)
    }
  }

  func updateDrag(down: Bool, point: NSPoint) {
    if down {
      // The shake window can overlap the automatic top strip. Do not
      // replace the active destination while the pointer is inside it.
      if shakePanel?.frame.contains(point) == true { return }
      if statusReceiver?.frame.contains(point) == true, let screen = statusReceiver?.screen {
        reveal(on: screen)
        return
      }
      if panel.isVisible && closing == nil && !temporary && panel.frame.contains(point) { return }
      if let screen = NSScreen.screens.first(where: { TopDropTarget.contains(point, in: $0.frame, size: model.cardSize) }) {
        reveal(on: screen)
      } else if temporary && panel.frame.contains(point) {
        mostRecentTrigger = Date()
      }
    }
    if temporary && !dropCommitted
      && Date().timeIntervalSince(mostRecentTrigger) > (down ? 0.55 : 0.32)
    {
      finishTemporaryDrop()
    }
  }

  private func finishTemporaryDrop() {
    if restoring { show(on: panel.screen, restorePage: true) } else { hide() }
  }

  // A passive hover or a cancelled drag isn't a page choice. Keep the
  // remembered tab separate from the hidden panel's transient routing state.
  private func rememberPanelPage() {
    guard panel?.isVisible == true, !temporary, !peeking, lastPageWasLive != model.showingLive else { return }
    lastPageWasLive = model.showingLive
    #if !INTEGRATION
    UserDefaults.standard.set(lastPageWasLive, forKey: "lastPanelWasLive")
    #endif
  }

  func show(on screen: NSScreen? = nil, forDrop: Bool = false, peek: Bool = false,
            reanchor: Bool = false, restorePage: Bool = false, dropResult: Bool = false) {
    guard !model.capture.selecting else { return }
    // A successful drop is presented on the next main-loop turn. The
    // pointer may already have left the display that accepted it.
    let dropScreen = temporary && dropCommitted ? panel.screen : nil
    guard
      let display = screen ?? model.preferredScreen ?? dropScreen
        ?? WindowLayout.display(at: NSEvent.mouseLocation, in: NSScreen.screens, frame: \.frame)
        ?? NSScreen.main
    else { return }
    let reversing = closing != nil
    let returningFromDrag = temporary && restorePage
    closing = nil
    if forDrop || (dropResult && !panel.isVisible) || peek || display != lastScreen {
      if menuAnchor != nil { setMenuExpanded(false) }
      menuAnchor = nil
    }
    if forDrop || dropResult {
      rememberPanelPage()
      model.showingLive = false
    } else if restorePage {
      if (!panel.isVisible || temporary || peeking) && model.archiveScreen == nil {
        model.showingLive = lastPageWasLive
      }
    } else if !panel.isVisible && model.badgeShowsLive && !recentShelf {
      model.showingLive = true
    }
    if !peek { clips.dismiss() }
    model.setShelfPanelVisible(true)
    let opening = !panel.isVisible
    lastScreen = display
    hoverSince = nil
    foldAfterDrop = false
    foldResultAt = nil
    peeking = peek
    lastInsidePanel = ProcessInfo.processInfo.systemUptime
    capsule?.orderOut(nil)
    temporary = forDrop
    panel.level =
      forDrop ? NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1) : .floating
    let size = model.cardSize
    panel.contentView?.subviews.first?.frame = NSRect(origin: .zero, size: size)
    let frame = menuAnchor.map {
      TopDropTarget.popup(button: $0, visible: display.visibleFrame, size: size)
    } ?? TopDropTarget.panel(
      in: display.frame, visible: display.visibleFrame,
      safeTop: display.safeAreaInsets.top, dragging: forDrop, size: size)
    panel.setFrame(frame, display: true)
    fitTopSensors(to: menuAnchor == nil ? frame : nil)
    if forDrop {
      cardLayer?.removeAnimation(forKey: "popup")
    } else if opening || reversing || reanchor {
      panel.contentView?.layoutSubtreeIfNeeded()
      panel.displayIfNeeded()
      if menuAnchor != nil { setMenuExpanded(true) }
      if !animatePopup(opening: true) { cardLayer?.removeAnimation(forKey: "popup") }
    }
    // File drops should leave Finder ready for the next selection.
    if forDrop || peek || returningFromDrag || (dropResult && !model.editing) {
      panel.orderFrontRegardless()
    } else {
      NSApp.activate(ignoringOtherApps: true)
      panel.makeKeyAndOrderFront(nil)
    }
    model.notice.reposition()
    setInteractionRate(fast: true)
  }

  private let menuIcon = MenuIconTransition()

  private func setMenuExpanded(_ expanded: Bool) {
    guard let button = status?.button else { return }
    menuIcon.update(button, expanded: expanded, motion: model.motion, speed: model.profile.speed)
  }

  private var cardLayer: CALayer? { panel.contentView?.subviews.first?.layer }
  private let closeDuration = 0.16

  private func animatePopup(opening: Bool) -> Bool {
    guard model.motion, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
          let layer = cardLayer else { return false }
    let bounds = layer.bounds
    let anchorX = (menuAnchor?.midX ?? panel.frame.midX) - panel.frame.minX
    let x = anchorX - bounds.width * layer.anchorPoint.x
    let y = bounds.height * (1 - layer.anchorPoint.y)
    let anchored = menuAnchor != nil
    let current = layer.animation(forKey: "popup") == nil ? nil : layer.presentation()
    let duration = anchored ? (opening ? 0.48 : 0.24) : (opening ? 0.34 : closeDuration)
    let zoom = CAKeyframeAnimation(keyPath: "transform")
    let small: CGFloat = anchored ? 0.08 : 0.58
    let start = current?.transform.m11 ?? (opening ? small : 1)
    let end: CGFloat = opening ? 1 : small
    let samples: [CGFloat]
    if anchored {
      // Progress sampled from the menu recording, at 1/30 s intervals on opening
      // and 1/60 s on dismissal. Keep the top edge stationary through the full turn.
      samples = opening
        ? [0, 0.28, 0.50, 0.66, 0.76, 0.84, 0.89, 0.93, 0.955, 0.971, 0.983, 0.991, 0.996, 0.999, 1]
        : [0, 0.16, 0.30, 0.42, 0.53, 0.61, 0.69, 0.76, 0.82, 0.87, 0.91, 0.94, 0.97, 0.99, 1]
    } else {
      samples = [0, 1]
      zoom.timingFunctions = [opening ? CAMediaTimingFunction(controlPoints: 0.19, 0.82, 0.24, 1)
        : CAMediaTimingFunction(controlPoints: 0.45, 0, 0.82, 0.52)]
    }
    zoom.values = samples.map { progress -> NSValue in
      let scale = start + (end - start) * progress
      let offset = anchored ? 0 : (1 - scale) * 10 / (1 - small)
      let translation = CATransform3DMakeTranslation(x * (1 - scale), y * (1 - scale) + offset, 0)
      return NSValue(caTransform3D: CATransform3DScale(translation, scale, scale, 1))
    }
    zoom.duration = duration
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = current?.opacity ?? (opening ? 0 : 1)
    fade.toValue = opening ? 1 : 0
    fade.duration = opening ? (anchored ? 0.12 : 0.15) : duration
    fade.timingFunction = CAMediaTimingFunction(name: opening ? .easeOut : .easeIn)
    let group = CAAnimationGroup()
    group.animations = [zoom, fade]
    group.speed = Float(model.profile.speed)
    group.duration = zoom.duration
    group.isRemovedOnCompletion = opening
    group.fillMode = .both
    layer.add(group, forKey: "popup")
    return true
  }

  func dismissPopup() {
    // A capture can be requested while the previous closing animation is in flight.
    if model.capture.selecting { hide(); return }
    guard closing == nil else { return }
    guard panel.isVisible, !temporary, !model.sharing else { hide(); return }
    if menuAnchor != nil { setMenuExpanded(false) }
    let token = UUID()
    closing = token
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self] in
      Task { @MainActor in
        guard let self, self.closing == token else { return }
        self.hide()
      }
    }
    let animated = animatePopup(opening: false)
    CATransaction.commit()
    if !animated { hide() }
  }

  func hide() {
    rememberPanelPage()
    closing = nil
    menuAnchor = nil
    setMenuExpanded(false)
    panel.orderOut(nil)
    model.setShelfPanelVisible(false)
    cardLayer?.removeAnimation(forKey: "popup")
    if model.fileSearch != nil { model.fileSearch = nil }
    foldResultAt = nil
    foldAfterDrop = false
    peeking = false
    quickLook.close()
    hoverSince = nil
    model.hoverTarget = nil
    fitTopSensors(to: nil)
    model.showingLive = false
    temporary = false
    screenEvents.drain()
    if recentShelf && !model.capture.selecting && !model.busy {
      if !model.files.isEmpty || !model.draft.isEmpty { revealBriefly() }
      recentShelf = false
    }
    refreshBadge()
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    split.watchOption(model.profile.splitWithOption)
  }

  func applicationWillHide(_ notification: Notification) {
    model.notice.dismiss()
    model.setShelfPanelVisible(false)
  }

  func applicationDidUnhide(_ notification: Notification) {
    if panel?.isVisible == true { model.setShelfPanelVisible(true) }
  }

  func applicationDidChangeScreenParameters(_ notification: Notification) {
    split.dismiss()
    if menuAnchor != nil {
      hide()
    } else if panel?.isVisible == true && !temporary {
      show(on: panel.screen, peek: peeking)
    } else {
      refreshBadge()
    }
  }

  static func statusAnchor(_ rect: NSRect, on screen: NSScreen, pointer: NSPoint) -> NSRect {
    // AppKit can return a placeholder straddling the bottom of the screen while
    // laying out a new item, or the frame of a mirrored item on another screen.
    let frame = screen.frame
    let barHeight = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top)
    if !rect.isEmpty, frame.contains(rect), frame.maxY - rect.maxY <= barHeight {
      return rect
    }
    let width = rect.width > 0 ? rect.width : barHeight
    let height = max(barHeight, frame.maxY - screen.visibleFrame.maxY)
    let x = min(max(frame.minX, pointer.x - width / 2), frame.maxX - width)
    return NSRect(x: x, y: frame.maxY - height, width: width, height: height)
  }

  @objc func toggle() {
    if NSApp.currentEvent?.type == .rightMouseUp {
      status.menu = statusMenu()
      status.button?.performClick(nil)
      status.menu = nil
    } else if let button = status?.button, let window = button.window,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? window.screen {
      // A neighboring status item can move our button by more than its width.
      // The display identifies the open menu even when the two frames no longer overlap.
      let dismiss = panel.isVisible && closing == nil && menuAnchor != nil && lastScreen == screen
      let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
      lastScreen = screen
      menuAnchor = Self.statusAnchor(rect, on: screen, pointer: NSEvent.mouseLocation)
      if dismiss {
        dismissPopup()
        return
      }
      show(on: screen, reanchor: true, restorePage: true)
    } else if panel.isVisible {
      dismissPopup()
    } else {
      openPanel()
    }
  }

  @objc func openRecordingOptions() {
    clips.dismiss()
    model.screenRecorder.configure(model)
  }

  @objc func stopRecording() { model.screenRecorder.stop() }

  @objc func pinScreenshot() { beginCapture(pin: true) }
  @objc func pinClipboard() { model.capture.pinClipboard(model) }
  @objc func togglePictures() { model.capture.pictures.toggleVisibility() }
  @objc func restorePicture() { model.capture.pictures.restoreLast() }
  @objc func closePictures() { model.capture.pictures.closeAll() }

  @objc func takeScreenshot() { beginCapture(pin: false) }

  private func beginCapture(pin: Bool, fromShortcut: Bool = false) {
    guard !model.isChoosing, !model.busy, !model.sharing, !model.translating else { return }
    // Inspect the windows before closing anything. A menu or a departing
    // preview needs time to leave the compositor before the desktop is read.
    let trigger: CaptureShortcut?
    if fromShortcut {
      let key = model.profile.shortcuts[pin ? .pinCapture : .capture]
      let icon = status?.button?.window
      let visible = NSApp.windows.contains { $0 !== icon && $0.isVisible }
      trigger = CaptureShortcut(key.modifiers, pressed: NSEvent.modifierFlags, needsDismissal: visible)
    } else {
      trigger = nil
    }
    clips.dismiss()
    quickLook.close()
    guard model.archiveScreen == nil else {
      show()
      model.showingLive = false
      model.error = "请先返回暂存，再使用截图功能。"
      return
    }
    model.capture.start(model, pin: pin, shortcut: trigger)
  }
  @objc func openCommands() { commands.toggle(nil) }
  @objc func openClips() { model.openHistory() }
  @objc func settings() { model.openSettings() }
  @objc func openPanel() { show(restorePage: true) }
  @objc func pickFiles() {
    show()
    model.choose()
  }
  @objc func quit() { if !model.busy { NSApp.terminate(nil) } else { show() } }
  func application(_ application: NSApplication, open urls: [URL]) {
    if !model.busy { model.add(urls.filter(\.isFileURL)) }
    show()
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    guard !model.capture.selecting else { return false }
    openPanel()
    return true
  }
  private var updateBlocker: String? {
    if model.busy || model.renaming || model.sharing || model.isChoosing || model.translating
      || model.screenRecorder.phase != .idle || model.capture.selecting || model.organizer.working || model.live.active {
      return "轻屿正忙，请结束当前操作后再更新。"
    }
    if !model.restoreShelf && model.hasShelfContent {
      return "暂存恢复已关闭。请先保存草稿和暂存项目，或开启暂存恢复。"
    }
    return nil
  }

  private func openTerminalUpdate() async -> String {
    if let issue = updateBlocker { return issue }
    guard !checkingInstall else { return "已有更新正在进行。" }
    checkingInstall = true
    defer { checkingInstall = false }
    do {
      let command = try await InstalledUpdate.terminalCommand(current: Bundle.main.bundleURL)
      if let issue = updateBlocker { return issue }
      // Pass a signed local document to Terminal without composing shell text.
      _ = try await NSWorkspace.shared.open([command], withApplicationAt: InstalledUpdate.terminal,
                                             configuration: .init())
      return "已请求在终端更新，请在终端窗口查看进度和结果。"
    } catch {
      return "无法启动终端更新：\(error.localizedDescription)"
    }
  }

  private func downloadAndInstall(version: String, url: URL) async -> InstalledUpdate.Outcome {
    if let issue = updateBlocker { return .init(issue) }
    guard !checkingInstall else { return .init("已在下载更新。") }
    checkingInstall = true
    defer { checkingInstall = false }
    do {
      guard let lock = try InstalledUpdate.installerLock(in: Bundle.main.bundleURL) else {
        return .init("终端更新正在进行，请在终端查看进度。")
      }
      defer { try? lock.close() }
      let staged = try await InstalledUpdate.prepare(version: version, releaseURL: url,
                                                      current: Bundle.main.bundleURL)
      // A signed, verified package is not necessarily approved by Gatekeeper.
      // Do not exit or replace the running copy simply to discover that later.
      if !(await InstalledUpdate.automaticRestartAllowed(staged.candidate)) {
        defer { staged.discard() }
        guard let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        else { return .init("macOS 未确认新版适合自动安装，请从 GitHub 发布页正常安装。") }
        do {
          let saved = try InstalledUpdate.saveManualArchive(staged, in: downloads)
          return .init("安装包已校验并保存。macOS 未确认新版适合自动重启，当前版本仍在运行。请在访达中正常解压、退出旧版并替换安装，按系统安全提示操作。",
                       savedArchive: saved)
        } catch {
          return .init("无法保存安装包：\(error.localizedDescription)。原版本未退出，请打开 GitHub 发布页正常安装。")
        }
      }
      if let issue = updateBlocker { staged.discard(); return .init(issue) }
      pendingUpdate = staged
      updateFailure = nil
      NSApp.terminate(nil)
      return .init(updateFailure ?? "更新重启已取消。")
    } catch {
      return .init("更新未完成：\(error.localizedDescription)")
    }
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // Work can start while Terminal downloads the ZIP. Recheck at the
    // actual quit request and cancel on a failed backup just like native updates.
    if pendingUpdate != nil || InstalledUpdate.terminalUpdateRunning(in: Bundle.main.bundleURL) {
      let update = pendingUpdate
      pendingUpdate = nil
      if let issue = updateBlocker {
        updateFailure = issue
      } else if !clips.flushBackup() {
        updateFailure = model.clipBackupError == ClipBackup.eraseFailure
          ? "剪贴板备份未能删除，已取消更新。" : "剪贴板历史未能保存，已取消更新。"
      } else if !recovery.stop(keepObserving: true) {
        updateFailure = "暂存未能保存，已取消更新。原版本仍在运行。"
      } else {
        do {
          try update?.startHelper()
          return .terminateNow
        } catch {
          updateFailure = "无法启动更新程序，原版本仍在运行。"
        }
      }
      update?.discard()
      if update == nil {
        show()
        model.error = updateFailure ?? "终端更新已取消。"
      }
      return .terminateCancel
    }
    if model.screenRecorder.phase == .configuring { model.screenRecorder.cancelConfiguration() }
    guard model.screenRecorder.phase == .idle else {
      show()
      model.error = "请先停止录屏，等待视频保存完成后再退出。"
      return .terminateCancel
    }
    // The worker may have already moved a file while the shelf still has its old path.
    guard !model.renaming else { return .terminateCancel }
    while !clips.flushBackup() {
      let alert = NSAlert()
      let deleting = model.clipBackupError == ClipBackup.eraseFailure
      alert.messageText = deleting ? "剪贴板备份未能删除" : "剪贴板历史未能保存"
      alert.informativeText = model.clipBackupError + (deleting
        ? " 下次启动时会重试删除。" : " 继续退出会丢失本次未保存的历史。")
      alert.addButton(withTitle: "取消退出").keyEquivalent = "\u{1b}"
      alert.addButton(withTitle: "重试")
      alert.addButton(withTitle: "仍然退出").hasDestructiveAction = true
      switch alert.runModal() {
      case .alertSecondButtonReturn: continue
      case .alertThirdButtonReturn: break
      default: return .terminateCancel
      }
      break
    }
    while !recovery.stop() {
      let saving = model.restoreShelf && model.hasShelfContent
      let alert = NSAlert()
      alert.alertStyle = .warning
      alert.messageText = saving ? "暂存未能完整保存" : "暂存恢复副本未能清除"
      alert.informativeText = saving
        ? "请检查磁盘空间和存储权限后重试。直接退出会清理临时图片，未保存的草稿和图片可能丢失。"
        : "请检查存储权限后重试。直接退出可能会让旧草稿或图片副本留在本机。"
      alert.addButton(withTitle: "取消退出").keyEquivalent = "\u{1b}"
      alert.addButton(withTitle: "重试")
      alert.addButton(withTitle: saving ? "放弃保存并退出" : "仍然退出").hasDestructiveAction = true
      alert.window.level = .popUpMenu
      sender.activate(ignoringOtherApps: true)
      switch alert.runModal() {
      case .alertSecondButtonReturn: continue
      case .alertThirdButtonReturn: return .terminateNow
      default: return .terminateCancel
      }
    }
    return .terminateNow
  }
  func applicationWillTerminate(_ notification: Notification) {
    rememberPanelPage()
    // Closing a pin editor publishes its final state. It must not reinstall shortcuts.
    subscriptions.removeAll()
    if let monitor { NSEvent.removeMonitor(monitor) }
    if let localInput { NSEvent.removeMonitor(localInput) }
    monitor = nil
    localInput = nil
    split.stop()
    menuIcon.stop()
    screenEvents.stop()
    clips.stop()
    hotkey.stop()
    captureHotkey.stop()
    clipboardHotkey.stop()
    extras.values.forEach { $0.stop() }
    model.capture.stop()
    quickLook.close()
    model.discardClipboardFiles()
  }
}
