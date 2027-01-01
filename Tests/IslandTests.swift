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
    desktop.openPanel()
    precondition(panel.isVisible && model.showingLive, "A fresh profile should open on Live")
    desktop.hide()
    // Exercise creation of a fresh preview directory even on a default run.
    let output = CommandLine.arguments.count > 1
      ? URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
      : scratch.appendingPathComponent("previews", isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    func snap(_ name: String, from source: NSView? = nil) async throws {
      try await Task.sleep(nanoseconds: 180_000_000)
      let capture = source ?? view
      capture.layoutSubtreeIfNeeded()
      capture.displayIfNeeded()
      let bitmap = capture.bitmapImageRepForCachingDisplay(in: capture.bounds)!
      capture.cacheDisplay(in: capture.bounds, to: bitmap)
      try bitmap.representation(using: .png, properties: [:])!.write(
        to: output.appendingPathComponent(name + ".png"), options: .atomic)
    }
    do {
      for value in ["2+3*4", "2026-12-29", "2026/12/29", "010-12345678"] {
        precondition(ClipSuggestion.classify(value) == nil)
        let (_, rows) = PaletteItem.context(.text(value), smart: true, ai: false)
        precondition(!rows.contains { $0.route == .convert })
      }
      precondition(ClipSuggestion.classify("1/0") == nil)
      precondition(ClipSuggestion.classify("user@example.org")?.category == "邮箱")
      precondition(ClipSuggestion.classify("~/Documents")?.category == "文件路径")
      precondition(PaletteItem.sensitive("Authorization: Bearer secret_value"))
      precondition(!PaletteItem.sensitive("Please translate this message."))
      let catalog = PaletteItem.catalog
      precondition(Set(catalog.map(\.id)).count == catalog.count)
      precondition(PaletteItem.search(catalog, query: "分屏", pinyin: true, preferred: []).first?.route == .split(nil))
      precondition(PaletteItem.search(catalog, query: "左半屏", pinyin: true, preferred: []).first?.route == .split(.left))
      let area = CGRect(x: -1800, y: 1180, width: 1691, height: 995)
      let original = CGRect(x: -1000, y: 1310, width: 720, height: 410)
      for gap: CGFloat in [0, 6, 17, 24] {
        func rect(_ action: WindowLayout) -> CGRect {
          action.frame(in: area, current: original, original: original, gap: gap)!
        }
        for layout in WindowLayout.allCases {
          let frame = rect(layout)
          precondition(area.contains(frame))
          let ax = WindowLayout.flip(frame, primaryHeight: 1080)
          precondition(WindowLayout.flip(ax, primaryHeight: 1080) == frame)
        }
        precondition(rect(.left).maxX + gap == rect(.right).minX)
        precondition(rect(.bottom).maxY + gap == rect(.top).minY)
        precondition(rect(.topRight) == rect(.right).intersection(rect(.top)))
        precondition(rect(.bottomLeft) == rect(.left).intersection(rect(.bottom)))
        precondition(rect(.leftThird).maxX + gap == rect(.rightWide).minX)
        precondition(rect(.leftWide).maxX + gap == rect(.rightThird).minX)
        precondition(rect(.bottomThird).maxY + gap == rect(.topWide).minY)
        precondition(rect(.bottomWide).maxY + gap == rect(.topThird).minY)
        precondition(rect(.maximize) == area.insetBy(dx: gap, dy: gap))
        precondition(rect(.center).size == original.size && rect(.restore) == original)
      }
      precondition(WindowLayout.direction(.zero) == nil)
      precondition(WindowLayout.direction(CGPoint(x: 6, y: -8)) == nil)
      precondition(WindowLayout.direction(CGPoint(x: 15, y: 0)) == .maximize)
      precondition(WindowLayout.direction(CGPoint(x: 28, y: 0)) == .maximize)
      precondition(WindowLayout.direction(CGPoint(x: 28.1, y: 0)) == .right)
      precondition(WindowLayout.direction(CGPoint(x: 29, y: 0)) == .right)
      precondition(!WindowLayout.pointerTakesOver(from: .zero, at: CGPoint(x: 17, y: 2), anchor: .zero))
      precondition(WindowLayout.pointerTakesOver(from: .zero, at: CGPoint(x: 29, y: 0), anchor: .zero))
      precondition(WindowLayout.pointerTakesOver(from: CGPoint(x: 60, y: 0), at: .zero, anchor: .zero))
      precondition(WindowLayout.isTap(elapsed: 0.08, moved: false))
      precondition(!WindowLayout.isTap(elapsed: 0.08, moved: true))
      precondition(!WindowLayout.isTap(elapsed: 0.5, moved: false))
      // A native untile can animate the size during a subsequent title-bar drag.
      let restored = CGRect(x: 160, y: 120, width: 680, height: 412)
      let grip = CGPoint(x: 400, y: 516)
      let untiled = CGRect(x: -211, y: -466, width: 641, height: 1080)
      let pointer = CGPoint(x: 1, y: 600)
      precondition(WindowLayout.isWindowMove(from: restored, to: untiled, grab: grip, pointer: pointer))
      precondition(!WindowLayout.isWindowMove(from: restored, to: restored, grab: grip, pointer: pointer))
      precondition(!WindowLayout.isWindowMove(from: restored, to: untiled, grab: grip,
                                             pointer: CGPoint(x: 1, y: 400)))
      precondition(!WindowLayout.isWindowMove(from: restored, to: untiled,
                                             grab: CGPoint(x: 161, y: 516), pointer: pointer))
      precondition(!WindowLayout.isWindowMove(from: restored,
        to: CGRect(x: 0, y: 120, width: 840, height: 496), grab: grip, pointer: pointer))
      for (i, action) in WindowLayout.ring.enumerated() {
        let angle = Double(i) * .pi / 4
        precondition(WindowLayout.direction(CGPoint(x: 60*cos(angle), y: 60*sin(angle))) == action)
        let prior = -45 * Double(i)
        precondition(WindowLayout.ring[(i + 1) % 8].ringAngle(near: prior) == prior - 45)
        precondition(WindowLayout.ring[(i + 7) % 8].ringAngle(near: prior) == prior + 45)
      }
      precondition(WindowLayout.rightThird.ringAngle(near: -360) == -360)
      precondition(WindowLayout.maximize.ringAngle(near: 45) == nil)
      for d: CGFloat in [1, 2] {
        let edges: [(CGPoint, WindowLayout)] = [
          (CGPoint(x: area.minX + d, y: area.midY), .left),
          (CGPoint(x: area.maxX - d, y: area.midY), .right),
          (CGPoint(x: area.midX, y: area.maxY - d), .maximize),
          (CGPoint(x: area.midX, y: area.minY + d), .bottom)
        ]
        for (point, action) in edges {
          precondition(WindowLayout.edge(at: point, in: area, previous: action) == (d == 1 ? action : nil))
        }
      }
      let split = area.maxY - area.height / 8
      precondition(WindowLayout.edge(at: CGPoint(x: area.maxX-1, y: split + 1), in: area) == .topRight)
      precondition(WindowLayout.edge(at: CGPoint(x: area.maxX-1, y: split), in: area) == .right)
      precondition(WindowLayout.edge(at: area.origin, in: area) == .bottomLeft)
      precondition(WindowLayout.edge(at: CGPoint(x: area.midX, y: area.maxY - 5), in: area, threshold: 17) == .maximize)
      precondition(WindowLayout.edge(at: CGPoint(x: area.minX + 160, y: area.maxY - 5), in: area, threshold: 17) == .top)
      precondition(WindowLayout.edge(at: CGPoint(x: area.maxX - 6, y: area.maxY - 24), in: area, threshold: 17) == .topRight)
      let bottom = CGPoint(x: area.midX, y: area.minY + 1)
      precondition(WindowLayout.edge(at: bottom, in: area) == .bottom)
      precondition(WindowLayout.edge(at: bottom, in: area, previous: .leftThird) == .leftWide)
      precondition(WindowLayout.edge(at: bottom, in: area, previous: .rightWide) == .rightWide)
      precondition(WindowLayout.edge(at: CGPoint(x: area.minX+100, y: bottom.y), in: area) == .leftThird)
      precondition(WindowLayout.edge(at: CGPoint(x: area.maxX-100, y: bottom.y), in: area) == .rightThird)
      precondition(WindowLayout.edge(at: CGPoint(x: area.minX+1, y: area.maxY-95), in: area) == .topLeft)
      precondition(WindowLayout.edge(at: CGPoint(x: area.minX+2, y: area.midY), in: area) == nil)
      precondition(WindowLayout.edge(at: CGPoint(x: area.midX, y: area.maxY), in: area) == .maximize)
      for direction: WindowLayout in [.left, .right, .top, .bottom] {
        let third = direction.cycling(after: direction, reverse: false)
        let wide = direction.cycling(after: third, reverse: false)
        precondition(direction.cycling(after: nil, reverse: true) == direction)
        precondition(wide == direction.cycling(after: direction, reverse: true))
        precondition(direction.cycling(after: wide, reverse: false) == direction)
        precondition(wide.directionOnRing == direction && third.directionOnRing == direction)
        precondition(rectArea(third) < rectArea(direction) && rectArea(direction) < rectArea(wide))
      }
      func rectArea(_ item: WindowLayout) -> CGFloat {
        let f = item.frame(in: area, current: original, original: nil, gap: 0)!
        return f.width * f.height
      }
      precondition(WindowLayout.arrow(123, held: [126]) == .topLeft)
      precondition(WindowLayout.arrow(126, held: [124]) == .topRight)
      precondition(WindowLayout.arrow(125, held: [123]) == .bottomLeft)
      precondition(WindowLayout.arrow(124, held: [125]) == .bottomRight)
      precondition(WindowLayout.edge(at: CGPoint(x: area.minX + 17, y: area.midY), in: area) == nil)
      precondition(WindowLayout.edge(at: CGPoint(x: area.midX, y: area.midY), in: area) == nil)
      precondition(WindowLayout.edge(at: CGPoint(x: area.maxX-1, y: area.midY), in: area) == .right)
      precondition(WindowLayout.restore.frame(in: area, current: original, original: nil, gap: 0) == nil)
      print("PASS · split layout, gaps, adjacent edges, mouse sectors, multi-display coordinates and commands")
      for (query,route) in [("jietu",CommandRoute.capture),("jt",.capture),("fy",.process(.translate)),
                            ("translate",.process(.translate)),("图片压缩",.process(.jpg)),("改名字",.rename)] {
        let rows = PaletteItem.search(catalog,query:query,pinyin:true,preferred:[])
        precondition(rows.contains { $0.route == route },query)
      }
      let privateBoard = NSPasteboard.withUniqueName()
      defer { privateBoard.releaseGlobally() }
      privateBoard.setString("{\"hello\":123}",forType:.string)
      let content = CommandInput.read(privateBoard)!
      let (kind,actions) = PaletteItem.context(content,smart:true,ai:false)
      precondition(kind == "JSON" && actions.first?.route == .convert)
      precondition(!actions.contains { $0.route == .ai("总结") })
      let images = [scratch.appendingPathComponent("a.png"),scratch.appendingPathComponent("b.jpg")]
      privateBoard.clearContents()
      privateBoard.writeObjects(images as [NSURL])
      let batch = CommandInput.read(privateBoard)!
      precondition(batch.kinds == [.image,.image])
      let (_,batchRows) = PaletteItem.context(batch,smart:true,ai:true)
      precondition(batchRows.contains { $0.route == .process(.pdf) } && !batchRows.contains { $0.route == .ocr })
      let api = try CommandAI(address:"https://example.com/v1/",model:"test-model")
      let request = try api.request(text:"测试文字",task:"总结",key:"test-only")
      precondition(request.url?.absoluteString == "https://example.com/v1/chat/completions")
      precondition(request.value(forHTTPHeaderField:"Authorization") == "Bearer test-only")
      precondition((try? CommandAI(address:"http://example.com",model:"m")) == nil)
      let response = Data(#"{"choices":[{"message":{"content":"结果"}}]}"#.utf8)
      let result = try CommandAI.parse(response,status:200)
      precondition(result == "结果" && (try? CommandAI.parse(response,status:401)) == nil)
      let official = try CommandAI(address:"https://api.openai.com/v1",model:CommandAI.defaultModel)
      precondition(official.endpoint.absoluteString == CommandAI.official)
      let (_,textRows) = PaletteItem.context(.text("测试样例"),smart:true,ai:true)
      let examples = [("问答", "二加三等于几？"), ("总结", "新版已发布。"), ("润色", "我们明天上午十点开会。"), ("翻译为中文", "The meeting starts at ten.")]
      precondition(CommandAI.tasks == examples.map { $0.0 })
      for (task, sample) in examples {
        precondition(textRows.contains { $0.route == .ai(task) })
        let request = try official.request(text:sample,task:task,key:"test-only")
        let body = try JSONSerialization.jsonObject(with:request.httpBody!) as! [String:Any]
        precondition(body["store"] as? Bool == false && body["input"] as? String == sample)
        precondition(body["instructions"] != nil && body["messages"] == nil)
      }
      let replyData = Data(#"{"status":"completed","output":[{"type":"reasoning"},{"type":"message","content":[{"type":"output_text","text":"你好"}]}]}"#.utf8)
      precondition((try? CommandAI.parse(replyData,status:200)) == "你好")
      for code in [401,403,429,500] { precondition((try? CommandAI.parse(replyData,status:code)) == nil) }
      precondition((try? official.request(text:"sk-proj-1234567890abcdef",task:"总结",key:"test")) == nil)
      let commands = desktop.commands
      for rtl in [false, true] {
        for (width, count) in [(96, 2), (108, 2), (128, 2), (473, 7), (568, 8)] {
          let track = SlidingTrack(width: CGFloat(width), count: count, rightToLeft: rtl)
          for i in 0..<count {
            let x = track.offset(for: i) + track.width / 2
            precondition(track.index(at: x) == i)
            precondition(abs(track.offset(at: x) - track.offset(for: i)) < 0.01)
          }
          precondition(track.index(at: -30) == (rtl ? count - 1 : 0))
          precondition(track.index(at: track.width + 30) == (rtl ? 0 : count - 1))
        }
      }
      // Search and rendering must not depend on another app leaving us key
      // throughout the snapshot and search debounce.
      guard let searchPanel = commands.preparePanel(nil), let searchView = searchPanel.contentView
      else { preconditionFailure("Could not prepare the initial command search") }
      precondition(!catalog.contains { $0.title == "番茄钟" })
      precondition(!commands.rows.contains { $0.id == "番茄钟" })
      try SettingsRegressionTests.run(desktop)
      precondition(!SettingsPane.sidebarItems(matching: "").contains(.disk))
      precondition(SettingsPane.sidebarItems(matching: "磁盘清理") == [.disk])
      precondition(SettingsPane.sidebarItems(matching: "提醒声音") == [.modes])
      precondition(SettingsPane.sidebarItems(matching: "文件整理") == [.organizer])
      let screenshotSettings = SettingsPane.sidebarItems(matching: "截图")
      precondition(screenshotSettings.contains(.permissions) && screenshotSettings.contains(.toolbar))
      precondition(StatusAction.capture.label.0 == "截图")
      precondition(SettingsPane(rawValue: "自动整理") == .organizer)
      print("PASS · streamlined file actions, text suggestions, settings routes and command catalog")
      try await snap("commands", from: searchView)
      commands.query = "设置"
      for _ in 0..<100 where commands.searching { try await Task.sleep(for: .milliseconds(20)) }
      let state = "session=\(commands.window === searchPanel), scope=\(commands.scope), "
        + "expectedQuery=\(commands.query == "设置"), searching=\(commands.searching), "
        + "rows=\(commands.rows.count)"
      precondition(commands.window === searchPanel && commands.scope == .all && commands.query == "设置", state)
      precondition(!commands.searching && commands.rows.count >= SettingsPane.allCases.count, state)
      for pane in SettingsPane.allCases {
        precondition(commands.rows.contains { $0.route == .settings(pane) }, "Missing \(pane) in \(state)")
      }
      precondition(Set(commands.rows.map(\.id)).count == commands.rows.count)
      print("PASS · first search includes all \(SettingsPane.allCases.count) settings, \(state)")
      precondition(SearchScope(rawValue: "应用") == nil)
      commands.query = "Calculator"
      for _ in 0..<100 where commands.searching { try await Task.sleep(for: .milliseconds(20)) }
      precondition(!commands.searching && !commands.rows.contains { $0.id.hasPrefix("app|") })
      commands.scope = .commands
      precondition(commands.rows.isEmpty)
      print("PASS · unified search excludes installed apps and retains command scope")
      // A single shelf PDF still offers splitting, even if the user has
      // previously starred a multi-file command.
      let starred = commands.favorites
      commands.favorites = [Action.pdf.info.0, Action.duplicates.info.0, Action.stats.info.0]
      model.entries = [Entry(scratch.appendingPathComponent("report.pdf"))]
      commands.query = ""
      precondition(commands.rows.contains { $0.route == .process(.split) })
      precondition(!commands.rows.contains { commands.favorites.contains($0.id) })
      model.entries = []
      commands.favorites = starred
      commands.query = "统一搜索"
      precondition(commands.rows.first?.route == .settings(.commands))
      precondition(commands.rows.first?.id == "设置 · 命令面板")
      commands.query = "命令面板"
      precondition(commands.rows.contains { $0.route == .settings(.commands) })
      commands.scope = .all
      commands.query = "图片压缩"
      precondition(commands.rows.first?.route == .process(.jpg))
      commands.load(content)
      try await snap("commands-json", from: searchView)
      precondition(commands.rows.first?.route == .convert)
      commands.back()
      precondition(commands.input == nil && commands.query.isEmpty)
      // A replacement result must not become the implicit target of Return,
      // even when the selected row was an older image in the capture history.
      commands.scope = .captures
      commands.rows = [.init(.local(.captures, UUID().uuidString), "历史截图", "text.viewfinder")]
      model.capture.resetOCR()
      for _ in 0..<100 where commands.searching { try await Task.sleep(for: .milliseconds(20)) }
      precondition(commands.index == -1 && commands.feedback.contains("重新选择"))
      commands.scope = .all
      commands.back()
      precondition(commands.window == nil)
      try await checkSearchFocusLoss(commands)
      print("PASS · command palette, search, pasteboard, private AI request construction")
    }
    try await checkConcurrencyRegressions(in: scratch)
    try await checkMemoryCleanup(in: scratch)
    try await checkShelfPreviews(in: scratch)
    try await checkShelfSwitch(in: scratch)
    try await checkSideNotices(desktop)
    try await checkMemoryMenu(desktop)
    try await checkMemorySampling()
    try await checkMemoryAppControl()
    try await checkMemoryChildren()
    checkMemoryBrowser()
    try await checkMemoryBatchExit()
    try await checkMemoryExitSession()
    try await checkClipIntake(in: scratch)
    try await checkClipMemory(in: scratch)
    try await checkShelfVision(in: scratch)
    try await checkCommandImages(in: scratch)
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
      try await checkRecordingRegression()
      // Exercise real menu entry and native recording controls, using a fixture
      // confirmation callback instead of capturing the user's displays/audio.
      desktop.model.notice.show("轻屿内存", for: .memory)
      precondition(desktop.model.notice.isVisible)
      desktop.openRecordingOptions()
      precondition(!desktop.model.notice.isVisible)
      precondition(model.screenRecorder.phase == .configuring && model.isChoosing)
      precondition(desktop.statusMenu().item(withTitle: "录屏设置…") != nil)
      func recordingPanel() -> NSPanel {
        NSApp.windows.compactMap { $0 as? NSPanel }.first { $0.title == "屏幕录制" && $0.isVisible }!
      }
      func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
      let native = recordingPanel()
      let staleSetup = desktop.statusMenu().item(withTitle: "录屏设置…")!
      desktop.openRecordingOptions()
      precondition(recordingPanel() === native)
      let nativeControls = descendants(native.contentView!)
      precondition(nativeControls.compactMap { $0 as? NSSegmentedControl }.first?.segmentCount == 3)
      precondition(nativeControls.compactMap { $0 as? NSHostingView<RecordingAudioSwitch> }.first?.rootView.audio.enabled == false)
      nativeControls.compactMap { $0 as? NSButton }.first { $0.title == "取消" }!.performClick(nil)
      precondition(model.screenRecorder.phase == .idle && !model.isChoosing && !native.isVisible)
      precondition(panel.isVisible && model.showingLive, "Cancelling recording should restore the last page")
      precondition(NSApp.sendAction(staleSetup.action!, to: staleSetup.target, from: staleSetup))
      precondition(model.screenRecorder.phase == .idle && !model.isChoosing)
      precondition(!RecordingOptionsPanel.isAvailable(nil) && !RecordingOptionsPanel.isAvailable(kCGNullDirectDisplay))
      let logicalSize = CGSize(width: 1440, height: 900)
      for blank in ["", " \n\t"] {
        precondition(RecordingOptionsPanel.displayDescription(number: 2, name: blank, size: logicalSize)
          == "将录制显示器 2（1440 × 900 点）")
      }
      precondition(RecordingOptionsPanel.displayDescription(number: 1, name: " 测试屏幕 ", size: logicalSize)
        == "将录制显示器 1「测试屏幕」")
      for (index, mode) in ScreenRecorder.Mode.allCases.enumerated() {
        let optionsModel = Model()
        var choices = [RecordingOptionsPanel.Choice]()
        optionsModel.screenRecorder.configureFixture(optionsModel) { choices.append($0) }
        let options = recordingPanel()
        let controls = descendants(options.contentView!)
        let segmented = controls.compactMap { $0 as? NSSegmentedControl }.first!
        let audio = controls.compactMap { $0 as? NSHostingView<RecordingAudioSwitch> }.first!
        precondition(audio.accessibilityLabel() == "录制系统声音" && !audio.rootView.audio.enabled)
        precondition(audio.frame.width > 20 && audio.frame.height > 12)
        precondition((0..<3).allSatisfy { segmented.image(forSegment: $0) != nil })
        segmented.selectedSegment = index
        precondition(segmented.sendAction(segmented.action, to: segmented.target))
        audio.rootView.audio.enabled = true
        if CommandLine.arguments.count > 1 { try await snap("record-" + mode.rawValue, from: options.contentView) }
        precondition(choices.isEmpty && optionsModel.screenRecorder.phase == .configuring && optionsModel.isChoosing)
        let start = controls.compactMap { $0 as? NSButton }.first { $0.keyEquivalent == "\r" }!
        precondition(start.title == ["开始录屏", "选择区域", "选择窗口"][index])
        let screen = options.screen!
        let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! CGDirectDisplayID
        precondition(RecordingOptionsPanel.isAvailable(id))
        precondition(RecordingOptionsPanel.isAvailable(id, matching: screen.frame.size))
        precondition(!RecordingOptionsPanel.isAvailable(id, matching: .zero))
        if mode == .display {
          let index = NSScreen.screens.firstIndex {
            $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID == id
          }!
          let expected = RecordingOptionsPanel.displayDescription(number: index + 1,
            name: screen.localizedName, size: screen.frame.size)
          precondition(start.isEnabled && controls.compactMap { $0 as? NSTextField }.contains {
            $0.stringValue == expected && $0.toolTip == expected
          })
        }
        start.performClick(nil)
        precondition(choices == [.init(mode: mode, audio: true, displayID: mode == .display ? id : nil)])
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
    let blockedUpdate = await model.openTerminalUpdate()
    precondition(blockedUpdate.contains("正忙"))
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
    CommandPalette.removeRetiredCommands(from: defaults)
    precondition(defaults.object(forKey: "commands.stars") == nil)
    defaults.set(["剪贴板历史", "番茄钟", "app|com.apple.calculator", "截图识别文字"], forKey: "commands.stars")
    defaults.set(["app|com.apple.Terminal", "番茄钟"], forKey: "commands.history")
    for _ in 0..<2 { CommandPalette.removeRetiredCommands(from: defaults) }
    precondition(defaults.stringArray(forKey: "commands.stars") == ["剪贴板历史", "截图识别文字"])
    precondition(defaults.stringArray(forKey: "commands.history") == [])
    print("PASS · retired commands removed while keeping other favorites in order")
    defaults.set(true, forKey: "manualOnly")
    defaults.set(false, forKey: "motion")
    var profile = SettingsStore.load(defaults)
    precondition(!profile.automatic && !profile.motion)
    precondition(!profile.toolVisible(.recording) && !profile.toolVisible(.share))
    precondition(profile.order.filter(profile.toolVisible) == [.search, .camera, .clipboard, .pin, .more, .collapse])
    var oldOptions = try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as! [String: Any]
    oldOptions["timer"] = true
    oldOptions["timerSound"] = false
    for key in ["disableEdgeSnap", "globeWheel", "plainSnap", "hiddenTools"] { oldOptions.removeValue(forKey: key) }
    let legacyOptions = try SettingsStore.decode(JSONSerialization.data(withJSONObject: oldOptions))
    precondition(legacyOptions.splitWithOption && legacyOptions.snapWithoutShift && legacyOptions.edgeSnap)
    precondition(ToolItem.allCases.allSatisfy(legacyOptions.toolVisible))
    let exported = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyOptions)) as! [String: Any]
    precondition(exported["timer"] == nil && exported["timerSound"] == nil)
    precondition(legacyOptions.motion == profile.motion && legacyOptions.shortcuts == profile.shortcuts)
    precondition(profile.buttonTheme == .system && ButtonTheme.allCases == [.system, .graphite])
    for (appearance, dark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true),
                               (.accessibilityHighContrastAqua, false), (.accessibilityHighContrastDarkAqua, true)] {
      NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
        let theme = ButtonTheme.graphite
        let color = theme.nsColor.usingColorSpace(.sRGB)!
        precondition(abs(color.redComponent - color.blueComponent) < 0.01)
        precondition(abs(color.greenComponent - color.blueComponent) < 0.01)
        precondition((color.redComponent > 0.5) == dark)
        precondition(theme.selectedInk == (dark ? .black : .white))
        // The segmented control can render in a different appearance from
        // the one active when SwiftUI creates its foreground color.
        let text = theme.selectedText
        var environment = EnvironmentValues()
        environment.colorScheme = .light
        precondition(text.resolve(in: environment).red > 0.99)
        environment.colorScheme = .dark
        precondition(text.resolve(in: environment).red < 0.01)
      }
    }
    let glass = IslandGlass(frame: NSRect(x: 0, y: 0, width: 212, height: 93), radius: 16)
    precondition(glass.hitTest(NSPoint(x: 60, y: 60)) == nil)
    if #available(macOS 26.0, *) {
      precondition(glass.subviews.contains { $0 is NSGlassEffectView })
    }
    print("PASS · graphite foreground contrast, native glass and click-through background")
    var colors = profile
    colors.theme = .dark
    colors.buttonTheme = .graphite
    colors.save(defaults)
    precondition(SettingsStore.load(defaults) == colors)
    colors.buttonTheme = .system
    precondition(colors.theme == .dark)
    let priorData = try JSONEncoder().encode(colors)
    let priorObject = try JSONSerialization.jsonObject(with: priorData) as! [String: Any]
    precondition(priorObject["buttonTint"] == nil)
    let priorColors = try SettingsStore.decode(priorData)
    precondition(priorColors == colors && priorColors.buttonTheme == .system)
    print("PASS · two button themes, independent light/dark mode and legacy profile compatibility")
    var oldToolbar = oldOptions
    oldToolbar["order"] = ["隔空投送", "截图", "剪贴板"]
    oldToolbar["showCamera"] = false
    oldToolbar["showClipboard"] = true
    oldToolbar["showAirDrop"] = false
    var roundTrip = try SettingsStore.decode(JSONSerialization.data(withJSONObject: oldToolbar))
    precondition(roundTrip.order == [.search, .recording, .share, .camera, .clipboard, .pin, .more, .collapse])
    precondition(!roundTrip.toolVisible(.share) && !roundTrip.toolVisible(.camera) && roundTrip.toolVisible(.clipboard))
    roundTrip.setTool(.search, enabled: false)
    roundTrip.setTool(.pin, enabled: false)
    roundTrip.order.swapAt(0, 7)
    roundTrip.showToolbar = false
    roundTrip.save(defaults)
    var restoredToolbar = SettingsStore.load(defaults)
    precondition(restoredToolbar == roundTrip && !ToolItem.allCases.contains(where: restoredToolbar.toolVisible))
    restoredToolbar.showToolbar = true
    precondition(restoredToolbar.order.first == .collapse && !restoredToolbar.toolVisible(.search))
    precondition(!restoredToolbar.toolVisible(.pin) && restoredToolbar.toolVisible(.more))
    restoredToolbar.resetToolbar()
    precondition(restoredToolbar.order == ToolItem.allCases && restoredToolbar.order.filter(restoredToolbar.toolVisible) == profile.order.filter(profile.toolVisible))
    oldToolbar["order"] = ["截图", "截图", "剪贴板"]
    let duplicatedTools = try JSONSerialization.data(withJSONObject: oldToolbar)
    precondition((try? SettingsStore.decode(duplicatedTools)) == nil)
    precondition(restoredToolbar.pageDuration == 0)
    restoredToolbar.motion = true
    restoredToolbar.speed = 1.4
    precondition(restoredToolbar.pageDuration < 0.22)
    print("PASS · toolbar migration, visibility, order, reset and page animation settings")
    precondition(profile.statusActions == nil && StatusAction.standard == [.commands, .clipboard])
    var menuProfile = profile
    menuProfile.statusActions = [.groups, .recording, .cleanMemory]
    let customMenu = try SettingsStore.decode(JSONEncoder().encode(menuProfile))
    precondition(customMenu.statusActions == [.groups, .recording, .cleanMemory])
    menuProfile.statusActions = []
    let minimalMenu = try SettingsStore.decode(JSONEncoder().encode(menuProfile))
    precondition(minimalMenu.statusActions == [])
    precondition(profile.shortcuts.extra[.pinCapture]?.title == "⇧⌘X")
    precondition(profile.shortcuts.extra[.commands]?.title == "⌥⌘K")
    precondition(profile.shortcuts.extra[.split]?.title == "⌃⌥W")
    var trigger = SplitOptionTrigger()
    precondition(trigger.update(code: 63, flags: .maskSecondaryFn, visible: false) == .none)
    for option: Int64 in [58, 61] {
      precondition(trigger.update(code: option, flags: .maskAlternate, visible: false) == .arm)
      precondition(trigger.update(code: 56, flags: [.maskAlternate, .maskShift], visible: true) == .none)
      precondition(trigger.update(code: option, flags: [], visible: true) == .release)
      for flag: CGEventFlags in [.maskControl, .maskCommand, .maskShift, .maskSecondaryFn] {
        precondition(trigger.update(code: option, flags: [.maskAlternate, flag], visible: false) == .cancel)
        precondition(trigger.update(code: 59, flags: .maskAlternate, visible: false) == .none)
        precondition(trigger.update(code: option, flags: [], visible: false) == .release)
      }
    }
    precondition(trigger.update(code: 58, flags: .maskAlternate, visible: false) == .arm)
    precondition(trigger.update(code: 61, flags: .maskAlternate, visible: true) == .none)
    precondition(trigger.update(code: 58, flags: .maskAlternate, visible: true) == .none)
    precondition(trigger.update(code: 59, flags: [.maskAlternate, .maskControl], visible: true) == .cancel)
    precondition(trigger.update(code: 61, flags: .maskControl, visible: false) == .release)
    var splitProfile = profile
    precondition(!profile.splitWithOption && !profile.edgeSnap && !profile.snapWithoutShift)
    let defaultSplit = try SettingsStore.decode(JSONEncoder().encode(profile))
    precondition(defaultSplit == profile && defaultSplit.shortcuts.extra[.split] == Shortcuts.splitKey)
    splitProfile.splitWithOption = true
    splitProfile.edgeSnap = true
    let withOption = try SettingsStore.decode(JSONEncoder().encode(splitProfile))
    precondition(withOption.splitWithOption && withOption.edgeSnap && !withOption.snapWithoutShift)
    splitProfile.snapWithoutShift = true
    let withGestures = try SettingsStore.decode(JSONEncoder().encode(splitProfile))
    precondition(withGestures.splitWithOption && withGestures.snapWithoutShift && withGestures.edgeSnap)
    splitProfile.splitWithOption = false
    splitProfile.edgeSnap = false
    splitProfile.snapWithoutShift = false
    precondition(splitProfile == profile)
    print("PASS · explicit split shortcut, optional gestures, previous profiles and toolbar defaults")
    splitProfile.shortcuts.extra[.split] = nil
    splitProfile.splitGap = 8
    splitProfile.edgeSnap = false
    let splitData = try JSONEncoder().encode(splitProfile)
    precondition((try? SettingsStore.decode(splitData)) == splitProfile)
    func legacySplit(_ profile: SettingsStore) throws -> SettingsStore {
      var data = try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as! [String:Any]
      var shortcuts = data["shortcuts"] as! [String:Any]
      shortcuts.removeValue(forKey: "hasSplitPreference")
      data["shortcuts"] = shortcuts
      return try SettingsStore.decode(JSONSerialization.data(withJSONObject: data))
    }
    let splitUpgrade = try legacySplit(splitProfile)
    precondition(splitUpgrade.shortcuts.extra[.split] == Shortcuts.splitKey)
    splitProfile.shortcuts.panel = Shortcuts.splitKey
    let conflicting = try legacySplit(splitProfile)
    precondition(conflicting.shortcuts.extra[.split] == nil && conflicting.shortcuts.panel == Shortcuts.splitKey)
    var removed = profile
    removed.shortcuts.extra[.commands] = nil
    let removedData = try JSONEncoder().encode(removed)
    let preserved = try SettingsStore.decode(removedData)
    precondition(preserved.shortcuts.extra[.commands] == nil)
    var oldProfile = try JSONSerialization.jsonObject(with:removedData) as! [String:Any]
    var oldKeys = oldProfile["shortcuts"] as! [String:Any]
    oldKeys.removeValue(forKey:"hasCommandPreference")
    oldProfile["shortcuts"] = oldKeys
    let upgraded = try SettingsStore.decode(JSONSerialization.data(withJSONObject:oldProfile))
    precondition(upgraded.shortcuts.extra[.commands] == Shortcuts.commandKey)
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
    desktop.openPanel()
    precondition(model.showingLive, "Reanchoring a visible panel should preserve its page")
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
    try await checkTopReceiver(desktop, on: screen, in: scratch)
    desktop.openPanel()
    precondition(!model.showingLive && model.previewRequest != nil, "A completed drop opened the shelf")
    let firstRequest = model.previewRequest
    model.editing = true
    desktop.openPanel()
    precondition(!model.showingLive && model.previewRequest == firstRequest)
    desktop.applicationWillHide(Notification(name: NSApplication.willHideNotification))
    precondition(model.previewRequest == nil)
    desktop.applicationDidUnhide(Notification(name: NSApplication.didUnhideNotification))
    precondition(model.previewRequest != nil && model.previewRequest != firstRequest)
    desktop.hide()
    precondition(model.previewRequest == nil)
    model.draft = "保留草稿"
    desktop.openPanel()
    precondition(!model.showingLive && model.editing && model.draft == "保留草稿" && model.previewRequest != nil
      && model.previewRequest != firstRequest)
    model.showingLive = true
    desktop.hide()
    desktop.show(on: screen, forDrop: true)
    precondition(!model.showingLive && model.draft == "保留草稿")
    desktop.hide()
    desktop.show(on: screen, peek: true)
    desktop.hide()
    desktop.openPanel()
    precondition(model.showingLive, "A peek and a cancelled drop must preserve the last page")
    desktop.show(on: screen, forDrop: true)
    desktop.show(on: screen, restorePage: true)
    precondition(model.showingLive, "Cancelling a temporary drop should restore a visible panel")
    model.showingLive = false
    model.editing = false
    desktop.hide()
    model.draft = ""
    print("PASS · manual opens remember shelf, draft and Live without persisting temporary views")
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
    let settingsView = NSHostingView(rootView: PreferencesView(model: model, state: prefs) {}.isletButtonTheme())
    settingsView.frame = NSRect(x: 0, y: 0, width: 752, height: 568)
    let settingsWindow = NSWindow(contentRect: settingsView.frame, styleMask: [.titled], backing: .buffered, defer: false)
    settingsWindow.contentView = settingsView
    for pane in [SettingsPane.general, .statusMenu, .toolbar, .appearance, .commands, .shortcuts, .capture,
                 .split, .drag, .modes, .guide, .data, .disk, .configuration, .about] {
      prefs.pane = pane
      try await snap("settings-" + pane.rawValue, from: settingsView)
      if pane == .appearance {
        let original = model.profile.buttonTheme
        model.profile.buttonTheme = .graphite
        precondition(ButtonTheme.current == .graphite)
        try await snap("settings-graphite", from: settingsView)
        try await snap("welcome-graphite")
        model.profile.buttonTheme = .system
        precondition(ButtonTheme.current == .system)
        model.profile.buttonTheme = original
      }
    }
    prefs.pane = .clipboard
    try await snap("privacy-settings", from: settingsView)
    prefs.pane = .web
    try await snap("web-settings", from: settingsView)
    prefs.pane = .organizer
    try await snap("organizer-settings", from: settingsView)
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
    let live = model.live
    try await snap("live")
    for n in 1...25 { live.recordCompletion("测试 \(n)") }
    precondition(live.recent.count == 20 && !live.active && live.recent.first?.message == "测试 25")
    live.removeHistory()
    live.recordCompletion("文件整理完成", date: Date().addingTimeInterval(-181))
    live.recordCompletion("网页导出完成", date: Date().addingTimeInterval(-61))
    model.operation = .compress
    model.progress = 0.68
    try await snap("dynamic")
    model.operation = nil
    model.progress = 0
    live.removeHistory()
    precondition(live.recent.isEmpty && !live.active)
    print("PASS · activity groups, progress, timestamps, bounded history and cleanup")
    let renameFiles = try checkRename(in: scratch)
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
    if let badge = desktop.capsule, badge.isVisible, let screen = badge.screen {
      precondition(badge.frame == BriefNotice.frame(in: BriefNotice.area(on: screen)))
    }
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
      let wasEditing = model.editing
      model.editing = true
      precondition(model.canClearFromShortcut)
      var refreshed = false
      let changes = model.objectWillChange.sink { refreshed = true }
      desktop.model.notice.show("轻屿内存", for: .memory)
      precondition(desktop.model.notice.isVisible)
      first.annotate()
      precondition(!desktop.model.notice.isVisible)
      precondition(refreshed && pins.annotating && !model.canClearPage && !model.canClearFromShortcut)
      model.clearPage()
      precondition(model.draft == sample)
      refreshed = false
      first.close()
      precondition(refreshed && !pins.annotating && model.canClearFromShortcut)
      changes.cancel()
      model.editing = wasEditing
      precondition(pins.windows.count == 1 && !first.isVisible)
      pins.closeAll()
      precondition(pins.windows.isEmpty)
      print("PASS · two floating pictures, resize, copy to private pasteboard, close one and close all")
    }
    model.capture.receive(fixture, model: model)
    precondition(model.capture.image == fixture, "OCR import failed")
    precondition(model.organizer.protectedPaths().contains(fixture.standardizedFileURL.path))
    // Allow both the queue deadline and one full cold-start interval.
    let ocrDeadline = ContinuousClock.now + .seconds(60)
    while model.capture.reading && ContinuousClock.now < ocrDeadline {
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
    let ocrHistory = ClipHistory(board: isolated)
    precondition(model.capture.copyText(to: isolated))
    ocrHistory.poll()
    precondition(isolated.types?.contains(.init("org.nspasteboard.TransientType")) == true)
    precondition(ocrHistory.items.isEmpty)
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
    try WorkspaceRegressionTests.run(in: scratch)
    try checkShelfSelection(in: scratch)
    checkDragRegression()
    try checkTopDrop(in: scratch)
    try await checkShelfTransfers(in: scratch)
    try checkShakeDrop(in: scratch)
    try await checkShakeTransfer(in: scratch)
    try await checkExportRegression(in: scratch)
    try await ClipboardRegressionTests.run()
    try await checkSearchRegression(in: output)
    try await checkOCRPanelDeadlines()
    try await checkHiddenPinOCR()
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
    func key(_ code: UInt16, _ value: String, _ modifiers: NSEvent.ModifierFlags = [],
             repeating: Bool = false) {
      let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: strip.windowNumber,
        context: nil, characters: value, charactersIgnoringModifiers: value, isARepeat: repeating,
        keyCode: code)!
      strip.sendEvent(event)
    }
    print("Clipboard search field focused", strip.firstResponder is NSTextView)
    key(124, "")
    precondition(state.selectedID == history.items[1].id)
    key(123, "")
    precondition(state.selectedID == history.items[0].id)
    state.creating = true
    try await Task.sleep(for: .milliseconds(200))
    guard let nameEditor = strip.firstResponder as? NSTextView else {
      preconditionFailure("新建分组后应能直接输入名称")
    }
    nameEditor.insertText("测试", replacementRange: nameEditor.selectedRange())
    try await Task.sleep(for: .milliseconds(50))
    precondition(state.groupName == "测试" && state.query.isEmpty)
    key(36, "\r")
    try await Task.sleep(for: .milliseconds(200))
    precondition(!state.creating && strip.firstResponder is NSTextView)
    print("PASS · clipboard group field accepts typing and returns focus to search")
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
    do {
      let open = model.openCommands
      defer { model.openCommands = open }
      var files: [URL]?
      model.openCommands = { if case .files(let urls, _) = $0 { files = urls } }
      key(49, " ")
      let paths = strip.childWindows?.first(where: { $0.isVisible })?.contentView as? NSScrollView
      precondition(files == nil && clips.previewID == state.selectedID && state.query.isEmpty)
      precondition((paths?.documentView as? NSTextView)?.string == note.files.map(\.path).joined(separator: "\n"))
      key(49, " ")
      precondition(clips.previewID == nil && clips.isVisible)
    }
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
    func previewHost(_ id: UUID, line: UInt = #line) -> NSHostingView<ClipImagePreview> {
      guard let preview = strip.childWindows?.first(where: { $0.isVisible }),
        let host = preview.contentView as? NSHostingView<ClipImagePreview>
      else { fatalError("Missing image preview at line \(line), history visible=\(strip.isVisible), selected=\(state.selectedID == id), preview=\(clips.previewID == id)") }
      precondition(clips.previewID == id && state.selectedID == id && host.rootView.item.id == id)
      precondition(!preview.canBecomeKey && !preview.isKeyWindow && preview.frame.minY > frame.maxY)
      precondition(clips.containsClick(at: NSPoint(x: preview.frame.midX, y: preview.frame.midY)))
      return host
    }
    key(49, " ")
    let pictureHost = previewHost(fileID)
    precondition(state.spaceTarget?.id == fileID)
    key(124, "")
    _ = previewHost(screenshotID)
    key(123, "")
    precondition(state.spaceTarget?.id == fileID)
    _ = previewHost(fileID)
    if CommandLine.arguments.count > 1 {
      try await snap("clipboard-preview", from: pictureHost)
    }
    key(124, "")
    _ = previewHost(screenshotID)
    key(123, "")
    _ = previewHost(fileID)
    key(53, "")
    precondition(clips.previewID == nil && clips.isVisible && pictureHost.window == nil)
    precondition(state.releaseIdleThumbnails() == 0 && state.filtered.allSatisfy(\.canPreview))
    // Space during a cache rebuild must never open a text panel for an image.
    history.releaseThumbnails()
    precondition(state.filtered.first?.canPreview == false)
    key(49, " ")
    precondition(clips.previewID == nil && state.query.isEmpty)
    try await waitForPicture(fileID)
    _ = previewHost(fileID)
    key(53, "")
    try await waitForPicture(screenshotID)
    for _ in 0..<5 {
      key(49, " ")
      _ = previewHost(fileID)
      key(124, "")
      _ = previewHost(screenshotID)
      key(123, "")
      _ = previewHost(fileID)
      key(53, "")
      precondition(clips.previewID == nil && clips.isVisible)
    }
    print("PASS · image cache rebuild and repeated preview navigation")
    state.filter = nil
    state.selectedID = fileID
    key(49, " ")
    _ = previewHost(fileID)
    key(123, "")
    precondition(state.selectedID == favorite.id && clips.previewID == nil && clips.isVisible)
    do {
      // Space can inspect a link but may never launch an external app.
      let link = state.filtered.first { $0.kind == .link }!
      let useSuggestion = state.useSuggestion
      defer { state.useSuggestion = useSuggestion }
      var opened: [UUID] = []
      state.useSuggestion = { opened.append($0.id) }
      state.selectedID = fileID
      key(49, " ")
      _ = previewHost(fileID)
      key(49, " ")
      state.selectedID = link.id
      precondition(opened.isEmpty && clips.previewID == nil)
      key(49, " ")
      key(49, " ", repeating: true)
      precondition(opened.isEmpty && clips.previewID == link.id)
      key(49, " ")
      precondition(clips.previewID == nil)
    }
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
    precondition(state.marked.count == 2 && !state.canMergeSelection && state.feedback.isEmpty)
    key(36, "\r")
    precondition(clips.isVisible && state.feedback.contains("未合并") && pb.changeCount == previous)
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
    let color = history.items[0]
    let json = history.items[1]
    let unchanged = pb.changeCount
    state.selectedID = color.id
    key(49, " ")
    precondition(clips.previewID == color.id && state.query.isEmpty)
    key(49, " ", repeating: true)
    precondition(clips.previewID == color.id && pb.changeCount == unchanged)
    key(49, " ")
    precondition(clips.previewID == nil && pb.changeCount == unchanged)
    state.useSuggestion(json)
    precondition(pb.string(forType: .string) == ClipSuggestion.json.output(json.searchable))
    state.useSuggestion(color)
    precondition(pb.string(forType: .string) == "rgb(51, 170, 255)")
    do {
      let commands = state.commands
      defer { state.commands = commands }
      var requested: UUID?
      state.commands = { requested = $0.id }
      let unchanged = pb.changeCount
      state.performSpace(on: color)
      precondition(requested == nil && clips.previewID == color.id && pb.changeCount == unchanged)
      key(49, " ")
    }
    print("PASS · Space previews the focused card without opening links, running commands or changing the pasteboard")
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
    record("unrelated favorite")
    let unrelated = history.items[0]
    state.pin(unrelated)
    record("preview until expiry")
    let expiring = history.items.first { $0.id != unrelated.id }!
    let lifetime = state.lifetime
    state.lifetime = { 60 }
    state.requestPreview(expiring)
    precondition(clips.previewID == expiring.id)
    state.requestPreview(expiring, now: expiring.date.addingTimeInterval(60))
    precondition(clips.previewID == nil && state.selectedID == unrelated.id)
    state.lifetime = lifetime
    state.clear()
    print("PASS · preview expiry closes the window before automatic selection of an unrelated card")
    let longText = String(repeating: "一段长文本和代码示例\n", count: 8000) + "末尾关键字"
    record(longText)
    // This test needs two admitted records. Replacing the pasteboard while
    // a large item is being screened deliberately cancels that item.
    precondition(history.isScreening && history.items.isEmpty)
    for _ in 0..<500 where history.isScreening { try await Task.sleep(for: .milliseconds(10)) }
    precondition(!history.isScreening && history.items.count == 1 && history.items[0].searchable == longText)
    record("短句")
    state.query = "短句"
    precondition(state.searchingHistory)
    state.query = "末尾关键字"
    for _ in 0..<100 where state.searchingHistory { try await Task.sleep(for: .milliseconds(20)) }
    precondition(!state.searchingHistory && state.filtered.count == 1)
    let longCard = state.filtered[0]
    precondition(state.cardTitle(longCard).contains("末尾关键字") && state.selectedID == longCard.id)
    key(125, "")
    do {
      let open = model.openCommands
      defer { model.openCommands = open }
      var requested: String?
      model.openCommands = { requested = $0?.text }
      key(49, " ")
      precondition(requested == nil && clips.previewID == longCard.id)
    }
    let scroll = strip.childWindows?.first(where: { $0.isVisible })?.contentView as? NSScrollView
    precondition(clips.previewID == longCard.id && (scroll?.documentView as? NSTextView)?.string == longText)
    key(53, "")
    precondition(clips.previewID == nil && clips.isVisible)
    state.remove(longCard)
    precondition(state.canUndoRemoval)
    clips.dismiss()
    precondition(state.canUndoRemoval && !state.searchingHistory)
    clips.toggle()
    key(6, "z", .command)
    precondition(history.items.contains { $0.id == longCard.id })
    state.remove(longCard)
    precondition(state.canUndoRemoval)
    clips.stop()
    precondition(!state.canUndoRemoval)
    print("PASS · undo across dismissal, group restoration, latest search, full text preview and stop cleanup")
    print("PASS · clipboard keyboard select all, protected search editing, confirm/cancel batch, and single delete")
    print("PASS · bottom clipboard, search, filters, arrows, return, quick pick and escape")
    let pdf = try await Worker.process(
      .pdf, urls: model.entries.map(\.url), text: "", limit: 0, root: scratch
    ) { _ in }
    model.add(pdf.files)
    precondition(model.actions.contains(.pdf) && !model.actions.contains(.clean))
    try await snap("mixed")
    desktop.show()
    do {
      let previous = model.profile.size
      model.profile.size = .compact
      model.selectFile(model.entries[0].id)
      model.selectFile(model.entries[1].id, modifiers: .command)
      precondition(model.transferURLs.count == 2 && model.actions.contains(.jpg))
      try await snap("selected-compact")
      model.outcome = pdf
      try await snap("result-compact")
      model.outcome = nil
      model.deselectFiles()
      model.profile.size = previous
    }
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
    let originalSize = model.profile.size
    model.profile.size = .compact
    try await snap("pack-compact")
    model.profile.size = originalSize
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
    try await WorkspaceRegressionTests.checkArchiveCommand(desktop, archives: packed.files, in: scratch)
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
    try await checkEdgeLayout(desktop)
    print(
      "PASS · clipboard text/files/image, QR round trip, Markdown, mixed list, PDF, results and reset"
    )
  }
}

