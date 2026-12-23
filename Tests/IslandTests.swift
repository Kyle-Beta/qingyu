import CryptoKit
import SwiftUI
import Vision

@main @MainActor
struct IslandTests {
  static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    // Match the menu-bar app's real AppKit event loop. Closing a native options
    // window inside an async CLI main can otherwise silently end the process.
    Task { @MainActor in
      do {
        try await run()
        print("PASS · all integration tests completed")
        exit(0)
      } catch {
        print("FAIL · integration: \(error)")
        exit(1)
      }
    }
    app.run()
    fatalError("AppKit event loop stopped before integration tests completed")
  }
  static func run() async throws {
    let app = NSApplication.shared
    let desktop = Desktop()
    desktop.applicationWillFinishLaunching(
      Notification(name: NSApplication.willFinishLaunchingNotification))
    let model = desktop.model
    // The fixtures below call receive(_:) directly. A real job or approval
    // from another app must not add rows to this test's isolated queue.
    DistributedNotificationCenter.default().removeObserver(
      model.live, name: IslandLive.event, object: nil)
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let panel = desktop.panel!
    let view = panel.contentView!
    let output =
      CommandLine.arguments.count > 1 ? URL(fileURLWithPath: CommandLine.arguments[1]) : scratch
    func snap(_ name: String, from source: NSView? = nil) async throws {
      try await Task.sleep(nanoseconds: 180_000_000)
      let capture = source ?? view
      capture.layoutSubtreeIfNeeded()
      capture.displayIfNeeded()
      let bitmap = capture.bitmapImageRepForCachingDisplay(in: capture.bounds)!
      capture.cacheDisplay(in: capture.bounds, to: bitmap)
      try bitmap.representation(using: .png, properties: [:])!.write(
        to: output.appendingPathComponent(name + ".png"))
    }
    do {
      let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
      let region = RecordingRegionPicker.selection(from: CGPoint(x: 295, y: 160),
        to: CGPoint(x: 30, y: 20), in: bounds)
      precondition(region == CGRect(x: 30, y: 20, width: 265, height: 140))
      let clipped = RecordingRegionPicker.selection(from: CGPoint(x: 1200, y: 800),
        to: CGPoint(x: 1600, y: 1100), in: bounds)
      precondition(clipped == CGRect(x: 1200, y: 800, width: 240, height: 100))
      precondition(RecordingRegionPicker.selection(from: .zero, to: CGPoint(x: 8, y: 50), in: bounds) == nil)
      print("PASS · region recording reverse drag, screen bounds and small selection rejection")
      let size = ScreenRecorder.dimensions(CGSize(width: 6016, height: 3384))
      precondition(size.width == 4096 && size.height == 2304)
      let portrait = ScreenRecorder.dimensions(CGSize(width: 1081, height: 1921))
      precondition(portrait.width == 1080 && portrait.height == 1920)
      let outputFolder = scratch.appendingPathComponent("录屏输出 文件", isDirectory: true)
      let date = Date(timeIntervalSince1970: 1_798_000_000)
      let id = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!
      let recording = try ScreenRecorder.outputURL(in: outputFolder, date: date, id: id)
      precondition(recording.deletingLastPathComponent().path == outputFolder.path)
      precondition(recording.lastPathComponent.range(of: #"^录屏-\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}-[A-Z0-9-]{12}\.mp4$"#,
        options: .regularExpression) != nil)
      precondition(!FileManager.default.fileExists(atPath: recording.path))
      precondition(FileManager.default.isWritableFile(atPath: outputFolder.path))
      try Data().write(to: recording)
      precondition((try? ScreenRecorder.outputURL(in: outputFolder, date: date, id: id)) == nil)
      precondition((try? ScreenRecorder.outputURL(in: recording, date: date)) == nil)
      do {
        try await ScreenRecorder.validateRecording(recording)
        preconditionFailure("Empty MP4 must never be imported")
      } catch { }
      try Data("not a video".utf8).write(to: recording)
      do {
        try await ScreenRecorder.validateRecording(recording)
        preconditionFailure("Corrupt MP4 must never be imported")
      } catch { }
      print("PASS · recording output paths, collisions, invalid folders and corrupt MP4 rejection")
      // Exercise real menu entry and native recording controls, using a fixture
      // confirmation callback instead of capturing the user's displays/audio.
      desktop.openRecordingOptions()
      precondition(model.screenRecorder.phase == .configuring && model.isChoosing)
      func recordingPanel() -> NSPanel {
        NSApp.windows.compactMap { $0 as? NSPanel }.first { $0.title == "屏幕录制" && $0.isVisible }!
      }
      func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
      let native = recordingPanel()
      desktop.openRecordingOptions()
      precondition(recordingPanel() === native)
      let nativeControls = descendants(native.contentView!)
      precondition(nativeControls.compactMap { $0 as? NSSegmentedControl }.first?.segmentCount == 3)
      precondition(nativeControls.compactMap { $0 as? NSButton }.first { $0.title == "录制系统声音" }?.state == .off)
      nativeControls.compactMap { $0 as? NSButton }.first { $0.title == "取消" }!.performClick(nil)
      precondition(model.screenRecorder.phase == .idle && !model.isChoosing && !native.isVisible)
      for (index, mode) in ScreenRecorder.Mode.allCases.enumerated() {
        let optionsModel = Model()
        var choices = [RecordingOptionsPanel.Choice]()
        optionsModel.screenRecorder.configureFixture(optionsModel) { choices.append($0) }
        let options = recordingPanel()
        let controls = descendants(options.contentView!)
        let segmented = controls.compactMap { $0 as? NSSegmentedControl }.first!
        let audio = controls.compactMap { $0 as? NSButton }.first { $0.title == "录制系统声音" }!
        segmented.selectedSegment = index
        precondition(segmented.sendAction(segmented.action, to: segmented.target))
        audio.performClick(nil)
        precondition(choices.isEmpty && optionsModel.screenRecorder.phase == .configuring && optionsModel.isChoosing)
        let start = controls.compactMap { $0 as? NSButton }.first { $0.keyEquivalent == "\r" }!
        precondition(start.title == ["开始录屏", "选择区域", "选择窗口"][index])
        start.performClick(nil)
        precondition(choices == [.init(mode: mode, audio: true)])
        precondition(!options.isVisible && optionsModel.screenRecorder.phase == .idle && !optionsModel.isChoosing)
      }
      let canceledModel = Model()
      canceledModel.screenRecorder.configureFixture(canceledModel) { _ in preconditionFailure("Escape must not start capture") }
      let canceledPanel = recordingPanel()
      canceledPanel.cancelOperation(nil)
      precondition(canceledModel.screenRecorder.phase == .idle && !canceledModel.isChoosing && !canceledPanel.isVisible)
      canceledModel.screenRecorder.configureFixture(canceledModel) { _ in preconditionFailure("Close must not start capture") }
      let closedPanel = recordingPanel()
      closedPanel.performClose(nil)
      precondition(canceledModel.screenRecorder.phase == .idle && !canceledModel.isChoosing && !closedPanel.isVisible)
      print("PASS · one-click recording options: menu entry, default mute, three modes, confirmation only, Cancel, Esc and Close")
      let shelf = Model()
      shelf.isChoosing = true
      precondition(!ScreenRecorder.canImport(shelf))
      shelf.isChoosing = false
      let video = scratch.appendingPathComponent("录屏.mp4")
      try Data().write(to: video)
      shelf.showingLive = true
      ScreenRecorder.deliver(video, to: shelf)
      precondition(!shelf.showingLive && shelf.entries.last?.url == video)
      precondition(shelf.selectedID == shelf.entries.last?.id)
    }
    let area = view as! DropArea
    model.renaming = true
    precondition(desktop.applicationShouldTerminate(app) == .terminateCancel)
    precondition(model.organizer.processing())
    model.renaming = false
    let screen = NSScreen.main!
    do {
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      let history = ClipHistory(board: board)
      let state = ClipState(history)
      history.capacity = 100
      for i in 0..<105 {
        board.clearContents()
        board.setString(i == 104 ? "#11ff33" : "record-\(i)", forType: .string)
        history.poll()
      }
      precondition(history.items.count == 100)
      state.colorsOnly = true
      precondition(state.filtered.count == 1)
      state.colorsOnly = false
      let pins = history.items.prefix(2).map(\.id)
      pins.forEach { history.togglePin($0) }
      precondition(history.reorderPinned(pins[0], before: pins[1]))
      history.capacity = 50
      precondition(history.items.count == 50 && history.items.first?.id == pins[0])
      state.clean(Set(history.items.map(\.id)))
      precondition(history.items.count == 2)
      state.undoRemoval()
      precondition(history.items.count == 50)
      print("PASS · clip capacity, colors, pin sorting, protected cleanup and undo")
    }
    let suite = "Islet.tests." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "manualOnly")
    defaults.set(false, forKey: "motion")
    var profile = SettingsStore.load(defaults)
    precondition(!profile.automatic && !profile.motion)
    precondition(profile.shortcuts.extra[.pinCapture]?.title == "⇧⌘X")
    var customized = profile
    customized.shortcuts.extra[.pinCapture] = nil
    customized.shortcuts.panel = Shortcuts.pinKey
    customized.save(defaults)
    precondition(SettingsStore.load(defaults) == customized)
    var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(customized)) as! [String: Any]
    var keys = legacy["shortcuts"] as! [String: Any]
    keys.removeValue(forKey: "hasPinPreference")
    legacy["shortcuts"] = keys
    let migrated = try SettingsStore.decode(JSONSerialization.data(withJSONObject: legacy))
    precondition(migrated.shortcuts.panel == Shortcuts.pinKey && migrated.shortcuts.extra[.pinCapture] == nil)
    profile.size = .roomy
    profile.save(defaults)
    precondition(SettingsStore.load(defaults) == profile)
    profile.shortcuts.panel = profile.shortcuts.clipboard
    let invalid = try JSONEncoder().encode(profile)
    precondition((try? SettingsStore.decode(invalid)) == nil)
    precondition((try? SettingsStore.decode(Data("{}".utf8))) == nil)
    let button = NSRect(x: screen.visibleFrame.maxX - 42, y: screen.visibleFrame.maxY, width: 24, height: 22)
    desktop.lastScreen = screen
    desktop.menuAnchor = button
    desktop.show(on: screen)
    precondition(panel.frame == TopDropTarget.popup(button: button, visible: screen.visibleFrame, size: model.profile.size.size))
    desktop.dismissPopup()
    desktop.show(on: screen)
    try await Task.sleep(for: .milliseconds(230))
    precondition(panel.isVisible)
    desktop.dismissPopup()
    try await Task.sleep(for: .milliseconds(390))
    precondition(!panel.isVisible && desktop.menuAnchor == nil)
    print("PASS · profile migration, invalid import, popup reversal and dismissal")
    let top = NSPoint(x: screen.frame.midX, y: screen.frame.maxY - 3)
    // The foreground app can enter or leave full screen during this test run.
    // Check suppression when present, then exercise regular drag independently.
    let previousAvoidance = model.avoidFullScreen
    defer { model.avoidFullScreen = previousAvoidance }
    if desktop.obscured(screen) {
      desktop.updateDrag(down: true, point: top)
      precondition(!desktop.temporary)
      print("PASS · fullscreen foreground suppressed automatic opening")
    }
    model.avoidFullScreen = false
    desktop.updateDrag(down: true, point: top)
    precondition(desktop.temporary && panel.frame.contains(top))
    desktop.mostRecentTrigger = .distantPast
    desktop.updateDrag(down: false, point: top)
    precondition(!panel.isVisible)
    desktop.openPanel()
    precondition(model.showingLive)
    model.showingLive = false
    desktop.openPanel()
    precondition(!model.showingLive)
    desktop.hide()
    model.draft = "保留草稿"
    desktop.openPanel()
    precondition(model.showingLive && model.draft == "保留草稿")
    desktop.hide()
    desktop.show(on: screen, forDrop: true)
    precondition(!model.showingLive && model.draft == "保留草稿")
    desktop.hide()
    model.draft = ""
    print("PASS · manual opens default to Live, visible pages and shelf drops stay intact")
    let pb = NSPasteboard.withUniqueName()
    defer { pb.releaseGlobally() }
    let sample = "hello world - 你好"
    let field = NSSecureTextField()
    guard let passwordEditor = panel.fieldEditor(true, for: field) as? NSTextView else {
      fatalError("Missing archive password editor")
    }
    let draftEditor = NSTextView()
    pb.setString("synthetic test", forType: .string)
    precondition(panel.shouldPasteInEditor(passwordEditor, board: pb))
    precondition(!panel.shouldPasteInEditor(nil, board: pb))
    model.editing = true
    precondition(panel.shouldPasteInEditor(draftEditor, board: pb))
    pb.clearContents()
    precondition(panel.shouldPasteInEditor(passwordEditor, board: pb))
    precondition(!panel.shouldPasteInEditor(draftEditor, board: pb))
    model.editing = false
    precondition(model.draft.isEmpty)
    print("PASS · secure field, plain text and non-text paste routing")
    try await snap("welcome")
    let prefs = PreferencesState()
    let settingsView = NSHostingView(rootView: PreferencesView(model: model, state: prefs) {})
    settingsView.frame = NSRect(x: 0, y: 0, width: 752, height: 568)
    let settingsWindow = NSWindow(contentRect: settingsView.frame, styleMask: [.titled], backing: .buffered, defer: false)
    settingsWindow.contentView = settingsView
    for pane in [SettingsPane.general, .appearance, .shortcuts, .modes, .guide, .data] {
      prefs.pane = pane
      try await snap("settings-" + pane.rawValue, from: settingsView)
    }
    prefs.pane = .clipboard
    try await snap("privacy-settings", from: settingsView)
    prefs.pane = .web
    try await snap("web-settings", from: settingsView)
    prefs.pane = .organizer
    try await snap("organizer-settings", from: settingsView)
    precondition([nil, 0, -1744, -1743, -1].map(PermissionChecks.status) == ["Chrome 未运行", "已允许", "待授权", "未允许", "无法确认"])
    prefs.pane = .permissions
    try await snap("permissions", from: settingsView)
    model.showingLive = true
    let soundProbe = IslandLive()
    var sounds = 0
    soundProbe.playReminder = { sounds += 1 }
    soundProbe.receive(Notification(name: IslandLive.event, object: "ai|codex|resume"))
    precondition(sounds == 0)
    soundProbe.webAlerts.deliver("test", false, nil)
    precondition(sounds == 1)
    soundProbe.organizationNotice("test", failed: true)
    precondition(sounds == 1 && NSSound(named: "Glass") != nil)
    let alarm = Pomodoro()
    let reminder = IslandLive()
    var beeps = 0
    reminder.playReminder = { preconditionFailure("Unexpected ordinary reminder during timer alarm") }
    alarm.playBeep = { beeps += 1 }
    alarm.changed = { [weak alarm] in
      guard let alarm, alarm.state == .finished else { return }
      reminder.recordCompletion(alarm.label + "结束", timerFinished: true)
    }
    let start = Date()
    alarm.toggle(now: start)
    alarm.toggle(now: start.addingTimeInterval(1))
    precondition(beeps == 0)
    alarm.toggle(now: start)
    alarm.tick(start.addingTimeInterval(1500))
    alarm.tick(start.addingTimeInterval(1501))
    reminder.soundReminder()
    precondition(beeps == 1 && reminder.recent.count == 1)
    try await Task.sleep(for: .milliseconds(900))
    precondition(beeps == 3 && NSSound(named: "Tink") != nil)
    alarm.toggle(now: start)
    alarm.tick(start.addingTimeInterval(300))
    precondition(beeps == 4 && reminder.recent.first?.message == "休息结束")
    alarm.reset(resting: false)
    let live = model.live
    try await Task.sleep(for: .milliseconds(650))
    precondition(beeps == 4)
    print("PASS · three timer beeps, no extra reminder, reset cancels remaining beeps")
    try await snap("live")
    for n in 1...25 { live.recordCompletion("测试 \(n)") }
    precondition(live.recent.count == 20 && !live.active && live.recent.first?.message == "测试 25")
    live.removeHistory()
    live.recordCompletion("文件整理完成", date: Date().addingTimeInterval(-181))
    live.recordCompletion("网页导出完成", date: Date().addingTimeInterval(-61))
    model.operation = .compress
    model.progress = 0.68
    model.pomodoro.toggle()
    try await snap("dynamic")
    model.pomodoro.reset(resting: false)
    model.operation = nil
    model.progress = 0
    live.removeHistory()
    precondition(live.recent.isEmpty && !live.active)
    print("PASS · activity groups, progress, timestamps, bounded history and cleanup")
    let renameFiles = try checkFocusAndRename(in: scratch)
    model.showingLive = false
    model.add(renameFiles)
    model.renameFiles()
    try await Task.sleep(for: .milliseconds(550))
    let sheet = panel.attachedSheet!
    try await snap("rename", from: sheet.contentView!)
    panel.endSheet(sheet)
    try await Task.sleep(for: .milliseconds(350))
    model.clear()
    model.showingLive = true
    func ai(_ payload: String) {
      live.receive(Notification(name: IslandLive.event, object: "ai|" + payload))
    }
    ai("codex|approval")
    precondition(live.attention == "Codex 等待审批" && model.badgeShowsLive)
    desktop.hide()
    try await snap("attention", from: desktop.capsule!.contentView!)
    desktop.show()
    precondition(model.showingLive)
    try await snap("ai")
    ai("claude|input")
    ai("codex|resume")
    precondition(live.attention == "Claude 等待输入")
    ai("claude|done")
    precondition(live.attention == nil && live.success == "Claude 本轮结束")
    live.clearResults()
    func report(_ session: String, _ kind: String) {
      let data = Data(#"{"session_id":"\#(session)","prompt":"DO_NOT_SEND"}"#.utf8)
      let payload = SessionLink.event("ai|codex|" + kind, data:data,parent:getpid())
      precondition(!payload.contains("DO_NOT_SEND") && !payload.contains(session))
      live.receive(Notification(name:IslandLive.event,object:payload))
    }
    report("session-A","approval")
    report("session-B","approval")
    ai("claude|failed")
    precondition(live.rows.count == 3 && live.rows[0].phase == .attention)
    try await snap("queue")
    report("session-A","resume")
    precondition(live.attention == "Codex 等待审批")
    report("session-B","done")
    precondition(live.attention == nil && live.rows.count == 2)
    live.dismiss(live.rows[0].id)
    precondition(live.rows.count == 1 && live.success != nil)
    live.clearResults()
    precondition(SessionLink.validTTY("ttys003") && !SessionLink.validTTY("ttys0\""))
    let bounds = CGRect(x:-1440,y:0,width:1440,height:900)
    precondition(ScreenEvents.fills(bounds,screen:bounds))
    precondition(!ScreenEvents.fills(bounds.insetBy(dx:0,dy:25),screen:bounds))
    let epoch = Date()
    let systemShot = scratch.appendingPathComponent("截屏 test.png")
    precondition(ScreenEvents.accepts(systemShot,created:epoch,since:epoch,folder:scratch))
    precondition(!ScreenEvents.accepts(systemShot,created:epoch.addingTimeInterval(-5),since:epoch,folder:scratch))
    precondition(!ScreenEvents.accepts(systemShot,created:epoch,since:epoch,folder:.desktopDirectory))
    print("PASS · concurrent sessions, opaque routing, task ordering, fullscreen and screenshot filters")
    ai("other|approval")
    precondition(!live.active)
    print("PASS · AI attention, multiple sources, dismiss and resume")
    let pid = ProcessInfo.processInfo.processIdentifier
    live.receive(Notification(name:IslandLive.event,object:"\(pid)|codex|start"))
    precondition(live.jobs[pid] == "codex" && live.active && live.badge == "codex 运行中")
    live.webAlerts.deliver("报表已生成", false, nil)
    precondition(live.badge == "网页 · 报表已生成" && model.badgeShowsLive)
    live.webAlerts.deliver("需要确认", true, nil)
    precondition(live.attention == "网页 · 需要确认")
    ai("codex|input")
    precondition(live.attention == "2 项待处理")
    live.dismiss("web.sticky")
    precondition(live.attention == "Codex 等待输入")
    ai("codex|resume")
    live.clearResults()
    precondition(live.badge == "codex 运行中")
    let report = URL(string: "https://example.com/reports/42")!
    let other = URL(string: "https://example.com/reports/43")!
    live.webAlerts.deliver("报表完成", true, report)
    precondition(live.badgePage?.page == report)
    live.webAlerts.deliver("报表更新", true, report)
    precondition(live.badgePage?.message == "网页 · 报表更新")
    live.webAlerts.deliver("第二份报表", true, other)
    precondition(live.badgePage == nil && live.rows.filter { $0.page != nil }.count == 2)
    try await snap("web-links")
    live.clearResults()
    live.webAlerts.deliver("临时提醒", false, other)
    precondition(live.badgePage?.page == other)
    live.clearResults()
    print("PASS · web page routing, deduplication, multiple choices and flash")
    print("PASS · web reminders alongside AI and terminal tasks")
    desktop.hide()
    precondition(!model.capsuleEnabled || desktop.capsule?.isVisible == true)
    desktop.show()
    precondition(model.showingLive)
    live.receive(Notification(name:IslandLive.event,object:"\(pid)|codex|7"))
    precondition(live.jobs.isEmpty && live.lastJob == "codex 退出 7")
    live.successDelay = .milliseconds(80)
    func commandOK() {
      live.receive(Notification(name: IslandLive.event, object: "\(pid)|brew|start"))
      live.receive(Notification(name: IslandLive.event, object: "\(pid)|brew|0"))
    }
    commandOK()
    try await Task.sleep(for: .milliseconds(180))
    precondition(live.lastJob == "codex 退出 7" && live.active)
    try await snap("job-failure")
    live.clearResults()
    commandOK()
    precondition(live.badge == "brew 完成")
    try await Task.sleep(for: .milliseconds(180))
    precondition(!live.active && !live.recent.isEmpty)
    print("PASS · efficiency dashboard and terminal capsule")
    desktop.show()
    let newNote = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: .command,
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
      context: nil, characters: "n", charactersIgnoringModifiers: "n", isARepeat: false,
      keyCode: 45)!
    precondition(panel.performKeyEquivalent(with: newNote) && model.editing)
    for _ in 0..<40 where !(panel.firstResponder is NSTextView) {
      try await Task.sleep(nanoseconds: 20_000_000)
    }
    precondition(panel.firstResponder is NSTextView)
    print("PASS · Command-N opens a focused note on the simplified empty panel")
    model.clear()
    desktop.hide()
    pb.setString(sample, forType: .string)
    precondition(model.accept(pb))
    precondition(model.draft == sample && model.editing && !model.showingLive)
    try await snap("text")
    model.draft = String(repeating: "汉", count: 767)
    try await snap("long-text")
    model.draft = sample
    let note = try await Worker.process(.note, urls: [], text: sample, limit: 0, root: scratch) {
      _ in
    }
    let stored = try String(contentsOf: note.files[0], encoding: .utf8)
    precondition(stored == sample)
    let qr = try await Worker.process(.qr, urls: [], text: sample, limit: 0, root: scratch) { _ in }
    let fixture = model.scratch.appendingPathComponent("截图测试.png")
    try FileManager.default.createDirectory(at: model.scratch, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: output.appendingPathComponent("welcome.png"), to: fixture)
    do {
      let pins = model.capture.pictures
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      let image = NSImage(contentsOf: fixture)!
      precondition(pins.pin(image) && pins.pin(image))
      let first = pins.windows[0]
      precondition(first.isVisible && first.level == .floating && pins.windows.count == 2)
      let width = first.frame.width
      first.resizeImage(on: screen, center: .zero, factor: 0.6)
      precondition(first.frame.width < width && screen.visibleFrame.contains(first.frame))
      precondition(first.copyImage(to: board) && NSImage(pasteboard: board) != nil)
      first.close()
      precondition(pins.windows.count == 1 && !first.isVisible)
      pins.closeAll()
      precondition(pins.windows.isEmpty)
      print("PASS · two floating pictures, resize, copy to private pasteboard, close one and close all")
    }
    model.capture.receive(fixture, model: model)
    precondition(model.capture.image == fixture, "OCR import failed")
    precondition(model.organizer.protectedPaths().contains(fixture.standardizedFileURL.path))
    for _ in 0..<600 {
      if !model.capture.reading { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    precondition(!model.capture.reading && !model.capture.failed, "OCR failed or timed out")
    precondition(model.capture.text.contains("文件") || model.capture.text.contains("PDF"), "OCR sample result: \(model.capture.text)")
    let recognized = model.capture.text
    let captureID = model.selectedID
    let renamed = RenameStep.apply(RenameStep.plan([fixture], rule: RenameRule(prefix: "临时-")))
    precondition(renamed.error == nil && renamed.moved.count == 1)
    model.syncRenamed(renamed.moved)
    precondition(model.capture.image == renamed.moved.first?.to && model.capture.text == recognized)
    precondition(model.selectedID == captureID && model.entries.first?.id == captureID)
    let reverted = RenameStep.apply(renamed.moved.map(\.reverse))
    model.syncRenamed(reverted.moved)
    precondition(reverted.error == nil && model.capture.image == fixture && model.capture.text == recognized)
    print("PASS · rename blocks termination and organizer, retains selection and OCR through undo")
    try await snap("capture")
    let appearance = panel.appearance
    panel.appearance = NSAppearance(named: .darkAqua)
    try await snap("capture-dark")
    panel.appearance = appearance
    let isolated = NSPasteboard.withUniqueName()
    defer { isolated.releaseGlobally() }
    precondition(model.capture.copyText(to: isolated))
    precondition(isolated.string(forType: .string) == model.capture.text && model.draft == sample)
    model.capture.appendText(to: model)
    precondition(model.draft.hasPrefix(sample) && model.draft.hasSuffix(model.capture.text) && model.editing)
    let oldDraft = model.draft
    model.clearPage()
    precondition(model.draft.isEmpty && model.files == [fixture])
    model.clearPage()
    precondition(model.files == [fixture] && !model.canClearPage)
    model.draft = "new"
    model.undoClear()
    precondition(model.draft == oldDraft + "\nnew")
    model.editing = false
    model.clearPage()
    precondition(model.files.isEmpty && model.editing && !model.draft.isEmpty)
    model.clearPage()
    precondition(model.draft == oldDraft + "\nnew")
    try await snap("undo")
    model.editing = false
    precondition(!model.empty && model.entries.isEmpty)
    try await snap("files-empty")
    model.add([note.files[0]])
    model.undoClear()
    precondition(model.files == [fixture, note.files[0]] && model.clearNotice.isEmpty)
    precondition(model.capture.image == fixture)
    model.clearPage()
    model.finishClear()
    model.undoClear()
    precondition(model.files.isEmpty && !FileManager.default.fileExists(atPath: fixture.path))
    precondition(FileManager.default.fileExists(atPath: note.files[0].path))
    print("PASS · copy OCR, independent clear, merge on undo and temporary file cleanup")
    model.remove(Set(model.entries.map(\.id)))
    precondition(model.capture.image == nil && model.capture.text.isEmpty)
    model.draft = sample
    print("PASS · sample screenshot OCR, append to draft, remove and reset")
    try checkRecovery(in: scratch, note: note.files[0], image: qr.files[0])
    checkRecommendations()
    try checkBatchAccept()
    try await checkFileFinder(in: scratch, panel: panel) { try await snap($0) }
    precondition(model.draft == sample)
    let detect = VNDetectBarcodesRequest()
    detect.symbologies = [.qr]
    try VNImageRequestHandler(url: qr.files[0]).perform([detect])
    precondition(detect.results?.first?.payloadStringValue == sample)
    pb.clearContents()
    pb.writeObjects(qr.files as [NSURL])
    let drop = FixtureDrag(pb)
    precondition(Model.pasteImageFormats.allSatisfy { area.registeredDraggedTypes.contains($0.0) })
    model.sharing = true
    precondition(area.draggingEntered(drop).isEmpty && !area.performDragOperation(drop))
    model.sharing = false
    var target = view.hitTest(drop.draggingLocation)
    while let current = target, !current.registeredDraggedTypes.contains(.fileURL) {
      target = current.superview
    }
    precondition(target === area, "File drag must reach the drop area")
    precondition(area.draggingEntered(drop) == .copy && model.hover)
    area.draggingExited(drop)
    precondition(!model.hover && area.draggingUpdated(drop) == .copy && model.hover)
    precondition(area.prepareForDragOperation(drop))
    model.present = {}
    precondition(area.performDragOperation(drop))
    precondition(!model.hover)
    precondition(model.entries.count == 1 && model.actions.contains(.clean) && !model.editing)
    let data = try Data(contentsOf: qr.files[0])
    pb.clearContents()
    pb.setData(data, forType: .png)
    precondition(model.accept(pb))
    precondition(model.entries.count == 2)
    try await snap("pictures")
    let original = model.files
    let firstEntry = model.entries[0].id
    model.moveEntry(firstEntry, by: -1)
    model.moveEntry(UUID(), by: 1)
    precondition(model.files == original)
    model.moveEntry(firstEntry, by: 1)
    precondition(model.files == Array(original.reversed()) && model.actions.contains(.jpg))
    model.moveEntry(firstEntry, by: -1)
    precondition(model.files == original && model.hasShareItems)
    model.add(original)
    precondition(model.files == original)
    model.finishDrag(original)
    precondition(model.files == original)
    desktop.hide()
    precondition(!model.capsuleEnabled || desktop.capsule?.isVisible == true)
    let previousMode = model.minimalCapsule
    model.minimalCapsule = true
    model.badgeUntil = .distantPast
    desktop.refreshBadge()
    precondition(desktop.capsule?.isVisible == false && model.files == original)
    ai("codex|approval")
    precondition(model.badgeShowsLive && (!model.capsuleEnabled || desktop.capsule?.isVisible == true))
    ai("codex|resume")
    precondition(desktop.capsule?.isVisible == false)
    model.minimalCapsule = false
    desktop.refreshBadge()
    precondition(!model.capsuleEnabled || desktop.capsule?.isVisible == true)
    model.minimalCapsule = previousMode
    desktop.show()
    precondition(desktop.capsule?.isVisible == false)
    desktop.preview(0)
    try await Task.sleep(nanoseconds: 250_000_000)
    precondition(desktop.quickLook.isVisible)
    desktop.preview(1)
    precondition(desktop.quickLook.isVisible)
    desktop.quickLook.close()
    precondition(!desktop.quickLook.isVisible)
    desktop.hide()
    print("PASS · deduplication, preserved copies, capsule, preview and page switching")
    // A private pasteboard lets us exercise history without touching the user's clipboard.
    let clips = ClipboardController(model: model, board: pb)
    let state = clips.state
    let history = state.history
    func record(_ value: String) {
      pb.clearContents()
      pb.setString(value, forType: .string)
      history.poll()
    }
    // Reuse the rendered welcome panel as both a screenshot and a Finder-style file URL.
    let pictureData = try Data(contentsOf: output.appendingPathComponent("welcome.png"))
    try await checkClipBackup(in: scratch, image: pictureData)
    let pictureURL = scratch.appendingPathComponent("轻屿面板.png")
    try pictureData.write(to: pictureURL)
    let picture = NSBitmapImageRep(data: pictureData)!
    let dimensions = "\(picture.pixelsWide) × \(picture.pixelsHigh)"
    func waitForPicture(_ id: UUID) async throws {
      for _ in 0..<120 {
        if let item = history.items.first(where: { $0.id == id }), item.isImagePreview,
          item.thumbnail != nil, item.detail.contains(dimensions) { return }
        try await Task.sleep(nanoseconds: 25_000_000)
      }
      fatalError("Missing decoded clipboard thumbnail at \(dimensions)")
    }
    record("周五前完成初稿，发到项目文件夹。")
    pb.clearContents()
    pb.writeObjects(note.files as [NSURL])
    history.poll()
    pb.clearContents()
    precondition(pb.setData(pictureData, forType: .png))
    history.poll()
    let screenshotID = history.items[0].id
    try await waitForPicture(screenshotID)
    record("https://developer.apple.com/design/")
    let phrase = "收到，我整理好文件后发给你。"
    record(phrase)
    precondition(history.items.count == 5)
    state.pin(history.items.first!)
    clips.toggle()
    try await Task.sleep(nanoseconds: 410_000_000)
    guard let strip = app.windows.first(where: { $0.title == "剪贴板历史" && $0.isVisible }),
      let clipView = strip.contentView, let frame = clips.frame, let display = strip.screen
    else {
      fatalError("Missing clipboard strip")
    }
    precondition(
      frame == ClipboardController.stripFrame(in: display.frame),
      "Actual bottom strip: \(frame) on \(display.frame)")
    for screenWidth: CGFloat in [1024, 1512, 1920, 3440] {
      let bounds = NSRect(x: -screenWidth, y: -840, width: screenWidth, height: 1080)
      let strip = ClipboardController.stripFrame(in: bounds)
      precondition(strip.width == screenWidth && strip.minX == bounds.minX)
      precondition(strip.minY == bounds.minY && strip.height == 324)
    }
    print("PASS · physical display \(display.frame), full-width strip \(frame)")
    precondition(clips.containsClick(at: NSPoint(x: frame.minX + 120, y: frame.midY)))
    precondition(!clips.containsClick(at: NSPoint(x: frame.midX, y: frame.maxY + 1)))
    if CommandLine.arguments.count > 1 {
      try await snap("clipboard", from: clipView)
    }
    func key(_ code: UInt16, _ value: String, _ modifiers: NSEvent.ModifierFlags = []) {
      let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: strip.windowNumber,
        context: nil, characters: value, charactersIgnoringModifiers: value, isARepeat: false,
        keyCode: code)!
      strip.sendEvent(event)
    }
    print("Clipboard search field focused", strip.firstResponder is NSTextView)
    key(124, "")
    precondition(state.selectedID == history.items[1].id)
    key(123, "")
    precondition(state.selectedID == history.items[0].id)
    state.groupName = "测试"
    state.addGroup()
    let group = state.group!
    precondition(state.filtered.isEmpty)
    state.toggleMembership(history.items[2], in: group)
    precondition(state.filtered.count == 1 && state.selectedID == history.items[2].id)
    let grouped = history.items[2]
    state.choose(grouped, modifiers: .command)
    precondition(state.marked == [grouped.id])
    state.toggleMembership(grouped, in: group)
    precondition(state.marked.isEmpty && state.selectedID == nil)
    state.deleteGroup(group)
    precondition(state.filtered.count == 5 && state.groups.isEmpty)
    state.showGroup(pins: true)
    precondition(state.filtered.count == 1)
    let favorite = state.filtered[0]
    state.choose(favorite, modifiers: .command)
    state.pin(favorite)
    precondition(state.filtered.isEmpty && state.marked.isEmpty)
    state.pin(favorite)
    precondition(state.filtered.first?.id == favorite.id)
    state.showGroup()
    state.filter = .files
    precondition(state.filtered.count == 1)
    pb.clearContents()
    precondition(pb.writeObjects([pictureURL as NSURL]))
    history.poll()
    let fileID = state.filtered.first!.id
    try await waitForPicture(fileID)
    state.filter = .image
    precondition(state.filtered.map(\.kind) == [.files, .image])
    precondition(state.filtered.map(\.id) == [fileID, screenshotID])
    precondition(state.filtered[0].title == pictureURL.lastPathComponent)
    precondition(state.filtered.allSatisfy { $0.isImagePreview && $0.thumbnail != nil })
    key(3, "f", .command)
    key(49, " ")
    precondition(clips.previewID == nil && state.query == " ")
    state.query = ""
    key(53, "")
    precondition(clips.isVisible && !state.searchEditing)
    let beforePreview = pb.changeCount
    func previewHost(_ id: UUID) -> NSHostingView<ClipImagePreview> {
      guard let preview = strip.childWindows?.first(where: { $0.isVisible }),
        let host = preview.contentView as? NSHostingView<ClipImagePreview>
      else { fatalError("Image preview is not attached to the history panel") }
      precondition(clips.previewID == id && state.selectedID == id && host.rootView.item.id == id)
      precondition(!preview.canBecomeKey && !preview.isKeyWindow && preview.frame.minY > frame.maxY)
      precondition(clips.containsClick(at: NSPoint(x: preview.frame.midX, y: preview.frame.midY)))
      return host
    }
    key(49, " ")
    let pictureHost = previewHost(fileID)
    if CommandLine.arguments.count > 1 {
      try await snap("clipboard-preview", from: pictureHost)
    }
    key(124, "")
    _ = previewHost(screenshotID)
    key(123, "")
    _ = previewHost(fileID)
    key(53, "")
    precondition(clips.previewID == nil && clips.isVisible && pictureHost.window == nil)
    key(53, "")
    precondition(!clips.isVisible && pb.changeCount == beforePreview)
    print("PASS · Finder and PNG cards, image filter, floating preview, arrows and two-stage Escape")
    history.remove(fileID)
    clips.toggle()
    state.query = "周五"
    let draftCard = history.items.last!
    precondition(state.filtered.count == 1 && state.selectedID == draftCard.id)
    key(36, "\r")
    precondition(!clips.isVisible && pb.string(forType: .string)?.contains("周五") == true)
    precondition(!clips.containsClick(at: NSPoint(x: frame.minX + 120, y: frame.midY)))
    clips.toggle()
    precondition(state.query.isEmpty && state.selectedID == history.items[0].id)
    precondition(history.items[0].pinned && history.items[1].id == draftCard.id)
    key(18, "1", .command)
    precondition(!clips.isVisible && pb.string(forType: .string) == phrase)
    clips.toggle()
    key(53, "")
    precondition(!clips.isVisible)
    clips.toggle()
    let former = model.entries.count
    let draftBefore = model.draft
    let transaction = pb.changeCount
    let ordered = [draftCard, history.items[0]]
    ordered.forEach { state.choose($0, modifiers: .command) }
    precondition(state.marked == ordered.map(\.id))
    key(36, "\r", .command)
    precondition(!clips.isVisible && pb.changeCount == transaction)
    precondition(model.draft == draftBefore + "\n" + ordered[0].title + "\n" + ordered[1].title)
    precondition(model.entries.count == former)
    model.draft = draftBefore
    model.editing = false
    clips.toggle()
    state.choose(history.items[0], modifiers: .command)
    state.choose(draftCard, modifiers: .command)
    key(36, "\r")
    precondition(
      !clips.isVisible && pb.string(forType: .string) == phrase + "\n" + draftCard.title)
    clips.toggle()
    key(3, "f", .command)
    precondition(state.searchToken > 0)
    state.choose(history.items[0], modifiers: .command)
    state.choose(history.items.first { $0.id == screenshotID }!, modifiers: .command)
    let previous = pb.changeCount
    key(36, "\r")
    precondition(clips.isVisible && !state.feedback.isEmpty && pb.changeCount == previous)
    state.island()
    precondition(model.entries.count == former + 1 && model.draft.hasSuffix(phrase))
    precondition(pb.changeCount == previous)
    model.remove([model.entries.last!.id])
    model.draft = draftBefore
    model.editing = false
    print("PASS · ordered merge, mixed transfer, Cmd-F and island without changing clipboard")

    // Finder can publish a URL before the file is readable. Do not recopy, reopen
    // the panel or change filters to make the first thumbnail appear.
    for switchCard in [false, true] {
      history.clear()
      if switchCard { record("切换到这张文字卡片") }
      let delayedURL = scratch.appendingPathComponent(switchCard ? "换卡.png" : "首次复制.png")
      pb.clearContents()
      precondition(pb.writeObjects([delayedURL as NSURL]))
      let generation = pb.changeCount
      history.poll()
      clips.toggle()
      let pending = state.filtered[0]
      precondition(pending.kind == .files && pending.isPreviewPending && !pending.isImagePreview)
      precondition(state.selectedID == pending.id)
      key(49, " ")
      precondition(state.query.isEmpty && clips.previewID == nil)
      if switchCard {
        key(124, "")
        precondition(state.selectedID == state.filtered[1].id)
      }
      try await Task.sleep(for: .milliseconds(150))
      try pictureData.write(to: delayedURL, options: .atomic)
      try await waitForPicture(pending.id)
      for _ in 0..<40 {
        try await Task.sleep(for: .milliseconds(25))
        if switchCard || clips.previewID != nil { break }
      }
      let ready = state.filtered[0]
      precondition(ready.id == pending.id && ready.isImagePreview && !ready.isPreviewPending)
      precondition(ready.thumbnail != nil && ready.detail.contains(dimensions))
      precondition(state.query.isEmpty && pb.changeCount == generation)
      if switchCard {
        precondition(state.selectedID == state.filtered[1].id && clips.previewID == nil)
      } else {
        _ = previewHost(pending.id)
        key(53, "")
        precondition(clips.isVisible && clips.previewID == nil)
      }
      key(53, "")
      precondition(!clips.isVisible && pb.changeCount == generation)
    }
    print("PASS · first Finder copy, delayed thumbnail, queued Space and cancellation on navigation")

    history.clear()
    record("https://example.org/path")
    guard case .web = history.items[0].suggestion else { fatalError("web action missing") }
    record("let value = 7")
    precondition(history.items.first?.suggestion == .code)
    record(#"{"sample":[1,2]}"#)
    precondition(history.items.first?.suggestion == .json)
    record("#3af")
    precondition(history.items.first?.suggestion == .color(51,170,255))
    clips.toggle()
    try await Task.sleep(for:.milliseconds(300))
    try await snap("smart",from:clipView)
    state.useSuggestion(history.items[0])
    precondition(pb.string(forType:.string) == "rgb(51, 170, 255)")
    let staleCard = history.items[0]
    let savedDraft = model.draft
    let savedChange = pb.changeCount
    history.expire(before: .distantFuture)
    state.useSuggestion(staleCard)
    state.choose(staleCard, modifiers: [])
    state.island(staleCard)
    precondition(pb.changeCount == savedChange && model.draft == savedDraft && clips.isVisible)
    print("PASS · expired card actions cannot copy or transfer retained data")
    clips.dismiss()
    history.clear()
    print("PASS · clipboard categories and RGB conversion on private pasteboard")
    state.query = "检索"
    precondition(state.filtered.isEmpty)
    record("检索记录")
    let match = history.items[0]
    record("无关记录")
    precondition(state.filtered.map(\.id) == [match.id])
    state.filter = .link
    precondition(state.filtered.isEmpty)
    state.filter = .text
    precondition(state.filtered.map(\.id) == [match.id])
    state.groupName = "临时分组"
    state.addGroup()
    let groupID = state.group!
    precondition(state.filtered.isEmpty)
    state.toggleMembership(match, in: groupID)
    precondition(state.filtered.map(\.id) == [match.id])
    state.markAllVisible()
    state.toggleMembership(match, in: groupID)
    precondition(state.filtered.isEmpty && state.marked.isEmpty && state.selectedID == nil)
    state.deleteGroup(groupID)
    state.showGroup(pins: true)
    precondition(state.filtered.isEmpty)
    state.pin(match)
    precondition(state.filtered.first?.pinned == true && state.selectedID == match.id)
    state.pin(match)
    precondition(state.filtered.isEmpty && state.selectedID == nil)
    state.clear()
    print("PASS · clipboard search refreshes on history, type, membership and pin changes")

    for i in 1...24 { record("横向浏览测试 \(i)") }
    clips.toggle()
    try await Task.sleep(nanoseconds: 300_000_000)
    state.query = "浏览测试"
    try await Task.sleep(for: .milliseconds(100))
    let firstMatch = state.filtered[0].id
    precondition(strip.firstResponder is NSTextView)
    key(124, "\u{F703}")
    precondition(state.selectedID == firstMatch)
    key(125, "\u{F701}")
    precondition(state.selectedID == state.filtered[1].id)
    state.query = ""
    precondition(state.selectedID == firstMatch)
    let ids = state.filtered.map(\.id)
    key(124, "", .shift)
    key(125, "", .shift)
    precondition(state.marked == Array(ids.prefix(3)) && state.selectedID == ids[2])
    key(123, "", .shift)
    precondition(state.marked == Array(ids.prefix(2)))
    key(53, "")
    precondition(state.marked.isEmpty && state.selectedID == ids[1] && clips.isVisible)
    state.choose(state.filtered[4], modifiers: .shift)
    state.choose(state.filtered[0], modifiers: .shift)
    precondition(state.marked == [ids[1], ids[0]])
    key(124, "")
    precondition(state.marked.isEmpty && state.selectedID == ids[1])
    key(123, "")
    precondition(state.selectedID == firstMatch)
    print("PASS · keyboard and mouse range selection, reversal, Escape and plain navigation")
    print("PASS · search cursor, vertical navigation and removal of hidden selections")
    for _ in 1...14 { key(124, "") }
    try await Task.sleep(nanoseconds: 450_000_000)
    precondition(state.selectedID == history.items[14].id)
    func scrollAreas(_ view: NSView) -> [NSScrollView] {
      (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollAreas)
    }
    let areas = scrollAreas(clipView)
    precondition(areas.allSatisfy { !$0.hasHorizontalScroller })
    print("PASS · 24 clips, keyboard navigation to item 15, no horizontal scrollbar", areas.count)
    key(53, "")
    history.clear()
    record("独立外部记录")
    record("筛选测试 1")
    record("筛选测试 2")
    record("筛选测试 3")
    clips.toggle()
    try await Task.sleep(for: .milliseconds(120))
    key(3, "f", .command)
    precondition(state.searchEditing)
    state.query = "筛选测试"
    try await Task.sleep(for: .milliseconds(190))
    if CommandLine.arguments.count > 1 { try await snap("clipboard-search-open", from: clipView) }
    let fullHistory = history.items.map(\.id)
    let matches = state.filtered.map(\.id)
    precondition(matches.count == 3 && strip.firstResponder is NSTextView)
    key(0, "a", .command)
    precondition(state.marked.isEmpty)
    key(51, "\u{7f}")
    precondition(history.items.map(\.id) == fullHistory)
    state.query = "筛选测试"
    key(125, "\u{F701}")
    precondition(!state.searchEditing)
    key(0, "a", .command)
    precondition(state.marked == matches)
    key(51, "\u{7f}")
    precondition(state.pendingDeletionCount == 3 && history.items.map(\.id) == fullHistory)
    key(53, "")
    precondition(!state.confirmingClear && history.items.map(\.id) == fullHistory)
    key(51, "\u{7f}")
    precondition(state.pendingDeletionCount == 3)
    key(36, "\r")
    precondition(history.items.map(\.title) == ["独立外部记录"])
    precondition(state.filtered.isEmpty && state.marked.isEmpty && state.canUndoRemoval)
    key(6, "z", .command)
    precondition(history.items.map(\.id) == fullHistory && state.filtered.map(\.id) == matches)
    precondition(!state.canUndoRemoval)
    state.markAllVisible()
    state.deleteSelection()
    state.confirmRemoval()
    state.showGroup()
    try await Task.sleep(for: .milliseconds(120))
    record("单条删除测试")
    state.resetSelection()
    key(117, "\u{F728}")
    precondition(history.items.map(\.title) == ["独立外部记录"] && !state.confirmingClear)
    precondition(state.selectedID == history.items.first?.id)
    key(6, "z", .command)
    precondition(history.items.first?.title == "单条删除测试")
    state.groupName = "撤销检查"
    state.addGroup()
    let undoGroup = state.group!
    let restoredItem = history.items[0]
    state.toggleMembership(restoredItem, in: undoGroup)
    state.remove(restoredItem)
    precondition(state.filtered.isEmpty)
    state.undoRemoval()
    precondition(state.filtered.map(\.id) == [restoredItem.id])
    state.clear()
    let longText = String(repeating: "一段长文本和代码示例\n", count: 8000) + "末尾关键字"
    record(longText)
    record("短句")
    state.query = "短句"
    precondition(state.searchingHistory)
    state.query = "末尾关键字"
    for _ in 0..<100 where state.searchingHistory { try await Task.sleep(for: .milliseconds(20)) }
    precondition(!state.searchingHistory && state.filtered.count == 1)
    let longCard = state.filtered[0]
    precondition(state.cardTitle(longCard).contains("末尾关键字") && state.selectedID == longCard.id)
    key(125, "")
    key(49, " ")
    let scroll = strip.childWindows?.first(where: { $0.isVisible })?.contentView as? NSScrollView
    precondition(clips.previewID == longCard.id && (scroll?.documentView as? NSTextView)?.string == longText)
    key(53, "")
    precondition(clips.previewID == nil && clips.isVisible)
    state.remove(longCard)
    precondition(state.canUndoRemoval)
    clips.dismiss()
    precondition(!state.canUndoRemoval && !state.searchingHistory)
    print("PASS · undo, group restoration, latest search, full text preview and dismiss cleanup")
    clips.stop()
    print("PASS · clipboard keyboard select all, protected search editing, confirm/cancel batch, and single delete")
    print("PASS · bottom clipboard, search, filters, arrows, return, quick pick and escape")
    let pdf = try await Worker.process(
      .pdf, urls: model.entries.map(\.url), text: "", limit: 0, root: scratch
    ) { _ in }
    model.add(pdf.files)
    precondition(model.actions.contains(.pdf) && !model.actions.contains(.clean))
    try await snap("mixed")
    desktop.show()
    model.outcome = pdf
    try await snap("result")
    model.resultReady()
    precondition(!model.capsuleEnabled || desktop.foldResultAt != nil)
    desktop.hide()
    model.resultReady()
    precondition(!model.capsuleEnabled || !panel.isVisible)
    precondition(model.outcome?.files == pdf.files)
    let beforeImport = model.entries.map(\.url)
    model.draft = "keep"
    pb.clearContents()
    pb.setString("append", forType: .string)
    precondition(model.accept(pb) && model.draft == "keep\nappend" && model.outcome == nil)
    model.outcome = pdf
    model.add([pictureURL, pictureURL])
    precondition(model.files == beforeImport + [pictureURL] && model.draft == "keep\nappend")
    print("PASS · result page preserves original files and draft on new imports")
    desktop.show()
    model.clear()
    precondition(!FileManager.default.fileExists(atPath: model.scratch.path))
    precondition(model.empty)
    model.add([qr.files[0], note.files[0]])
    precondition(model.shareItems.count == 2)
    model.selectAction(.zip)
    try await snap("pack")
    model.settings.password = "automatic-test-only"
    let packed = try await Worker.process(
      .zip, urls: model.entries.map(\.url), text: "", limit: 0, root: scratch,
      settings: model.settings
    ) { _ in }
    model.clear()
    model.add(packed.files)
    precondition(model.actions.contains(.unpack))
    try await snap("archive")
    model.selectAction(.browse)
    await model.active?.value
    guard let index = model.settings.index,
      let item = index.first(where: { $0.path.hasSuffix(".md") })
    else { fatalError(model.error) }
    model.settings.selected = [item.id]
    try await snap("members")
    model.settings.password = "automatic-test-only"
    let selectedResult = try await Worker.process(
      .unpack, urls: packed.files, text: "", limit: 0, root: scratch, settings: model.settings
    ) { _ in }
    let actual = try String(contentsOf: selectedResult.files.first!, encoding: .utf8)
    precondition(actual == sample && selectedResult.files.count == 1)
    model.outcome = selectedResult
    precondition((model.shareItems as? [URL]) == selectedResult.files)
    let service = NSSharingService(named: .sendViaAirDrop)
    print(
      "AirDrop system service supports files: ",
      service?.canPerform(withItems: model.shareItems) == true)
    model.clear()
    var unpack = ArchiveSettings()
    unpack.password = "automatic-test-only"
    let batch = try await Worker.process(
      .unpack, urls: packed.files + packed.files, text: "", limit: 0, root: scratch,
      settings: unpack
    ) { _ in }
    precondition(batch.files.count == 2)
    for folder in batch.files {
      let children = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      precondition(children.count == 2)
    }
    let stress = Model()
    stress.add([note.files[0]])
    stress.draft = sample
    for _ in 0..<100 {
      stress.clearPage()
      stress.undoClear()
      precondition(stress.files == note.files && stress.draft == sample && !stress.editing)
      stress.editing = true
      stress.clearPage()
      stress.undoClear()
      precondition(stress.files == note.files && stress.draft == sample && stress.editing)
      stress.editing = false
    }
    stress.clearPage()
    try await Task.sleep(for: .milliseconds(10_300))
    stress.undoClear()
    precondition(stress.clearNotice.isEmpty && stress.files.isEmpty && stress.draft == sample)
    print("PASS · 200 clear/undo cycles and real 10-second expiry")
    print("PASS · ZIP preview, encrypted selective and batch extraction, sharing selection")
    print(
      "PASS · clipboard text/files/image, QR round trip, Markdown, mixed list, PDF, results and reset"
    )
  }
}

