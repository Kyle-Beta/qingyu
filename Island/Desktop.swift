import AppKit
import Combine
import SwiftUI

struct DragSource: NSViewRepresentable {
  let urls: [URL]
  var onClick: (() -> Void)? = nil
  var onSuccess: (([URL]) -> Void)? = nil
  func makeNSView(context: Context) -> Source { Source() }
  func updateNSView(_ nsView: Source, context: Context) {
    nsView.urls = urls
    nsView.onClick = onClick
    nsView.onSuccess = onSuccess
  }
  final class Source: NSView, NSDraggingSource {
    var urls: [URL] = []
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
      downAt = event.locationInWindow
      batch = urls
    }
    override func mouseUp(with event: NSEvent) {
      guard downAt != nil else { return }
      defer { downAt = nil; batch = [] }
      if batch == urls, bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func mouseDragged(with event: NSEvent) {
      guard let start = downAt, !urls.isEmpty,
        hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 3
      else { return }
      downAt = nil
      // A capture or paste may have changed the shelf while the mouse was held.
      guard batch == urls else { batch = []; return }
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
    ) -> NSDragOperation { .copy }
  }
}

final class IslandPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  var model: Model!
  override func cancelOperation(_ sender: Any?) {
    if model.fileSearch != nil { model.fileSearch = nil } else { model.hide() }
  }
  func handleFileKey(_ event: NSEvent) -> Bool {
    guard event.type == .keyDown, model.canFindFile else { return false }
    let editor = firstResponder as? NSTextView
    guard editor?.hasMarkedText() != true else { return false }
    let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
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
    if flags.isEmpty {
      model.stepSelection(offset)
      return true
    }
    if flags == .option, model.fileSearch == nil, let id = model.selectedID {
      model.moveEntry(id, by: offset)
      return true
    }
    return false
  }
  override func sendEvent(_ event: NSEvent) {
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
      model.hide()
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

extension NSView {
  func embed(_ content: NSView, frame: NSRect, radius: CGFloat) {
    content.frame = NSRect(origin: .zero, size: frame.size)
    content.autoresizingMask = [.width, .height]
    if #available(macOS 26.0, *) {
      let effect = NSGlassEffectView(frame: frame)
      effect.cornerRadius = radius
      effect.style = .regular
      effect.contentView = content
      addSubview(effect)
    } else {
      let material = NSVisualEffectView(frame: frame)
      material.blendingMode = .behindWindow
      material.material = .popover
      material.state = .active
      material.wantsLayer = true
      material.layer?.cornerRadius = radius
      material.layer?.masksToBounds = true
      material.addSubview(content)
      addSubview(material)
    }
  }
}