extension IslandTests {
  static func checkShakeDrop(in scratch: URL) throws {
    guard let screen = NSScreen.main else { preconditionFailure("Missing display for shake drop") }
    let defaults = UserDefaults.standard
    let saved = ["Islet.interface.v1", "showInFullScreen", "capsuleEnabled", "fixedScreen", "quietApps"]
      .map { ($0, defaults.object(forKey: $0)) }
    defer { for (key, value) in saved { defaults.set(value, forKey: key) } }

    let desktop = Desktop()
    let model = desktop.model
    desktop.panel = IslandPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
    desktop.panel.model = model
    desktop.fullScreenFixture = screen
    model.notice.desktop = desktop
    defer { model.notice.dismiss() }
    func finishDrag() {
      desktop.shakePanel?.orderOut(nil)
      desktop.sensors.forEach { $0.orderOut(nil) }
      desktop.endTracking()
    }
    defer {
      finishDrag()
      desktop.capsule?.orderOut(nil)
      desktop.panel.orderOut(nil)
    }
    var profile = SettingsStore()
    profile.automatic = true
    profile.shakeEnabled = true
    profile.sensitivity = 0
    profile.motion = false
    model.profile = profile
    model.quietApps = [:]
    model.fixedScreen = screen.isletID
    model.capsuleEnabled = true
    model.error = "Badge fixture"
    desktop.installBadge()
    let strip = TopDropTarget.strip(in: screen.frame, size: model.cardSize)
    model.avoidFullScreen = false
    desktop.refreshBadge()
    precondition(desktop.capsule?.isVisible == true)
    desktop.armSensors()
    let sensor = desktop.sensors.first { $0.frame.contains(NSPoint(x: strip.midX, y: strip.midY)) }
    precondition((sensor?.contentView as? DropArea)?.compact == false)
    finishDrag()

    model.avoidFullScreen = true
    desktop.refreshBadge()
    precondition(desktop.capsule?.isVisible == false)
    func shake(at y: CGFloat) {
      let generation = desktop.dragGeneration
      // The first stroke ends when the drag pasteboard finally changes.
      let offsets: [CGFloat] = [0, 10, 20, 30, 12, -6, 3, 12, 15]
      for (i, x) in offsets.enumerated() {
        let point = NSPoint(x: screen.frame.midX + x, y: y)
        desktop.sampleDrag(at: point, generation: i < 3 ? generation : generation + 1, now: Double(i) / 90)
        precondition(desktop.dragActive == (i >= 3))
        precondition(!desktop.panel.isVisible && !desktop.temporary)
        if i < 3 || !model.shakeEnabled { precondition(desktop.shakePanel == nil) }
      }
      // Other displays may still have automatic receivers.
      precondition(!desktop.sensors.contains { $0.frame.contains(NSPoint(x: strip.midX, y: strip.midY)) })
    }
    model.shakeEnabled = false
    shake(at: strip.midY)
    finishDrag()
    model.shakeEnabled = true
    shake(at: screen.frame.midY)
    precondition(desktop.shakePanel?.isVisible == true)
    finishDrag()
    shake(at: strip.midY)
    guard let receiver = desktop.shakePanel, receiver.isVisible, let area = receiver.contentView as? DropArea
    else { preconditionFailure("A full-screen top edge must still accept an explicit shake") }
    func containsScroll(_ view: NSView) -> Bool {
      view is NSScrollView || view is NSScroller || view.subviews.contains(where: containsScroll)
    }
    area.layoutSubtreeIfNeeded()
    precondition(area.compact && !containsScroll(area))
    precondition(area.bounds.size == receiver.frame.size)
    precondition(!area.subviews.isEmpty && area.subviews.allSatisfy { $0.frame == area.bounds })
    precondition(area.shakeAnimation?.enabled == false)
    let motion = ShakeAnimation(enabled: true)
    let now = ProcessInfo.processInfo.systemUptime
    let phase = motion.phase(at: now)
    let steady = motion.phase(at: now + 0.1)
    motion.target(model.groupName, now: now)
    precondition(motion.phase(at: now) == phase && motion.phase(at: now + 0.1) > steady)
    motion.accept(group: model.groupName, total: 1, duplicates: 0, now: now)
    precondition(motion.collapse(at: now) == 0 && motion.collapse(at: now + 0.3) == 1)
    precondition(motion.collapseDuration == 0.26 && area.shakeAnimation?.collapseDuration == 0)
    let url = scratch.appendingPathComponent("shake-\(UUID().uuidString).txt")
    try Data("shake".utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    precondition(board.writeObjects([url as NSURL]))
    let drag = FixtureDrag(board)
    model.switchGroup("投送测试")
    precondition(area.shakeAnimation?.prompt == .waiting)
    precondition(area.draggingEntered(drag) == .copy && !model.hover)
    precondition(area.shakeAnimation?.prompt == .targeted(group: "投送测试"))
    desktop.tracking = Timer(timeInterval: 1, repeats: false) { _ in }
    let outside = NSPoint(x: screen.frame.minX, y: screen.frame.minY)
    desktop.releaseDrag(at: outside, now: 20)
    desktop.releaseDrag(at: outside, now: 20.4)
    precondition(desktop.tracking != nil && desktop.shakePanel === receiver && area.receivingExternalDrag)
    desktop.resumeDrag(generation: desktop.dragGeneration)
    model.isChoosing = true
    precondition(area.draggingUpdated(drag).isEmpty && area.shakeAnimation?.prompt == .waiting)
    model.isChoosing = false
    precondition(area.draggingUpdated(drag) == .copy && area.shakeAnimation?.targeted == true)
    area.draggingExited(drag)
    precondition(area.shakeAnimation?.prompt == .waiting)
    precondition(area.draggingEntered(drag) == .copy)
    precondition(area.prepareForDragOperation(drag) && area.performDragOperation(drag))
    precondition(desktop.dropCommitted && model.files == [url])
    precondition(model.notice.kind == .drop && model.notice.isVisible)
    area.draggingEnded(drag)
    precondition(area.shakeAnimation?.acceptedAt != nil && receiver.ignoresMouseEvents)
    precondition(area.shakeAnimation?.collapse(at: ProcessInfo.processInfo.systemUptime) == 1)
    precondition(area.shakeAnimation?.prompt == .accepted(group: "投送测试", total: 1, duplicates: 0))

    func repeatDrop() -> ShakePrompt? {
      let next = DropArea(model: model, sensor: true)
      next.installShakeBadge(size: area.bounds.size)
      precondition(next.draggingEntered(drag) == .copy)
      precondition(next.prepareForDragOperation(drag) && next.performDragOperation(drag))
      return next.shakeAnimation?.prompt
    }
    precondition(repeatDrop() == .accepted(group: "投送测试", total: 1, duplicates: 1))
    board.clearContents()
    precondition(board.writeObjects([url as NSURL, "alpha" as NSString, "beta" as NSString]))
    precondition(repeatDrop() == .accepted(group: "投送测试", total: 3, duplicates: 1))
    precondition(model.files == [url] && model.draft == "alpha\nbeta")
    print("PASS · full-screen shake drop, delayed drag confirmation and passive receiver suppression")
  }

  static func checkSearchFocusLoss(_ commands: CommandPalette) async throws {
    // A delayed resignation for a previous window must never close its replacement.
    guard let previous = commands.preparePanel(nil) else {
      preconditionFailure("Could not start the previous command session")
    }
    commands.close()
    commands.toggle(nil)
    guard let panel = commands.window else { preconditionFailure("Command panel did not open") }
    defer { commands.close() }
    commands.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: previous))
    precondition(commands.window === panel && panel !== previous)