@MainActor
final class FixtureDrag: NSObject, NSDraggingInfo {
  init(_ pb: NSPasteboard) { draggingPasteboard = pb }
  let draggingPasteboard: NSPasteboard
  var draggingDestinationWindow: NSWindow? { nil }
  var draggingSourceOperationMask: NSDragOperation { .copy }
  var draggingLocation: NSPoint { NSPoint(x: 245, y: 190) }
  var draggedImageLocation: NSPoint { draggingLocation }
  nonisolated var draggedImage: NSImage? { nil }
  var draggingSource: Any? { nil }
  var draggingSequenceNumber: Int { 1 }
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

extension IslandTests {
  static func checkFileFinder(
    in scratch: URL, panel: IslandPanel, snap: (String) async throws -> Void
  ) async throws {
    let model = panel.model!
    func press(_ code: UInt16, _ value: String, _ flags: NSEvent.ModifierFlags = []) {
      let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: flags,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
        context: nil, characters: value, charactersIgnoringModifiers: value, isARepeat: false,
        keyCode: code)!
      precondition(panel.performKeyEquivalent(with: event))
    }
    let folder = scratch.appendingPathComponent("项目资料")
    let names = (1...12).map { "报价单-\($0).txt" } + [
      "北京/月报.txt", "上海/月报.txt", "财务/季度费用月报.txt", "Résumé.txt"
    ]
    let files = names.map { folder.appendingPathComponent($0) }
    for file in files {
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("test".utf8).write(to: file)
    }
    model.add(files)
    precondition(model.repeatedNames == ["月报.txt"])
    press(3, "f", .command)
    precondition(model.fileSearch == "" && model.matches.count == files.count)
    model.fileSearch = "  resume "
    precondition(model.matches.map(\.url) == [files.last!])
    model.fileSearch = "月报"
    precondition(model.matches.map(\.url) == Array(files[12...14]))
    precondition(!model.canRenameFiles)
    model.renameFiles()
    precondition(panel.attachedSheet == nil)
    press(125, "\u{F701}")
    precondition(model.selectedID == model.entries[13].id && model.files == files)
    try await snap("file-search")
    press(36, "\r")
    precondition(model.fileSearch == nil && model.previewIndex == 13 && model.canRenameFiles)
    try await snap("file-locate")
    panel.makeFirstResponder(nil)
    press(126, "\u{F700}", .option)
    var ordered = files
    ordered.swapAt(12, 13)
    precondition(model.files == ordered && model.previewIndex == 12)
    press(126, "\u{F700}")
    precondition(model.previewIndex == 11)
    press(3, "f", .command)
    model.fileSearch = "找不到的文件"
    press(36, "\r")
    precondition(model.fileSearch != nil && model.matches.isEmpty)
    try await snap("file-missing")
    press(53, "\u{1b}")
    precondition(model.fileSearch == nil && model.files == ordered)
    model.remove(Set(model.entries.map(\.id)))
    let urls = (1...1000).map { folder.appendingPathComponent("材料-\($0).txt") }
    for url in urls { try Data("data".utf8).write(to: url) }
    let items = DragSource.Source.dragItems(urls, at: .zero)
    precondition(items.compactMap { $0.item as? URL } == urls)
    precondition(items.filter { $0.imageComponents?.isEmpty == false }.count == 4)
    let transfer = NSPasteboard.withUniqueName()
    defer { transfer.releaseGlobally() }
    precondition(transfer.writeObjects(items.compactMap { $0.item as? NSURL }))
    let drag = FixtureDrag(transfer)
    let recipient = DropArea(model: model, sensor: true)
    let present = model.present, received = model.receivedDrop
    model.present = {}
    model.receivedDrop = {}
    precondition(recipient.draggingEntered(drag) == .copy && recipient.prepareForDragOperation(drag))
    precondition(recipient.performDragOperation(drag) && model.files == urls)
    precondition(model.repeatedNames.isEmpty)
    recipient.draggingEnded(drag)
    try await snap("large-shelf")
    model.present = present
    model.receivedDrop = received
    model.clearPage()
    model.undoClear()
    precondition(model.files == urls)
    model.remove(Set(model.entries.map(\.id)))
    print("PASS · file search, keyboard navigation, reordering and 1000 files via drag writers, private board, drop and undo")
  }

