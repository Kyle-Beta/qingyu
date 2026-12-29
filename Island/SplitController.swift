import SwiftUI
import ApplicationServices
import Carbon.HIToolbox

/// Start only on a fresh Option press. Releasing another modifier during a
/// shortcut, or releasing just one of two Option keys, cannot start a wheel.
struct SplitOptionTrigger {
  enum Action { case arm, cancel, release, none }
  private var down = false

  mutating func update(code: Int64, flags: CGEventFlags, visible: Bool) -> Action {
    let wasDown = down
    down = flags.contains(.maskAlternate)
    guard down else { return wasDown ? .release : .none }
    if !flags.intersection([.maskCommand, .maskControl, .maskSecondaryFn]).isEmpty ||
        (!visible && flags.contains(.maskShift)) { return .cancel }
    guard !wasDown, code == kVK_Option || code == kVK_RightOption else { return .none }
    return .arm
  }
}

struct SplitDragGesture {
  enum Step { case wait, preview, commit, cancel }
  let grab: CGPoint
  let requiresShift: Bool
  private var moved = false

  init(grab: CGPoint, requiresShift: Bool) {
    self.grab = grab
    self.requiresShift = requiresShift
  }

  func hitsTitleBar(_ frame: CGRect) -> Bool {
    frame.contains(grab) && frame.maxY - grab.y <= 60
  }

  mutating func step(_ type: NSEvent.EventType, shift: Bool) -> Step {
    guard !requiresShift || shift else { return .cancel }
    switch type {
    case .leftMouseDragged: moved = true; return .preview
    case .leftMouseUp: return moved ? .commit : .cancel
    default: return .wait
    }
  }
}

private final class SplitPanel: NSPanel {
  weak var owner: SplitController?
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown || event.type == .keyUp, owner?.key(event) == true { return }
    super.sendEvent(event)
  }
  override func cancelOperation(_ sender: Any?) { owner?.dismiss() }
}

@MainActor
final class SplitController: NSObject, ObservableObject, NSWindowDelegate {
  unowned let desktop: Desktop
  private var panel: SplitPanel?
  private var ringState: SplitRingState?
  private var preview: SplitPreview?
  private weak var exitingRing: SplitPanel?
  private weak var exitingPreview: SplitPreview?
  private var animateFeedback: Bool {
    desktop.model.motion && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
  }
  private var previous: NSRunningApplication?
  private var activation: NSObjectProtocol?
  private var target: LayoutTarget?
  private var bounds = CGRect.zero
  private var startFrame = CGRect.zero
  private var saved: [(target: LayoutTarget, frame: CGRect)] = []
  private var placing = false
  private var holdTimer: Timer?
  private var inputTap: CFMachPort?
  private var optionTap: CFMachPort?
  enum Trigger { case option, shortcut }
  private var trigger: Trigger?
  private var optionHeld: Bool { trigger == .option }
  private var optionTrigger = SplitOptionTrigger()
  private var optionDelay: Timer?
  private var heldArrows = Set<UInt16>()
  private var keyPointer: CGPoint?
  private var lastPlacement: (target: LayoutTarget, frame: CGRect, layout: WindowLayout)?
  private var dragLayout: WindowLayout?
  private var dragScreen: NSScreen?
  private var anchor = CGPoint.zero
  private var holdStart: TimeInterval = 0
  private var movedDuringHold = false
  private var dragQuery: Task<Void, Never>?
  private var drag: (gesture: SplitDragGesture, app: NSRunningApplication, id: CGWindowID, start: Task<CGRect?, Never>)?
  private var shiftStart: (id: CGWindowID, pid: pid_t, frame: CGRect, time: TimeInterval)?
  @Published private(set) var selection: WindowLayout?
  var appName: String { target?.appName ?? "" }
  var canRestore: Bool { original != nil }
  private var original: CGRect? {
    guard let target else { return nil }
    return saved.first(where: { $0.target.matches(target) })?.frame
  }
  private var gap: CGFloat { CGFloat(desktop.model.profile.splitGap) }