    // An AppKit field editor can be installed before the window is key.
    // Never request focus again here. A real focus loss should close the panel.
    let deadline = ContinuousClock.now + .seconds(2)
    while commands.window === panel && (!panel.isKeyWindow || !(panel.firstResponder is NSTextView))
      && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    precondition(commands.window === panel && panel.isKeyWindow && panel.firstResponder is NSTextView,
                 "Command focus requires an unlocked desktop. desktop=\(MemorySessionMonitor.currentSession) "
                 + "session=\(commands.window === panel) key=\(panel.isKeyWindow) "
                 + "editor=\(panel.firstResponder is NSTextView)")
    commands.query = "设置"
    precondition(commands.searching && commands.rows.count >= SettingsPane.allCases.count)
    let other = EditorPanel(contentRect: CGRect(x: -12000, y: -12000, width: 10, height: 10),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    defer { other.orderOut(nil) }
    other.makeKeyAndOrderFront(nil)
    let dismissal = ContinuousClock.now + .seconds(2)
    while commands.window === panel && ContinuousClock.now < dismissal {
      try await Task.sleep(for: .milliseconds(20))
    }
    precondition(commands.window == nil && !commands.searching && commands.rows.isEmpty
                 && commands.query.isEmpty, "Losing focus must close the panel and cancel search")
    try await Task.sleep(for: .milliseconds(160))
    precondition(commands.window == nil && commands.rows.isEmpty && !commands.searching,
                 "A dismissed search must never repopulate the panel")
    print("PASS · real field editor focus, dismissal during first search and stale result cancellation")
  }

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
    model.selectFile(model.entries[12].id, modifiers: .shift)
    precondition(model.activeURLs == [files[12], files[13]])
    try await snap("file-selection")
    model.selectFile(model.entries[13].id)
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
  static func checkRename(in dir: URL) throws -> [URL] {
    let model = Model()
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
    print("PASS · Rename preview, rollback, collision, stale input and undo")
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
    try await ClipboardRegressionTests.waitForRestore(wrong)
    precondition(!message.isEmpty && blocked.history.items.isEmpty && !wrong.flush())
    wrong.stop()
    let untouched = try Data(contentsOf: index)
    precondition(untouched == sealed)
    let (valid, expiredGroups) = try store().load(lifetime: 600, now: .distantFuture)
    precondition(valid.count == 1 && valid[0].0.id == text.id && expiredGroups[0].members == [text.id])
    let restored = fresh()
    let next = ClipBackup(store: store())
    next.start(restored, enabled: true)
    try await ClipboardRegressionTests.waitForRestore(next)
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