final class DropArea: NSView {
  let model: Model
  var compact = false
  var onEnter: (() -> Void)?
  var didDrop: (() -> Void)?
  func installShakeBadge(size: NSSize) {
    compact = true
    let badge = NSHostingView(
      rootView: VStack(spacing: 7) {
        Label("松手放入Islet", systemImage: "tray.and.arrow.down.fill")
          .font(.system(size: 17, weight: .semibold)).foregroundStyle(.primary)
        Image(systemName: "chevron.compact.down").font(.system(size: 28, weight: .semibold))
          .foregroundStyle(Mono.ink)
      }.padding(.bottom, 26).frame(width: size.width, height: size.height)
        .overlay(
          RoundedRectangle(cornerRadius: 30, style: .continuous).strokeBorder(
            Mono.ink.opacity(0.65), lineWidth: 2)))
    badge.sizingOptions = []
    embed(badge, frame: NSRect(origin: .zero, size: size), radius: 30)
  }
  init(model: Model, sensor: Bool = false) {
    self.model = model
    let frame = NSRect(x: 0, y: 0, width: 490, height: 398)
    super.init(frame: frame)
    if !sensor {
      let hosting = NSHostingView(rootView: IslandView(model: model))
      hosting.sizingOptions = []
      // The SwiftUI panel owns its opaque shape. Leave the drag gap transparent.
      hosting.frame = frame
      hosting.autoresizingMask = []
      addSubview(hosting)
    }
    registerForDraggedTypes([.fileURL, .URL, .string] + Model.pasteImageFormats.map { $0.0 })
  }
  required init?(coder: NSCoder) { fatalError() }
  override func draw(_ dirtyRect: NSRect) {
    if compact { return }
    if subviews.isEmpty {
      NSColor(white: 0, alpha: 0.012).setFill()
      bounds.fill()
      return
    }
    // Keep the gap above the visible card hit-testable during a drag.
    if bounds.height > 398 {
      NSColor(white: 0, alpha: 0.01).setFill()
      NSRect(x: 0, y: 398, width: bounds.width, height: bounds.height - 398).fill()
    }
  }
  private func acceptsDrag(_ sender: NSDraggingInfo) -> Bool {
    !model.busy && !model.sharing && !model.isChoosing && !model.translating
      && !(sender.draggingSource is DragSource.Source)
      && sender.draggingSourceOperationMask.contains(.copy)
  }
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard acceptsDrag(sender) else { return [] }
    onEnter?()
    if !compact { model.hover = true }
    return .copy
  }
  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    // An overlapping sensor can exit after the card has already entered.
    // The other view's exit must not cancel an otherwise valid drop.
    guard acceptsDrag(sender) else { return [] }
    if !compact && !model.hover { model.hover = true }
    return .copy
  }
  override func draggingExited(_ sender: NSDraggingInfo?) { model.hover = false }
  override func draggingEnded(_ sender: NSDraggingInfo) { model.hover = false }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    model.hover = false
    guard acceptsDrag(sender) else { return false }
    didDrop?()
    let success = model.accept(sender.draggingPasteboard)
    DispatchQueue.main.async {
      self.model.present()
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
  let recovery = ShelfRecovery()
  let screenEvents = ScreenEvents()
  var foldResultAt: TimeInterval?
  var panel: IslandPanel!
  var capsule: NSPanel?
  var lastScreen: NSScreen?
  var hoverSince: TimeInterval?
  var lastInsidePanel: TimeInterval = 0
  var peeking = false
  var foldAfterDrop = false
  var localInput: Any?
  let quickLook = IslandPreview()
  lazy var preferences = IslandPreferences(model: model)
  private var checkingInstall = false
  private var pendingUpdate: InstalledUpdate.Prepared?
  private var updateFailure: String?
  let hotkey = IslandHotkey()
  let captureHotkey = IslandHotkey(capture: true)
  private var expiry: Task<Void, Never>?
  var recentShelf = false
  func revealBriefly() {
    guard model.minimalCapsule else { return }
    model.badgeUntil = Date().addingTimeInterval(6)
    expiry?.cancel()
    expiry = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(6)) } catch { return }
      guard let self else { return }
      self.model.badgeUntil = nil
      self.refreshBadge()
    }
  }
  lazy var clips = ClipboardController(model: model)
  var subscriptions = Set<AnyCancellable>()
  var status: NSStatusItem!
  var monitor: Any?
  var temporary = false
  var timer: Timer?
  var mostRecentTrigger = Date.distantPast
  var restoring = false
  // These panels exist only during a system drag. They are in place before
  // the cursor arrives, even when the first motion into the strip is the last.
  var sensors: [NSPanel] = []
  var tracking: Timer?
  var dragGeneration = NSPasteboard(name: .drag).changeCount
  var dragActive = false
  var dropCommitted = false
  var shake = HorizontalShake()
  var shakePanel: NSPanel?
  var lastInsideShake: TimeInterval = 0
  var canTrack: Bool {
    (model.automatic || model.shakeEnabled) && !model.busy && !model.sharing && !model.isChoosing
  }
  static func main() {
    let args = CommandLine.arguments
    if args.count == 5 && args[1] == InstalledUpdate.helperFlag, let parent = pid_t(args[2]) {
      let app = NSApplication.shared
      app.setActivationPolicy(.accessory)
      Task {
        await InstalledUpdate.runHelper(pid: parent, stage: URL(fileURLWithPath: args[3]),
          version: args[4], current: Bundle.main.bundleURL)
        exit(EXIT_SUCCESS)
      }
      app.run()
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
    panel = IslandPanel(
      contentRect: NSRect(x: 0, y: 0, width: 490, height: 398),
      styleMask: [.borderless], backing: .buffered, defer: false)
    panel.model = model
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    let area = DropArea(model: model)
    area.didDrop = { [weak self] in self?.dropCommitted = true }
    panel.contentView = area
    panel.title = "Islet"
    model.hide = { [weak self] in self?.hide() }
    model.present = { [weak self] in self?.show() }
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
    model.openSettings = { [weak self] in
      guard let self else { return }
      self.clips.dismiss()
      self.hide()
      self.preferences.show()
    }
    model.installUpdate = { [weak self] version, url in
      guard let self else { return "当前不能自动更新。" }
      return await self.downloadAndInstall(version: version, url: url)
    }
    model.failureReady = { [weak self] in
      guard let self else { return }
      if let screen = self.lastScreen ?? NSScreen.main, self.obscured(screen) { return }
      self.show()
    }
    model.resultReady = { [weak self] in
      guard let self else { return }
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
    model.receivedDrop = { [weak self] in
      guard let self else { return }
      self.recentShelf = true
      self.foldAfterDrop = !self.model.editing && !self.model.files.isEmpty
      self.lastInsidePanel = ProcessInfo.processInfo.systemUptime
    }
    model.refreshCapsule = { [weak self] in self?.refreshBadge() }
    model.togglePreview = { [weak self] in self?.preview($0) }
    model.closePreview = { [weak self] in self?.quickLook.close() }
    model.live.changed = { [weak self] in
      guard let self, !self.panel.isVisible else { return }
      self.refreshBadge()
    }
    model.pomodoro.changed = { [weak self] in
      guard let self else { return }
      if self.model.pomodoro.state == .finished {
        self.model.live.recordCompletion(self.model.pomodoro.label + "结束", timerFinished: true)
      }
      self.refreshBadge()
    }
    let soundEnabled = { UserDefaults.standard.object(forKey: "reminderSound") as? Bool ?? true }
    model.pomodoro.playBeep = {
      guard soundEnabled() else { return }
      guard let tone = NSSound(named: "Tink") else { NSSound.beep(); return }
      tone.stop()
      tone.play()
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
    model.organizer.protectedPaths = { [weak self] in
      guard let self else { return [] }
      let urls = self.model.referencedFiles + self.screenEvents.pending
      return Set(urls.map { $0.standardizedFileURL.path })
    }
    model.organizer.notify = { [weak model] message, failed in
      model?.live.organizationNotice(message, failed: failed)
    }
    installBadge()
    #if !INTEGRATION
    model.organizer.resume()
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
    model.capture.$selecting.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
      self?.refreshBadge()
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
    screenEvents.start(self)
    clips.start()
    captureHotkey.pressed = { [weak self] in self?.takeScreenshot() }
    model.$captureKey.sink { [weak self] enabled in
      guard let self else { return }
      self.model.captureKeyFailed = !self.captureHotkey.register(enabled)
    }.store(in: &subscriptions)
    hotkey.pressed = { [weak self] in
      guard let self, !self.model.isChoosing else { return }
      if self.panel.isVisible && self.panel.isKeyWindow { self.hide() } else { self.openPanel() }
    }
    model.$hotkeyEnabled.sink { [weak self] enabled in
      guard let self else { return }
      self.model.hotkeyFailed = !self.hotkey.register(enabled)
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
      if event.type == .keyDown, event.keyCode == 9,
        event.modifierFlags.intersection([.command, .control, .shift, .option]) == [
          .command, .shift,
        ],
        let self, self.model.clipHotkey
      {
        if !event.isARepeat { self.model.openHistory() }
        return nil
      }
      if event.type == .leftMouseDown || event.type == .rightMouseDown {
        self?.clips.dismissIfOutside(event.window)
      }
      if event.window === self?.panel {
        self?.foldResultAt = nil
        self?.foldAfterDrop = false
        self?.peeking = false
      }
      return event
    }
    monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
      [weak self] event in
      guard let self, !self.clips.containsClick(at: NSEvent.mouseLocation) else { return }
      self.clips.dismiss()
      if event.type == .leftMouseDown {
        self.beginTracking()
      }
      guard !self.model.pinned, !self.model.isChoosing, !self.model.translating,
        !self.temporary, self.panel.isVisible
      else { return }
      self.hide()
    }
    setInteractionRate(fast: false)
    openPanel()
    #if !INTEGRATION
    InstalledUpdate.acknowledgeLaunch(CommandLine.arguments, current: Bundle.main.bundleURL)
    #endif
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

  func beginTracking() {
    guard canTrack, tracking == nil else {
      return
    }
    dropCommitted = false
    let highRate = Timer(timeInterval: 1.0 / 90, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.checkDrag() }
    }
    tracking = highRate
    RunLoop.main.add(highRate, forMode: .common)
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
    sensor.backgroundColor = .clear
    sensor.hidesOnDeactivate = false
    sensor.isReleasedWhenClosed = false
    let area = DropArea(model: model, sensor: true)
    if compact { area.installShakeBadge(size: frame.size) }
    area.onEnter = enter
    area.didDrop = { [weak self] in self?.dropCommitted = true }
    sensor.contentView = area
    sensor.setFrame(frame, display: true)
    sensor.orderFrontRegardless()
    if compact { bounce(sensor, from: 0.88) }
    return sensor

  }

  func trackShake(at point: NSPoint) {
    let now = ProcessInfo.processInfo.systemUptime
    if let target = shakePanel {
      if target.frame.contains(point) {
        lastInsideShake = now
      } else if now - lastInsideShake > 0.3 {
        target.orderOut(nil)
        shakePanel = nil
        shake = HorizontalShake()
      }
      return
    }
    guard !temporary, !(panel.isVisible && panel.frame.contains(point)),
      shake.record(point, at: now, sensitivity: model.sensitivity),
      let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }),
      !obscured(screen)
    else { return }
    let frame = ShakeTarget.frame(at: point, in: screen.frame)
    shakePanel = makeReceiver(frame, compact: true)
    lastInsideShake = now
  }

  func armSensors() {
    guard sensors.isEmpty else { return }
    for screen in NSScreen.screens where !obscured(screen) {
      let frame = TopDropTarget.strip(in: screen.frame)
      let sensor = makeReceiver(frame, compact: false) { [weak self] in
        guard let self, !self.dropCommitted else { return }
        self.reveal(on: screen)
      }
      sensors.append(sensor)
    }
  }

  func endTracking() {
    tracking?.invalidate()
    tracking = nil
    dragActive = false
    shake = HorizontalShake()
    var old = sensors
    if let shakePanel { old.append(shakePanel) }
    self.shakePanel = nil
    sensors.removeAll()
    guard !old.isEmpty else { return }
    // AppKit may dispatch performDragOperation *after* the button has gone up.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { old.forEach { $0.orderOut(nil) } }
  }

  func checkDrag() {
    guard canTrack else {
      if tracking != nil { endTracking() }
      return
    }
    if NSEvent.pressedMouseButtons & 1 == 0 {
      if tracking != nil {
        dragGeneration = NSPasteboard(name: .drag).changeCount
        endTracking()
      }
      if temporary && !dropCommitted { updateDrag(down: false, point: NSEvent.mouseLocation) }
      return
    }
    if tracking == nil { beginTracking() }
    guard !dropCommitted, !DragSource.Source.draggingOut else { return }
    if !dragActive {
      let generation = NSPasteboard(name: .drag).changeCount
      if generation != dragGeneration {
        dragGeneration = generation
        dragActive = true
        if model.automatic { armSensors() }
      }
    }
    if dragActive {
      let point = NSEvent.mouseLocation
      if model.automatic { updateDrag(down: true, point: point) }
      if model.shakeEnabled { trackShake(at: point) }
    }
  }

  func reveal(on screen: NSScreen) {
    shakePanel?.orderOut(nil)
    shakePanel = nil
    shake = HorizontalShake()
    mostRecentTrigger = Date()
    if panel.isVisible && panel.screen == screen { return }
    if obscured(screen) { return }
    if !temporary || panel.screen != screen {
      if !temporary { restoring = panel.isVisible }
      show(on: screen, forDrop: true)
    }
  }

  func updateDrag(down: Bool, point: NSPoint) {
    if down {
      if panel.isVisible && !temporary && panel.frame.contains(point) { return }
      if let screen = NSScreen.screens.first(where: { TopDropTarget.contains(point, in: $0.frame) }) {
        reveal(on: screen)
      } else if temporary && panel.frame.contains(point) {
        mostRecentTrigger = Date()
      }
    }
    if temporary && !dropCommitted
      && Date().timeIntervalSince(mostRecentTrigger) > (down ? 0.55 : 0.32)
    {
      if restoring { show(on: panel.screen) } else { hide() }
    }
  }

  func show(on screen: NSScreen? = nil, forDrop: Bool = false, peek: Bool = false) {
    guard
      let display = screen ?? NSScreen.screens.first(where: {
        $0.frame.contains(NSEvent.mouseLocation)
      }) ?? NSScreen.main
    else { return }
    if forDrop { model.showingLive = false }
    else if !panel.isVisible && model.badgeShowsLive && (!recentShelf || model.showsClock) && !model.capture.selecting {
      model.showingLive = true
    }
    if !peek { clips.dismiss() }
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
    let frame = TopDropTarget.panel(
      in: display.frame, visible: display.visibleFrame,
      safeTop: display.safeAreaInsets.top, dragging: forDrop)
    panel.setFrame(frame, display: true)
    if forDrop || peek {
      panel.orderFrontRegardless()
    } else {
      NSApp.activate(ignoringOtherApps: true)
      panel.makeKeyAndOrderFront(nil)
    }
    setInteractionRate(fast: true)
    if opening { bounce(panel, from: 0.92) }
  }
  func hide() {
    if model.fileSearch != nil { model.fileSearch = nil }
    foldResultAt = nil
    foldAfterDrop = false
    peeking = false
    quickLook.close()
    hoverSince = nil
    model.hover = false
    model.showingLive = false
    temporary = false
    panel.orderOut(nil)
    screenEvents.drain()
    if recentShelf && !model.capture.selecting && !model.busy {
      if !model.files.isEmpty || !model.draft.isEmpty { revealBriefly() }
      recentShelf = false
    }
    refreshBadge()
  }

  func applicationDidChangeScreenParameters(_ notification: Notification) {
    if panel?.isVisible == true && !temporary {
      show(on: panel.screen, peek: peeking)
    } else {
      refreshBadge()
    }
  }

  @objc func toggle() {
    if NSApp.currentEvent?.type == .rightMouseUp {
      let menu = NSMenu()
      for (title, action) in [
        ("打开Islet", #selector(openPanel)), ("剪贴板历史", #selector(openClips)),
        ("截图上岛", #selector(takeScreenshot)), ("选择文件…", #selector(pickFiles)),
        ("设置…", #selector(settings)), ("退出", #selector(quit)),
      ] {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
      }
      status.menu = menu
      status.button?.performClick(nil)
      status.menu = nil
    } else if panel.isVisible {
      hide()
    } else {
      openPanel()
    }
  }

  @objc func takeScreenshot() {
    guard !model.isChoosing, !model.busy, !model.sharing, !model.translating else { return }
    clips.dismiss()
    quickLook.close()
    guard model.archiveScreen == nil else {
      show()
      model.showingLive = false
      model.error = "请先返回暂存，再按 ⌃⌥S 截图。"
      return
    }
    model.capture.start(model)
  }
  @objc func openClips() { model.openHistory() }
  @objc func settings() { model.openSettings() }
  // Normal launches and manual opens start on Live. Content-specific actions
  // use show() directly so imports, drops and results keep their destination.
  @objc func openPanel() {
    if !panel.isVisible && model.archiveScreen == nil && !model.capture.selecting {
      model.showingLive = true
    }
    show()
  }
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
    openPanel()
    return true
  }
  private var updateBlocker: String? {
    if model.busy || model.renaming || model.sharing || model.isChoosing || model.translating
      || model.capture.selecting || model.organizer.working || model.live.active || model.pomodoro.active {
      return "Islet正忙，请结束当前操作或计时后再更新。"
    }
    if !model.restoreShelf && (!model.entries.isEmpty || !model.draft.isEmpty) {
      return "暂存恢复已关闭。请先保存草稿和暂存项目，或开启暂存恢复。"
    }
    return nil
  }

  private func downloadAndInstall(version: String, url: URL) async -> String {
    if let issue = updateBlocker { return issue }
    guard !checkingInstall else { return "已在下载更新。" }
    checkingInstall = true
    defer { checkingInstall = false }
    do {
      let staged = try await InstalledUpdate.prepare(version: version, releaseURL: url,
                                                      current: Bundle.main.bundleURL)
      if let issue = updateBlocker { staged.discard(); return issue }
      pendingUpdate = staged
      updateFailure = nil
      NSApp.terminate(nil)
      // terminate() returns only when AppKit did not end the process.
      return updateFailure ?? "更新重启已取消。"
    } catch {
      return "更新未完成：\(error.localizedDescription)"
    }
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if let update = pendingUpdate {
      pendingUpdate = nil
      if let issue = updateBlocker {
        updateFailure = issue
      } else if !recovery.stop(keepObserving: true) {
        updateFailure = "暂存未能保存，已取消更新。原版本仍在运行。"
      } else {
        do {
          try update.startHelper()
          return .terminateNow
        } catch {
          updateFailure = "无法启动更新程序，原版本仍在运行。"
        }
      }
      update.discard()
      return .terminateCancel
    }
    // The worker may have already moved a file while the shelf still has its old path.
    guard !model.renaming else { return .terminateCancel }
    while !recovery.stop() {
      let saving = model.restoreShelf && (!model.entries.isEmpty || !model.draft.isEmpty)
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
    screenEvents.stop()
    clips.stop()
    hotkey.stop()
    captureHotkey.stop()
    model.capture.stop()
    quickLook.close()
    model.discardClipboardFiles()
  }
}