  init(_ desktop: Desktop) { self.desktop = desktop }

  func start() {
    guard activation == nil else { return }
    let workspace = NSWorkspace.shared
    track(workspace.frontmostApplication)
    activation = workspace.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] note in
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      MainActor.assumeIsolated {
        guard let self else { return }
        self.track(app)
        // Leaving System Settings can activate another app before Islet.
        self.watchOption(self.desktop.model.profile.splitWithOption)
      }
    }
  }

  private func track(_ app: NSRunningApplication?) {
    guard let app, app != .current, app.activationPolicy == .regular else { return }
    if trigger != nil, case .external(_, let owner) = target, owner != app { dismiss() }
    previous = app
  }

  func stop() {
    watchOption(false)
    dismiss()
    exitingRing?.orderOut(nil)
    exitingPreview?.orderOut(nil)
    shiftStart = nil
    if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
    activation = nil
    saved.removeAll()
    lastPlacement = nil
  }

  private func focused() -> LayoutTarget? {
    let front = NSWorkspace.shared.frontmostApplication
    if front == .current {
      if let w = NSApp.mainWindow, !(w is NSPanel), w.isVisible, w.styleMask.contains(.resizable) {
        return .local(w)
      }
      return previous.flatMap(LayoutTarget.focused)
    }
    return front.flatMap(LayoutTarget.focused)
  }

  private var available: Bool {
    let model = desktop.model
    return !placing && !model.capture.selecting && !model.capture.pictures.annotating
      && !model.isChoosing && !model.sharing && model.recording == nil
  }

  private var loopRunning: Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: "com.MrKai77.Loop").isEmpty
  }

  // The persistent listener sees modifier transitions only. Keyboard and
  // mouse events are monitored transiently during a potential gesture.
  func watchOption(_ enabled: Bool) {
    let wanted = enabled && AXIsProcessTrusted()
    if wanted, let optionTap, CFMachPortIsValid(optionTap), CGEvent.tapIsEnabled(tap: optionTap) { return }
    if !wanted, optionTap == nil { return }
    if let optionTap { CFMachPortInvalidate(optionTap) }
    optionTap = nil
    cancelOption()
    optionTrigger = SplitOptionTrigger()
    guard wanted, let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
      eventsOfInterest: 1 << CGEventType.flagsChanged.rawValue, callback: { _, type, event, context in
        guard let context else { return Unmanaged.passUnretained(event) }
        let owner = Unmanaged<SplitController>.fromOpaque(context).takeUnretainedValue()
        MainActor.assumeIsolated {
          if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            owner.cancelOption()
            owner.optionTrigger = SplitOptionTrigger()
            if let tap = owner.optionTap { CGEvent.tapEnable(tap: tap, enable: true) }
          } else {
            owner.optionChanged(event)
          }
        }
        return Unmanaged.passUnretained(event)
      }, userInfo: Unmanaged.passUnretained(self).toOpaque()
    ) else { return }
    optionTap = tap
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
  }

  private func cancelOption() {
    if optionHeld { dismiss() }
    else if optionDelay != nil { endHold() }
  }

  func cancelTrigger() {
    if trigger != nil { dismiss() }
    else if optionDelay != nil { endHold() }
  }

  private func optionChanged(_ event: CGEvent) {
    let code = event.getIntegerValueField(.keyboardEventKeycode)
    switch optionTrigger.update(code: code, flags: event.flags, visible: optionHeld) {
    case .none: return
    case .cancel: cancelOption()
    case .release:
      if optionHeld { release(option: true) }
      else { cancelOption() }
    case .arm:
      guard desktop.model.profile.splitWithOption, available, panel == nil, drag == nil,
            NSEvent.pressedMouseButtons == 0, AXIsProcessTrusted() else { return }
      let origin = NSEvent.mouseLocation
      let app = NSWorkspace.shared.frontmostApplication
      monitorHold()
      guard inputTap != nil else { return }
      // Pass short Option combinations (word navigation, accents, etc.)
      // through to the foreground app. Retain the initial pointer position.
      let timer = Timer(timeInterval: 0.22, repeats: false) { [weak self] timer in
        let identity = ObjectIdentifier(timer)
        MainActor.assumeIsolated {
          guard let self, self.optionDelay.map(ObjectIdentifier.init) == identity else { return }
          self.optionDelay = nil
          if app == NSWorkspace.shared.frontmostApplication {
            self.show(holding: .option, at: origin)
          }
          if !self.optionHeld { self.endHold() }
        }
      }
      optionDelay = timer
      RunLoop.main.add(timer, forMode: .common)
    }
  }

  func show(_ action: WindowLayout? = nil, holding held: Trigger? = nil,
            localWindow: NSWindow? = nil, at origin: CGPoint? = nil) {
    guard available, panel == nil else { return }
    if held != .option { dismiss() }
    // Resolving another application's AX window can take longer than a flick.
    // The reference point is the cursor at key-down, before that lookup.
    anchor = origin ?? NSEvent.mouseLocation
    holdStart = ProcessInfo.processInfo.systemUptime
    let window = localWindow.map(LayoutTarget.local) ?? focused()
    if held == .option && window == nil { return }
    if desktop.commands.window != nil { desktop.commands.close() }
    if desktop.panel.isVisible && !desktop.model.pinned { desktop.hide() }
    desktop.clips.dismiss()
    guard let window, let frame = window.frame else {
      if !AXIsProcessTrusted() { desktop.preferences.show(pane: .split) }
      else { showMessage("请先选中普通窗口，并退出全屏模式") }
      return
    }
    // The largest visible intersection wins for a window spanning displays.
    func area(_ screen: NSScreen) -> CGFloat {
      let part = frame.intersection(screen.frame)
      return part.isNull ? 0 : part.width * part.height
    }
    guard let display = NSScreen.screens.max(by: { area($0) < area($1) }), area(display) > 0 else {
      showMessage("当前桌面没有可调整的窗口")
      return
    }
    target = window
    bounds = display.visibleFrame
    startFrame = frame
    if let action { commit(action); return }

    let visible = WindowLayout.display(at: anchor, in: NSScreen.screens, frame: \.frame)?.visibleFrame ?? bounds
    if held != nil { bounds = visible }
    // Clamping only the ring would change the gesture's origin under the pointer.
    // At a screen edge use the fully visible, clickable layout instead.
    let useRing = held != nil && WindowLayout.ringFits(at: anchor, in: visible)
    // Only the ring needs pointer sampling. Both presentations support
    // keyboard cycling and commit on trigger release.
    trigger = held
    let size = useRing ? CGSize(width: 180, height: 180) : CGSize(width: 248, height: 294)
    let origin = CGPoint(x: anchor.x - size.width/2, y: anchor.y - size.height/2)
    let w = SplitPanel(contentRect: CGRect(origin: origin, size: size).integral,
                       styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    w.owner = self
    w.title = "窗口分屏"
    w.delegate = self
    w.level = .popUpMenu
    w.hidesOnDeactivate = false
    w.isOpaque = false
    w.backgroundColor = .clear
    w.isReleasedWhenClosed = false
    w.hasShadow = !useRing
    w.ignoresMouseEvents = useRing
    w.animationBehavior = .none
    w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
    exitingRing?.orderOut(nil)
    panel = w
    if held != nil && localWindow == nil { monitorHold() }
    if useRing {
      let state = SplitRingState()
      ringState = state
      let ring = NSHostingView(rootView: SplitRing(state: state, animated: animateFeedback))
      ring.sizingOptions = []
      w.contentView = ring
      let timer = Timer(timeInterval: 1/60, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.sampleDirection() }
      }
      holdTimer = timer
      RunLoop.main.add(timer, forMode: .common)
      if inputTap == nil { w.makeKeyAndOrderFront(nil) }
      else { w.orderFrontRegardless() }
    } else {
      showButtons()
    }
  }

  private func showButtons() {
    guard let w = panel else { return }
    ringState = nil
    let visible = WindowLayout.display(at: anchor, in: NSScreen.screens, frame: \.frame)?.visibleFrame ?? bounds
    let frame = WindowLayout.buttonFrame(at: anchor, in: visible)
    let size = frame.size
    w.setFrame(frame, display: false)
    w.ignoresMouseEvents = false
    w.hasShadow = true
    let base = NSView(frame: CGRect(origin: .zero, size: size))
    base.addGlass(radius: 25)
    let host = NSHostingView(rootView: SplitWheel(controller: self).isletButtonTheme())
    host.sizingOptions = []
    host.frame = base.bounds
    base.addSubview(host)
    w.contentView = base
    w.makeKeyAndOrderFront(nil)
  }

  // While a trigger is down, take only layout keys. Keep focus on the target app.
  private func monitorHold() {
    guard inputTap == nil else { return }
    let mask = [CGEventType.keyDown, .keyUp, .leftMouseDown, .leftMouseUp,
                .rightMouseDown, .otherMouseDown, .scrollWheel].reduce(CGEventMask(0)) {
      $0 | (1 << $1.rawValue)
    }
    guard AXIsProcessTrusted(), let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
      eventsOfInterest: mask, callback: { _, type, event, context in
        guard let context else { return Unmanaged.passUnretained(event) }
        let controller = Unmanaged<SplitController>.fromOpaque(context).takeUnretainedValue()
        let handled = MainActor.assumeIsolated {
          controller.handleHeldInput(type, event)
        }
        return handled ? nil : Unmanaged.passUnretained(event)
      }, userInfo: Unmanaged.passUnretained(self).toOpaque()
    ) else { return }
    inputTap = tap
    let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
  }

  private var cyclingClick = false
  private func handleHeldInput(_ type: CGEventType, _ event: CGEvent) -> Bool {
    if optionDelay != nil {
      // Any competing input takes precedence, including an Option-click.
      cancelOption()
      return false
    }
    guard trigger != nil else { return false }
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
      dismiss()
      return false
    case .rightMouseDown, .otherMouseDown, .scrollWheel:
      cancelOption()
      return false
    case .leftMouseDown:
      if ringState == nil { return false }  // Let the edge panel's buttons handle clicks.
      guard let current = selection, [.left, .right, .top, .bottom].contains(current.directionOnRing)
      else { dismiss(); return false }
      cyclingClick = true
      keyPointer = NSEvent.mouseLocation
      select(current.cycling(after: current, reverse: event.flags.contains(.maskShift)))
      return true
    case .leftMouseUp:
      defer { cyclingClick = false }
      return cyclingClick
    case .keyDown, .keyUp:
      guard let keyEvent = NSEvent(cgEvent: event) else { return false }
      if optionHeld && !event.flags.intersection([.maskCommand, .maskControl]).isEmpty {
        cancelOption()
        return false
      }
      if !optionHeld && keyEvent.keyCode == desktop.model.profile.shortcuts.extra[.split]?.code {
        // Let Carbon see the trigger's release, including a re-bound shortcut.
        return false
      }
      let handled = key(keyEvent)
      if !handled && type == .keyDown { cancelOption() }
      return handled
    default: return false
    }
  }

  private func endHold() {
    optionDelay?.invalidate()
    optionDelay = nil
    if let inputTap { CFMachPortInvalidate(inputTap) }
    inputTap = nil
    holdTimer?.invalidate()
    holdTimer = nil
    trigger = nil
    keyPointer = nil
    heldArrows.removeAll()
    cyclingClick = false
  }

  func windowDidResignKey(_ notification: Notification) {
    if let w = notification.object as? NSWindow, w === panel { dismiss() }
  }

  func dismiss() {
    endHold()
    movedDuringHold = false
    dragLayout = nil
    dragScreen = nil
    dragQuery?.cancel()
    dragQuery = nil
    drag?.start.cancel()
    drag = nil
    if let w = panel {
      w.delegate = nil
      w.owner = nil
      if let ringState, animateFeedback, !w.isKeyWindow {
        exitingRing = w
        ringState.closing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + SplitRingState.exitDuration) {
          w.orderOut(nil)
          w.contentView = nil
        }
      } else {
        w.orderOut(nil)
        w.contentView = nil
      }
    }
    panel = nil
    ringState = nil
    hidePreview()
    target = nil
    selection = nil
  }

  private func sampleDirection() {
    let p = NSEvent.mouseLocation
    if let keyPointer, !WindowLayout.pointerTakesOver(from: keyPointer, at: p, anchor: anchor) { return }
    keyPointer = nil
    let layout = WindowLayout.direction(CGPoint(x: p.x - anchor.x, y: p.y - anchor.y))
    if layout != nil { movedDuringHold = true }
    if layout == selection?.directionOnRing { return }
    select(layout)
  }

  func release(option: Bool = false) {
    guard trigger != nil, option == optionHeld else { return }
    // An edge button under the pointer is only a preview. Keep it highlighted
    // for a subsequent click unless a keyboard selection owns the hold.
    if ringState == nil && keyPointer == nil {
      endHold()
      return
    }
    if ringState != nil { sampleDirection() }
    let tap = !optionHeld && WindowLayout.isTap(
      elapsed: ProcessInfo.processInfo.systemUptime - holdStart, moved: movedDuringHold)
    endHold()
    if let selection { commit(selection) }
    else if ringState != nil {
      if tap { showButtons() } else { dismiss() }
    }
  }

  func hover(_ action: WindowLayout, inside: Bool) {
    guard panel != nil, ringState == nil, keyPointer == nil else { return }
    if inside { select(action) } else if selection == action { select(nil) }
  }

  func key(_ event: NSEvent) -> Bool {
    if trigger == nil && !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
      return false
    }
    let code = event.keyCode
    if event.type == .keyUp { return heldArrows.remove(code) != nil }
    if code == 53 { dismiss(); return true }
    let holding = trigger != nil
    let action: WindowLayout
    if let direction = WindowLayout.arrow(code, held: heldArrows) {
      if holding { heldArrows.insert(code) }
      let previous = lastPlacement.flatMap { record -> WindowLayout? in
        guard let target, target.matches(record.target), startFrame == record.frame else { return nil }
        return record.layout
      }
      let current = ringState != nil || keyPointer != nil ? selection : nil
      action = holding ? direction.cycling(after: current ?? previous,
                                            reverse: event.modifierFlags.contains(.shift)) : direction
    } else {
      switch code {
      case 36, 76: action = .center
      case 49: action = .maximize
      case 0: action = .left
      case 2: action = .right
      case 13: action = .top
      case 7: action = .bottom
      case 12: action = .topLeft
      case 14: action = .topRight
      case 6: action = .bottomLeft
      case 8: action = .bottomRight
      case 1: action = .maximize
      case 46: action = .center
      case 15: action = .restore
      default: return false
      }
    }
    guard !event.isARepeat else { return true }
    if holding {
      keyPointer = NSEvent.mouseLocation
      movedDuringHold = true
      select(action)
    } else { commit(action) }
    return true
  }

  private func select(_ layout: WindowLayout?) {
    guard layout != selection else { return }
    selection = layout
    ringState?.selection = layout
    if layout != nil && holdTimer != nil {
      NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
    guard let layout,
      let rect = layout.frame(in: bounds, current: startFrame, original: original, gap: gap)
    else {
      if ringState != nil { preview?.retract(animated: animateFeedback) }
      else { hidePreview() }
      return
    }
    showPreview(rect, in: bounds)
  }

  func commit(_ action: WindowLayout) {
    guard let window = target, let frame = window.frame else { dismiss(); return }
    guard let rect = action.frame(in: bounds, current: frame, original: original, gap: gap) else {
      showMessage("这个窗口还没有可还原的位置")
      return
    }
    dismiss()
    place(window, at: rect, current: frame, before: frame, action: action)
  }

  private func place(_ window: LayoutTarget, at rect: CGRect,
                     current: CGRect, before: CGRect, action: WindowLayout) {
    guard current.size == rect.size || window.resizable else {
      showMessage("这个窗口不支持调整大小")
      return
    }
    guard NSScreen.screens.contains(where: { $0.visibleFrame.intersects(rect) }) else {
      showMessage("原来的显示器已断开")
      return
    }
    placing = true
    Task { [weak self] in
      let result = await window.apply(rect, from: current)
      guard let self else { return }
      placing = false
      guard let result, result != current || result == rect else {
        showMessage("无法调整这个窗口")
        return
      }
      lastPlacement = (window, result, action)
      let first = saved.first { $0.target.matches(window) }?.frame ?? before
      saved.removeAll { $0.target.matches(window) }
      if first != result {
        saved.insert((window, first), at: 0)
        if saved.count > 40 { saved.removeLast() }
      }
      if result != rect { showMessage("窗口受应用尺寸或位置限制") }
    }
  }

  // Use the location at event creation. With a fast drag the live pointer can
  // already be outside the window when AppKit delivers the first mouse down.
  static func location(of event: NSEvent) -> CGPoint {
    if let p = event.cgEvent?.location, let primary = NSScreen.screens.first {
      return CGPoint(x: p.x, y: primary.frame.maxY - p.y)
    }
    return event.locationInWindow
  }

  // AX can take longer to answer the first query than the entire drag. Keep
  // only the geometry of the title bar under the pointer at Shift-down.
  private func prepareDrag(_ event: NSEvent) {
    shiftStart = nil
    guard panel == nil, available, desktop.model.profile.edgeSnap,
          event.modifierFlags.intersection(Shortcut.mask) == .shift,
          let front = NSWorkspace.shared.frontmostApplication,
          front != .current, let primary = NSScreen.screens.first else { return }
    let p = Self.location(of: event)
    let pid = front.processIdentifier
    guard let id = CGWindowID(exactly: NSWindow.windowNumber(at: p, belowWindowWithWindowNumber: 0)), id != 0,
          let frame = LayoutTarget.bounds(of: id, pid: pid, primaryHeight: primary.frame.maxY),
          SplitDragGesture(grab: p, requiresShift: true).hitsTitleBar(frame) else { return }
    shiftStart = (id, pid, frame, event.timestamp)
  }

  func cancelDrag() {
    shiftStart = nil
    if drag != nil || dragQuery != nil { dismiss() }
  }

  func beginDrag(_ event: NSEvent) {
    if drag != nil || dragQuery != nil { dismiss() }
    defer { shiftStart = nil }
    let modifiers = event.modifierFlags.intersection(Shortcut.mask)
    let shift = modifiers == .shift
    guard panel == nil, shift || (modifiers.isEmpty && desktop.model.profile.snapWithoutShift),
          desktop.model.profile.edgeSnap, available,
          let app = NSWorkspace.shared.frontmostApplication, app != .current,
          let height = NSScreen.screens.first?.frame.maxY else { return }
    let p = Self.location(of: event)
    let number = event.cgEvent?.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent) ?? 0
    let window = number > 0 ? Int(number) : NSWindow.windowNumber(at: p, belowWindowWithWindowNumber: 0)
    guard let id = CGWindowID(exactly: window), id != 0 else { return }
    let gesture = SplitDragGesture(grab: p, requiresShift: shift)
    let pid = app.processIdentifier
    // Snapshot only the pressed window before the native drag can move it.
    // Defer all AX calls until a real drag reaches a snap zone.
    let start = Task.detached(priority: .userInitiated) { [shiftStart, time = event.timestamp] () -> CGRect? in
      guard !Task.isCancelled, let frame = LayoutTarget.bounds(of: id, pid: pid, primaryHeight: height) else { return nil }
      if shift, let cached = shiftStart, cached.pid == pid, cached.id == id,
         (0...1.5).contains(time - cached.time), cached.frame.size == frame.size,
         gesture.hitsTitleBar(cached.frame) { return cached.frame }
      return gesture.hitsTitleBar(frame) ? frame : nil
    }
    drag = (gesture, app, id, start)
  }

  func trackDrag(_ event: NSEvent) {
    guard let step = drag?.gesture.step(event.type, shift: event.modifierFlags.contains(.shift)),
          let drag else {
      if event.type == .flagsChanged && (event.keyCode == 56 || event.keyCode == 60) {
        prepareDrag(event)
      }
      return
    }
    guard step != .wait else { return }
    if step == .cancel, dragScreen == nil {
      // A click has no preview or layout state to tear down.
      drag.start.cancel()
      self.drag = nil
      return
    }
    let app = drag.app
    guard step != .cancel, available, app.isActive, desktop.model.profile.edgeSnap else {
      dismiss()
      return
    }
    let p = Self.location(of: event)
    let end = step == .commit
    let display = WindowLayout.display(at: p, in: NSScreen.screens, frame: \.frame)
    if display != dragScreen { dragLayout = nil; dragScreen = display }
    guard let screen = display, let height = NSScreen.screens.first?.frame.maxY,
          let action = WindowLayout.edge(at: p, in: screen.frame, threshold: drag.gesture.requiresShift ? 17 : 2,
                                         topThreshold: (screen.frame.maxY - screen.visibleFrame.maxY) / 2,
                                         previous: dragLayout)
    else {
      dragLayout = nil
      dragQuery?.cancel()
      dragQuery = nil
      hidePreview()
      if end { dismiss() }
      return
    }
    if !end, action == dragLayout, dragQuery != nil || preview != nil { return }
    dragLayout = action
    dragQuery?.cancel()
    if end { dismiss() }
    dragQuery = Task { [weak self] in
      defer { if !Task.isCancelled { self?.dragQuery = nil } }
      guard let start = await drag.start.value, !Task.isCancelled,
            drag.gesture.requiresShift || self?.loopRunning == false else { return }
      // Let a native title-bar drag settle before the final recheck.
      if end { try? await Task.sleep(for: .milliseconds(55)) }
      guard !Task.isCancelled, app.isActive,
            let (element, now) = await LayoutTarget.dragWindow(drag.id, pid: app.processIdentifier, primaryHeight: height),
            !Task.isCancelled, let self, self.available, app.isActive, self.desktop.model.profile.edgeSnap,
            WindowLayout.isWindowMove(from: start, to: now, grab: drag.gesture.grab, pointer: p),
            let rect = action.frame(in: screen.visibleFrame, current: start, original: nil, gap: self.gap)
      else {
        if !Task.isCancelled { self?.hidePreview() }
        return
      }
      if end {
        self.place(.external(element, app), at: rect, current: now, before: start, action: action)
      } else {
        self.showPreview(rect, in: screen.visibleFrame)
      }
    }
  }

  private func showPreview(_ rect: CGRect, in screen: CGRect) {
    exitingPreview?.orderOut(nil)
    let w = preview ?? SplitPreview(in: screen)
    preview = w
    w.show(rect, animated: animateFeedback)
  }

  private func hidePreview() {
    guard let preview else { return }
    self.preview = nil
    exitingPreview = preview
    preview.hide(animated: animateFeedback)
  }

  private func showMessage(_ message: String) {
    dismiss()
    guard let screen = NSScreen.main else { return }
    let host = NSHostingView(rootView: Text(message).padding(.horizontal, 18).padding(.vertical, 12)
      .background(.regularMaterial, in: Capsule()).fixedSize())
    let size = host.fittingSize
    let rect = CGRect(x: screen.visibleFrame.midX - size.width/2, y: screen.visibleFrame.minY + 60,
                      width: size.width, height: size.height)
    let w = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    w.contentView = host
    w.hidesOnDeactivate = false
    w.ignoresMouseEvents = true
    w.level = .floating
    w.backgroundColor = .clear
    w.isOpaque = false
    w.orderFrontRegardless()
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { w.orderOut(nil) }
  }
}