  static func checkRecommendations() {
    let suite = "DropIsland-Tests-" + UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    func pick(_ kinds: [Kind], _ draft: String? = nil) -> ActionRecommendation {
      ActionRecommendation(kinds: kinds, draft: draft, defaults: prefs)
    }
    precondition(pick([.image, .image]).suggestion == .pdf)
    precondition(pick([.pdf]).suggestion == .split)
    precondition(pick([], "https://example.com/file").suggestion == .qr)
    precondition(pick([], String(repeating: "x", count: 2300)).allows(.qr))
    let tooLong = pick([], String(repeating: "汉", count: 767))
    precondition(!tooLong.allows(.qr) && tooLong.allows(.note) && tooLong.allows(.translate))
    precondition(!pick([], " \t\n").allows(.note))
    precondition(pick([], " ").suggestion == nil)
    pick([.image, .image]).record(.png)
    precondition(pick([.image, .image]).suggestion == .png)
    precondition(pick([.image]).suggestion == .jpg)
    print("PASS · context recommendations and independent local usage counts")
  }

  static func checkRecovery(in scratch: URL, note: URL, image: URL) throws {
    let dir = scratch.appendingPathComponent("shelf")
    let missing = scratch.appendingPathComponent("removed.txt")
    try Data("temporary".utf8).write(to: missing)
    let data = try Data(contentsOf: image)
    let pb = NSPasteboard.withUniqueName()
    defer { pb.releaseGlobally() }
    pb.setData(data, forType: .png)
    do {
      let groupDir = scratch.appendingPathComponent("test-groups")
      let owner = Model()
      owner.restoreShelf = true
      let saved = ShelfRecovery(directory: groupDir)
      saved.start(owner)
      owner.add([note, missing])
      owner.removeWithUndo([owner.entries[1].id])
      owner.undoClear()
      precondition(owner.files == [note, missing])
      owner.draft = "项目草稿"
      precondition(owner.accept(pb))
      owner.switchGroup("空项目")
      precondition(owner.files.isEmpty && owner.draft.isEmpty && saved.stop())
      owner.discardClipboardFiles()
      let reader = Model()
      reader.restoreShelf = true
      let loaded = ShelfRecovery(directory: groupDir)
      loaded.start(reader)
      precondition(reader.groupName == "空项目" && reader.entries.isEmpty)
      reader.switchGroup("默认")
      precondition(reader.files.count == 3 && reader.draft == "项目草稿")
      let bytes = try Data(contentsOf: reader.files[2])
      precondition(bytes == data && loaded.stop())
      reader.discardClipboardFiles()
      print("PASS · grouped shelf recovery, empty active group, temporary images and removal undo")
    }
    let a = Model()
    a.restoreShelf = true
    let first = ShelfRecovery(directory: dir)
    first.start(a)
    a.add([note, missing])
    precondition(a.accept(pb))
    a.draft = "中文\nnext line"
    a.editing = true
    first.stop()
    a.discardClipboardFiles()
    let mirror = dir.appendingPathComponent("shelf-mirror.json")
    precondition(FileManager.default.fileExists(atPath: mirror.path))
    try Data("corrupt".utf8).write(to: dir.appendingPathComponent("shelf.json"))
    try FileManager.default.removeItem(at: missing)
    let b = Model()
    b.restoreShelf = true
    let second = ShelfRecovery(directory: dir)
    second.start(b)
    precondition(b.editing && b.draft == a.draft)
    precondition(b.files.count == 2 && b.files.first?.path == note.path)
    let restored = try Data(contentsOf: b.files[1])
    precondition(restored == data)
    let primary = dir.appendingPathComponent("shelf.json")
    let backup = try Data(contentsOf: mirror)
    try FileManager.default.removeItem(at: primary)
    try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: false)
    precondition(!second.stop() && !b.error.isEmpty)
    let surviving = try Data(contentsOf: mirror)
    precondition(surviving == backup && FileManager.default.fileExists(atPath: b.files[1].path))
    try FileManager.default.removeItem(at: primary)
    b.restoreShelf = false
    precondition(second.stop())
    precondition(!FileManager.default.fileExists(atPath: mirror.path))
    print("PASS · recover corrupt manifest from current mirror and erase on opt-out")
    precondition(b.files.count == 2 && FileManager.default.fileExists(atPath: b.files[1].path))
    b.discardClipboardFiles()
    let c = Model()
    c.restoreShelf = true
    let third = ShelfRecovery(directory: dir)
    third.start(c)
    precondition(c.files.isEmpty && c.draft.isEmpty)
    c.add([note])
    c.draft = "clear me"
    third.stop()
    let d = Model()
    d.restoreShelf = true
    let fourth = ShelfRecovery(directory: dir)
    fourth.start(d)
    precondition(d.draft == c.draft && d.files.count == 1)
    d.clear()
    fourth.stop()
    let e = Model()
    e.restoreShelf = true
    let fifth = ShelfRecovery(directory: dir)
    fifth.start(e)
    precondition(e.files.isEmpty && e.draft.isEmpty && FileManager.default.fileExists(atPath: note.path))
    fifth.stop()
    print("PASS · restart, missing original, pasted image, opt-out and permanent clear")
    let partial = Model()
    partial.restoreShelf = true
    let phase = ShelfRecovery(directory: dir)
    phase.start(partial)
    precondition(partial.accept(pb))
    partial.add([note])
    precondition(partial.accept(pb))
    partial.draft = "保留草稿"
    try FileManager.default.removeItem(at: partial.files[0])
    precondition(phase.stop())
    partial.discardClipboardFiles()
    func clipNames() throws -> [String] {
      try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".clip") }
    }
    let initialClips = try clipNames()
    precondition(initialClips.count == 1)
    for _ in 0..<2 {
      let replay = Model()
      replay.restoreShelf = true
      let next = ShelfRecovery(directory: dir)
      next.start(replay)
      precondition(replay.files.count == 2 && replay.files[0].path == note.path && replay.draft == partial.draft)
      let bytes = try Data(contentsOf: replay.files[1])
      precondition(bytes == data && next.stop())
      replay.discardClipboardFiles()
      let current = try clipNames()
      precondition(current == initialClips)
    }
    print("PASS · missing image skipped and same backup reused across restarts")
    let afterRename = Model()
    afterRename.restoreShelf = true
    let sixth = ShelfRecovery(directory: dir)
    sixth.start(afterRename)
    afterRename.renaming = true
    let changes = RenameStep.apply(RenameStep.plan([afterRename.files[1]], rule: RenameRule(base: "旅行")))
    precondition(changes.error == nil && !sixth.stop())
    afterRename.syncRenamed(changes.moved)
    afterRename.renaming = false
    afterRename.moveEntry(afterRename.entries[1].id, by: -1)
    let name = afterRename.files[0].lastPathComponent
    precondition(name.hasPrefix("旅行"))
    try FileManager.default.removeItem(at: afterRename.files[0])
    precondition(sixth.stop())
    let reused = try clipNames()
    precondition(reused == initialClips)
    afterRename.discardClipboardFiles()
    let last = Model()
    last.restoreShelf = true
    let seventh = ShelfRecovery(directory: dir)
    seventh.start(last)
    precondition(last.files.count == 2 && last.files.first?.lastPathComponent == name)
    precondition(last.selectedID == last.entries.first?.id)
    let recovered = try Data(contentsOf: last.files[0])
    precondition(recovered == data)
    let modified = data + Data("edited".utf8)
    try modified.write(to: last.files[0], options: .atomic)
    precondition(seventh.stop())
    let updated = try Data(contentsOf: dir.appendingPathComponent(initialClips[0]))
    precondition(updated == modified)
    last.discardClipboardFiles()
    print("PASS · restored selection, renamed image backup retained after source loss, edited bytes refreshed")
  }
}

extension IslandTests {
  static func checkFocusAndRename(in dir: URL) throws -> [URL] {
    let model = Model()
    let clock = model.pomodoro
    let now = Date()
    precondition(clock.time == "25:00")
    clock.configure(1)
    clock.toggle(now: now)
    precondition(model.hasBadgeContent && model.showsClock)
    clock.toggle(now: now.addingTimeInterval(22))
    precondition(clock.state == .paused && clock.seconds == 38)
    clock.toggle(now: now.addingTimeInterval(90))
    clock.tick(now.addingTimeInterval(129))
    precondition(clock.state == .finished && clock.rounds == 1)
    clock.toggle(now: now)
    precondition(clock.resting && clock.time == "05:00")
    clock.tick(now.addingTimeInterval(301))
    precondition(clock.state == .finished && clock.rounds == 1)
    clock.reset(resting: false)
    precondition(!model.hasBadgeContent)
    let files = ["样本甲.txt","样本乙.txt"].map { dir.appendingPathComponent($0) }
    for file in files { try Data(file.lastPathComponent.utf8).write(to:file) }
    model.add(files)
    var rule = RenameRule(prefix: "新-", suffix: "-末", find: "样本", replacement: "记录", start: 9)
    let steps = RenameStep.plan(files, rule: rule)
    precondition(steps[0].to.lastPathComponent == "新-记录甲-末-009.txt")
    let fm = FileManager.default
    let conflict = steps[1].to
    try Data("occupied".utf8).write(to:conflict)
    precondition(RenameStep.plan(files, rule: rule)[1].warning != nil)
    let failed = RenameStep.apply(steps)
    precondition(failed.moved.isEmpty && failed.error != nil && fm.fileExists(atPath:files[0].path))
    let read = try Data(contentsOf: conflict)
    precondition(read == Data("occupied".utf8))
    try fm.removeItem(at:conflict)
    let result = RenameStep.apply(steps)
    model.syncRenamed(result.moved)
    precondition(result.error == nil && model.files == steps.map(\.to))
    let undo = RenameStep.apply(result.moved.map(\.reverse))
    model.syncRenamed(undo.moved)
    precondition(undo.error == nil && model.files == files)
    rule.base = "相同"
    rule.numbered = false
    precondition(RenameStep.plan(files, rule: rule)[1].warning != nil)
    rule.base = "../invalid"
    precondition(RenameStep.plan(files, rule: rule)[0].warning != nil)
    try Data("changed".utf8).write(to: files[1], options:.atomic)
    let stale = RenameStep.apply(steps)
    precondition(stale.error != nil && stale.moved.isEmpty)
    print("PASS · Pomodoro pause, resume, focus and break; rename preview, rollback, collision, stale input and undo")
    return files
  }
}

extension IslandTests {
  static func checkClipBackup(in scratch: URL, image: Data) async throws {
    let directory = scratch.appendingPathComponent("ClipBackup")
    let key = SymmetricKey(size: .bits256)
    func store() -> ClipStore { ClipStore(directory: directory, key: { _ in key }) }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    func fresh() -> ClipState { ClipState(ClipHistory(board: board)) }
    let state = fresh()
    let backup = ClipBackup(store: store())
    var message = ""
    backup.report = { message = $0 }
    backup.start(state, enabled: true)
    precondition(message.isEmpty && state.history.items.isEmpty)
    let sample = "Islet-clipboard-backup-sample"
    let html = Data("<strong>sample</strong>".utf8)
    let rich = NSPasteboardItem()
    rich.setString(sample, forType: .string)
    rich.setData(html, forType: .html)
    board.clearContents()
    precondition(board.writeObjects([rich]))
    state.history.poll()
    let text = state.history.items[0]
    state.pin(text)
    board.clearContents()
    precondition(board.setData(image, forType: .png))
    state.history.poll()
    let picture = state.history.items[1]
    let url = scratch.appendingPathComponent("welcome.png")
    board.clearContents()
    precondition(board.writeObjects([url as NSURL]))
    state.history.poll()
    state.groupName = "Islet-secret-group"
    state.addGroup()
    let group = state.groups[0].id
    state.toggleMembership(text, in: group)
    state.toggleMembership(picture, in: group)
    let positions = state.history.items.map(ClipPosition.init)
    let generation = board.changeCount
    let index = directory.appendingPathComponent("history.islet")
    for _ in 0..<100 where !FileManager.default.fileExists(atPath: index.path) {
      try await Task.sleep(for: .milliseconds(20))
    }
    precondition(FileManager.default.fileExists(atPath: index.path) && message.isEmpty)
    let blob = directory.appendingPathComponent(text.searchRevision.uuidString + ".clip")
    let before = try Data(contentsOf: blob)
    backup.stop()
    let after = try Data(contentsOf: blob)
    precondition(before == after && before.range(of: Data(sample.utf8)) == nil)
    let sealed = try Data(contentsOf: index)
    precondition(sealed.range(of: Data(state.groups[0].name.utf8)) == nil)
    let wrong = ClipBackup(store: ClipStore(directory: directory, key: { _ in SymmetricKey(size: .bits256) }))
    wrong.report = { message = $0 }
    let blocked = fresh()
    wrong.start(blocked, enabled: true)
    precondition(!message.isEmpty && blocked.history.items.isEmpty && !wrong.flush())
    wrong.stop()
    let untouched = try Data(contentsOf: index)
    precondition(untouched == sealed)
    let (valid, expiredGroups) = try store().load(lifetime: 600, now: .distantFuture)
    precondition(valid.count == 1 && valid[0].0.id == text.id && expiredGroups[0].members == [text.id])
    let restored = fresh()
    let next = ClipBackup(store: store())
    next.start(restored, enabled: true)
    precondition(board.changeCount == generation)
    precondition(restored.history.items.map(ClipPosition.init) == positions)
    precondition(restored.groups == state.groups && restored.history.items[0].pinned)
    let cards = restored.history.items
    precondition(restored.history.write(cards[0]) && board.data(forType: .html) == html)
    precondition(restored.history.write(cards[1]) && board.string(forType: .fileURL) == url.absoluteString)
    precondition(restored.history.write(cards[2]) && board.data(forType: .png) == image)
    restored.remove(cards[0])
    precondition(next.flush() && !FileManager.default.fileExists(atPath: blob.path))
    let (kept, groups) = try store().load(lifetime: 0)
    precondition(kept.count == 2 && groups[0].members == [picture.id])
    next.setEnabled(false)
    precondition(!FileManager.default.fileExists(atPath: index.path) && restored.history.items.count == 2)
    next.setEnabled(true)
    precondition(next.flush())
    restored.clear()
    next.stop()
    let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    precondition(files.isEmpty)
    print("PASS · encrypted clipboard restart, private board, groups, pins, expiry, wrong key and cleanup")
  }
}
