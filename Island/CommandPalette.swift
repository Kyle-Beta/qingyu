import Combine
import SwiftUI

private final class CommandWindow: NSPanel {
  weak var palette: CommandPalette?
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.modifierFlags.contains(.command),
      (firstResponder as? NSTextView)?.hasMarkedText() != true,
      palette?.handle(event) == true
    {
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, (firstResponder as? NSTextView)?.hasMarkedText() != true,
      palette?.handle(event) == true
    {
      return
    }
    super.sendEvent(event)
  }
  override func cancelOperation(_ sender: Any?) { palette?.back() }
}

@MainActor
final class CommandPalette: NSObject, ObservableObject, NSWindowDelegate {
  unowned let desktop: Desktop
  var model: Model { desktop.model }
  private(set) var window: NSPanel?
  private var task: Task<Void, Never>?
  private(set) var previewTask: Task<Void, Never>?
  private var targetGroupUpdates: AnyCancellable?
  @Published private(set) var fileAction: Task<Void, Never>? {
    didSet { if fileAction == nil { targetGroupUpdates = nil } }
  }
  private var previewFile: ClipImages.FileSource?
  @Published var thumbnail: NSImage?
  private var picking = false
  private var available = PaletteItem.catalog
  private var label = ""
  private var frame = NSRect.zero
  private let unified = UnifiedSearch()
  private var searchTask: Task<Void, Never>?
  // The result may expire while a command is being chosen. Keep its revision,
  // never a row number or a snapshot of the clipboard or OCR results.
  private struct SearchPosition {
    let scope: SearchScope
    let query: String
    let selection: CommandRoute?
  }
  private var previousSearch: SearchPosition?
  private var pendingSelection: CommandRoute?
  private var loadingContent = false
  private var selectedRoute: CommandRoute? { rows.indices.contains(index) ? rows[index].route : nil }
  private var captureUpdates: AnyCancellable?
  private var clipUpdates: AnyCancellable?
  private var pinUpdates: AnyCancellable?
  @Published private(set) var searching = false
  @Published var scope: SearchScope = .all { didSet { if scope != oldValue { searchChanged() } } }
  @Published var query = "" { didSet { if query != oldValue { searchChanged() } } }
  @Published var input: CommandInput?
  @Published var rows: [PaletteItem] = []
  @Published var index = 0
  @Published var feedback = ""
  @Published var aiTask: String?
  @Published var sending = false
  @Published var answer = ""
  @Published var favorites: [String] = []
  private var recent: [String] = []
  private(set) var service: CommandAI?
  private var checkedInput: CommandAI.Input?
  private static func enabled(_ flag: String) -> Bool {
    UserDefaults.standard.object(forKey: "commands." + flag) as? Bool ?? true
  }
  static var smart: Bool { enabled("smart") }
  var heading: String {
    if scope == .assistant { return service?.model ?? "AI" }
    if input != nil { return Self.smart ? label + " · 推荐操作" : "可用操作" }
    return query.isEmpty && scope == .all ? "常用项目" : "搜索结果"
  }
  func section(_ row: PaletteItem) -> String {
    guard input == nil && query.isEmpty else { return "" }
    if favorites.contains(row.id) && Self.enabled("favorites") { return "收藏" }
    return recent.contains(row.id) ? "最近使用" : ""
  }
  init(_ desktop: Desktop) {
    self.desktop = desktop
    super.init()
    Self.removeRetiredCommands(from: .standard)
    desktop.model.releaseIdleSearchCache = { [weak self] in
      // A visible OCR row still needs the original result ID to resolve Return.
      guard let self, self.window == nil else { return 0 }
      return self.unified.releaseRecognitions()
    }
  }

  func captureResultChanged() {
    if window != nil, input == nil {
      refresh()
      // Return must not execute a replacement row before the user selects it.
      index = -1
    }
    feedback = "截图文字已变化，请重新选择"
  }

  // Keep existing command ordering and intentionally empty favorites.
  static func removeRetiredCommands(from defaults: UserDefaults) {
    for key in ["commands.stars", "commands.history"] {
      guard let saved = defaults.stringArray(forKey: key) else { continue }
      let commands = saved.filter { !$0.hasPrefix("app|") && $0 != "番茄钟" }
      if commands.count != saved.count { defaults.set(commands, forKey: key) }
    }
  }

  func toggle(_ content: CommandInput?) {
    if picking { return }
    if window != nil {
      close()
      return
    }
    guard let w = preparePanel(content) else { return }
    w.alphaValue = model.motion ? 0 : 1
    w.makeKeyAndOrderFront(nil)
    if model.motion {
      NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.15
        w.animator().alphaValue = 1
      }
    }
  }

  // Construct the search session and its view separately from taking keyboard focus.
  func preparePanel(_ content: CommandInput?) -> NSPanel? {
    guard window == nil, !picking, !model.isChoosing, !model.sharing, !model.translating, !model.capture.selecting,
      let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
        ?? NSScreen.main
    else { return nil }
    desktop.clips.dismiss()
    if desktop.panel.isVisible && !model.pinned { desktop.hide() }
    frame = screen.visibleFrame
    favorites = UserDefaults.standard.stringArray(forKey: "commands.stars") ?? ["剪贴板历史", "截图识别文字"]
    recent =
      Self.enabled("recent")
      ? UserDefaults.standard.stringArray(forKey: "commands.history") ?? [] : []
    service = CommandAI.saved
    load(content)
    let w = CommandWindow(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    w.title = "统一搜索"
    w.palette = self
    w.delegate = self
    w.isOpaque = false
    w.backgroundColor = .clear
    w.level = .popUpMenu
    w.hidesOnDeactivate = false
    w.hasShadow = true
    w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    window = w
    // Expiry or a removal can also happen after the last search batch.
    // Remove obsolete rows without restarting OCR or shifting the selection.
    clipUpdates = desktop.clips.state.history.$items.dropFirst().sink { [weak self] items in
      guard let self, self.input == nil, self.scope == .clips || self.scope == .all else { return }
      let live = Set(items.map(\.searchRevision))
      self.removeHits(in: .clips) { id in
        guard let revision = UUID(uuidString: id) else { return true }
        return !live.contains(revision)
      }
    }
    pinUpdates = model.capture.pictures.invalidatedSearch.sink { [weak self] previous in
      self?.removeHits(in: .pins) { $0 == previous.uuidString }
    }
    captureUpdates = model.capture.$text.dropFirst().sink { [weak self] _ in
      guard let self, self.input == nil,
        self.scope == .captures || (self.scope == .all && !self.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      else { return }
      // Published sends before textID changes. Invalidate the active OCR result
      // immediately, and let the async search restore other rows by stable ID.
      if self.rows.indices.contains(self.index),
        self.rows[self.index].route == .local(.captures, self.model.capture.textID.uuidString)
      {
        self.index = -1
        self.feedback = "截图文字已变化，请重新选择"
      }
      self.refresh(preservingSelection: true)
    }
    resize()
    let host = NSHostingView(rootView: CommandView(state: self, recorder: model.screenRecorder).isletButtonTheme())
    host.sizingOptions = []
    let panel = NSView(frame: NSRect(origin: .zero, size: w.frame.size))
    panel.addGlass(radius: 18)
    host.frame = panel.bounds
    host.autoresizingMask = [.width, .height]
    panel.addSubview(host)
    w.contentView = panel
    return w
  }

  private func removeHits(in scope: SearchScope, where removed: (String) -> Bool) {
    let remaining = rows.filter { item in
      guard case .local(let source, let id) = item.route, source == scope else { return true }
      return !removed(id)
    }
    guard remaining.count != rows.count else { return }
    let selected = rows.indices.contains(index) ? rows[index].id : nil
    rows = remaining
    if let selected {
      index = rows.firstIndex { $0.id == selected } ?? -1
      if index < 0 { feedback = "内容已移除，请重新搜索" }
    }
    resize()
  }

  func windowDidResignKey(_ notification: Notification) {
    if !picking, let w = notification.object as? NSWindow, w === window { close() }
  }
  func close() {
    captureUpdates = nil
    clipUpdates = nil
    pinUpdates = nil
    task?.cancel()
    task = nil
    previewTask?.cancel()
    previewTask = nil
    cancelFileAction()
    previewFile = nil
    thumbnail = nil
    let w = window
    window = nil
    w?.delegate = nil
    w?.orderOut(nil)
    w?.contentView = nil
    aiTask = nil
    sending = false
    answer = ""
    input = nil
    checkedInput = nil
    previousSearch = nil
    pendingSelection = nil
    scope = .all
    query = ""
    searchTask?.cancel()
    searchTask = nil
    searching = false
    rows = []
    feedback = ""
  }
  private func cancelFileAction() {
    guard let fileAction else { return }
    fileAction.cancel()
    self.fileAction = nil
    feedback = ""
  }

  func back() {
    if fileAction != nil {
      cancelFileAction()
    } else if aiTask != nil {
      task?.cancel()
      task = nil
      aiTask = nil
      answer = ""
      sending = false
      feedback = ""
      resize()
    } else if !query.isEmpty {
      query = ""
    } else if input != nil {
      load(nil)
    } else if scope != .all {
      scope = .all
    } else {
      close()
    }
  }

  func process(_ content: CommandInput, from route: CommandRoute? = nil) {
    if window != nil, input == nil {
      previousSearch = SearchPosition(scope: scope, query: query, selection: route ?? selectedRoute ?? pendingSelection)
    }
    load(content)
  }

  func load(_ content: CommandInput?) {
    cancelFileAction()
    previewFile = nil
    let position = content == nil ? previousSearch : nil
    if content == nil { previousSearch = nil }
    loadingContent = true
    input = content
    scope = position?.scope ?? .all
    query = position?.query ?? ""
    loadingContent = false
    previewTask?.cancel()
    previewTask = nil
    thumbnail = nil
    let payload: ClipPayload?
    switch content {
    case .image(let data, let type, _): payload = .image(data, type: type.rawValue)
    case .files(let urls, let origin) where urls.count == 1 && ClipImages.candidate(urls[0]):
      payload = nil
      if origin.isCurrent(urls, in: desktop),
        let source = CommandImageSource.images(urls, origin: origin, kinds: [.image], scratch: model.scratch).first
      {
        previewTask = Task { [weak self] in
          guard let (result, checked) = await source.preview(), !Task.isCancelled, let self,
            origin.isCurrent(urls, in: self.desktop), origin.bind([source.url.standardizedFileURL: checked])
          else { return }
          self.previewFile = checked.file
          self.thumbnail = NSImage(cgImage: result.image, size: .zero)
        }
      }
    default: payload = nil
    }
    if let payload {
      previewTask = Task { [weak self] in
        guard let result = await ClipImages.shared.load(payload, maxPixel: 96), !Task.isCancelled
        else { return }
        self?.thumbnail = NSImage(cgImage: result.image, size: .zero)
      }
    }
    if let text = content?.text, service != nil {
      checkedInput = try? CommandAI.Input(text, reusing: checkedInput)
    } else {
      checkedInput = nil
    }
    if let content {
      (label, available) = PaletteItem.context(content, smart: Self.smart, checked: checkedInput)
    } else {
      available = PaletteItem.catalog
    }
    refresh(restoring: position)
  }

  private func searchChanged() {
    guard !loadingContent else { return }
    cancelFileAction()
    refresh()
  }

  private func matchingCommands() -> [PaletteItem] {
    guard input != nil || scope == .all || scope == .commands else { return [] }
    let priority = (Self.enabled("favorites") ? favorites : []) + recent
    let items: [PaletteItem]
    if input == nil, model.activeEntries.count == 1 {
      // A bare file command uses this shelf. Don't offer batch-only reports
      // for one document, even when it was starred or recently used.
      items = available.filter { item in
        switch item.route {
        case .process(let action) where [.stats, .duplicates, .pdf].contains(action):
          return model.fileRecommendation.allows(action)
        default: return true
        }
      }
    } else {
      items = available
    }
    if query.isEmpty && input == nil {
      var seen = Set<String>()
      return (priority.compactMap { name in items.first { $0.id == name } } + items).filter
      { seen.insert($0.id).inserted }
    }
    return PaletteItem.search(items, query: query, pinyin: Self.enabled("pinyin"), preferred: priority)
  }

  private func showRows(_ results: [PaletteItem], keepingSelection: Bool = true) {
    // A result can arrive in a later OCR batch. Explicit navigation wins over
    // the outstanding selection, and Return stays inactive until a match.
    if keepingSelection, let selectedRoute { pendingSelection = selectedRoute }
    rows = results
    if let target = pendingSelection {
      index = rows.firstIndex { $0.route == target } ?? -1
      if index >= 0 { pendingSelection = nil }
    }
    resize()
  }

  private func finishSearch() {
    if let pendingSelection {
      if case .local(.captures, _) = pendingSelection {
        feedback = "截图文字已变化，请重新选择"
      } else {
        feedback = "原结果已变化，请重新选择"
      }
      self.pendingSelection = nil
    }
    searching = false
  }

  private func refresh(preservingSelection: Bool = false, restoring position: SearchPosition? = nil) {
    searchTask?.cancel()
    searching = false
    if !preservingSelection {
      feedback = ""
      pendingSelection = position?.selection
      index = position == nil ? 0 : -1
    }
    if scope == .assistant && service != nil {
      showRows(CommandAI.tasks.map { PaletteItem(.ai($0), "AI " + $0, "sparkles") },
               keepingSelection: preservingSelection)
      finishSearch()
      return
    }
    let commands = matchingCommands()
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard window != nil, input == nil, scope != .commands,
      scope != .all || !term.isEmpty else {
      showRows(commands, keepingSelection: preservingSelection)
      finishSearch()
      return
    }
    searching = true
    if !preservingSelection { showRows(commands, keepingSelection: false) }
    searchTask = Task { [weak self] in
      if position == nil { try? await Task.sleep(for: .milliseconds(100)) }
      guard !Task.isCancelled, let self, self.window != nil else { return }
      await unified.find(term, scope: scope, desktop: desktop) { local in
        guard !Task.isCancelled else { return }
        guard self.scope == .all else {
          self.showRows(local)
          return
        }
        var kinds = Set<SearchScope>()
        var first = [PaletteItem]()
        var rest = [PaletteItem]()
        for row in local {
          if case .local(let kind, _) = row.route, kinds.insert(kind).inserted {
            first.append(row)
          } else {
            rest.append(row)
          }
        }
        let leading = commands.prefix(3)
        var results = Array(leading) + first + Array(commands.dropFirst(leading.count)) + rest
        results.append(.init(.useText, "处理输入的文字", "text.cursor"))
        self.showRows(results)
      }
      guard !Task.isCancelled else { return }
      finishSearch()
    }
  }

  private func resize() {
    guard let window else { return }
    let height =
      aiTask == nil
      ? CommandView.height(rows: rows.count, hasInput: input != nil) : 398
    let size = NSSize(width: min(600, frame.width - 32), height: min(height, frame.height - 24))
    let top = frame.maxY - max(12, (frame.height - 514) * 0.32)
    window.setFrame(
      NSRect(
        x: frame.midX - size.width / 2, y: top - size.height, width: size.width, height: size.height
      ).integral, display: true)
  }

  func star(_ item: PaletteItem) {
    guard input == nil, item.canStar else { return }
    if favorites.contains(item.id) {
      favorites.removeAll { $0 == item.id }
    } else {
      favorites.append(item.id)
    }
    UserDefaults.standard.set(favorites, forKey: "commands.stars")
    refresh()
    index = rows.firstIndex(where: { $0.id == item.id }) ?? 0
  }

  func handle(_ event: NSEvent) -> Bool {
    let mods = event.modifierFlags.intersection(Shortcut.mask)
    if event.keyCode == 53 {
      back()
      return true
    }
    if mods == .command, event.keyCode == 43 {
      close()
      desktop.preferences.show(pane: .commands)
      return true
    }
    if mods == .command && event.keyCode == 8 {
      if let editor = window?.firstResponder as? NSTextView, editor.selectedRange().length > 0 {
        return false
      }
      if !answer.isEmpty {
        copy(answer)
        return true
      }
      if let text = input?.text, rows.indices.contains(index), rows[index].route == .convert,
        let value = ClipSuggestion.classify(text)?.output(text)
      {
        copy(value)
        return true
      }
      return false
    }
    if aiTask != nil {
      if event.keyCode == 36 && !event.isARepeat {
        if !answer.isEmpty { copy(answer) } else if !sending { send() }
        return true
      }
      return false
    }
    if mods == .command {
      switch event.keyCode {
      case 38 where service != nil && input == nil:
        scope = .assistant
        return true
      case 9:
        if scope == .assistant { return false }
        cancelFileAction()
        if let content = CommandInput.read(desktop.clips.state.history.board) {
          process(content)
        } else {
          feedback = "请粘贴文字、图片或一组本地文件"
        }
        return true
      case 2:
        if rows.indices.contains(index) { star(rows[index]) }
        return true
      default:
        if let number = Int(event.charactersIgnoringModifiers ?? ""), (1...9).contains(number),
          rows.count >= number
        {
          if !event.isARepeat { execute(rows[number - 1]) }
          return true
        }
      }
    }
    if mods.isEmpty && [125, 126].contains(event.keyCode) {
      cancelFileAction()
      if !rows.isEmpty {
        let down = event.keyCode == 125
        if index < 0 {
          index = down ? 0 : rows.count - 1
          feedback = ""
        } else {
          index = (index + rows.count + (down ? 1 : -1)) % rows.count
        }
      }
      return true
    }
    if (mods.isEmpty || mods == .command) && [36, 76].contains(event.keyCode) {
      if !event.isARepeat, rows.indices.contains(index) {
        execute(rows[index], keep: mods == .command)
      }
      return true
    }
    return false
  }

  func copy(_ value: String) {
    desktop.clips.state.history.board.clearContents()
    feedback = desktop.clips.state.history.board.setString(value, forType: .string) ? "已复制" : "复制失败"
  }

  func send() {
    guard !sending, let service, let text = input?.text, let aiTask,
      let checkedInput, checkedInput.matches(text) else { return }
    feedback = ""
    sending = true
    task = Task { [weak self] in
      do {
        let value = try await service.run(checkedInput, task: aiTask)
        guard !Task.isCancelled else { return }
        self?.answer = value
      } catch {
        guard !Task.isCancelled else { return }
        self?.feedback = (error as? IslandError)?.message ?? "连接失败，请检查网络和服务地址。"
      }
      self?.sending = false
    }
  }

  func hasTextActions(_ item: PaletteItem) -> Bool {
    guard service != nil, case .local(let kind, let id) = item.route else { return false }
    if kind == .captures { return AIAvailability.shared.ready }
    if kind == .clips,
      let revision = UUID(uuidString: id),
      let card = desktop.clips.state.history.items.first(where: { $0.searchRevision == revision }),
      case .text = card.payload
    {
      return true
    }
    return false
  }
  func processTextResult(_ item: PaletteItem, task: String) {
    guard case .local(let kind, let key) = item.route else { return }
    unified.execute(kind, key: key, in: self, process: true, ai: task)
  }

  func startAI(_ text: String, task: String, from route: CommandRoute? = nil) -> String? {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "请先输入或选择文字" }
    let checked: CommandAI.Input
    do { checked = try CommandAI.Input(text, reusing: checkedInput) }
    catch { return error.localizedDescription }
    guard let current = CommandAI.saved else { return "请先在轻屿设置的统一搜索中配置 AI 服务。" }
    guard !sending, !picking else { return "请先结束当前操作。" }
    if aiTask != nil { back() }
    checkedInput = checked
    if window == nil {
      toggle(.text(text))
    } else {
      service = current
      if let route { process(.text(text), from: route) } else { load(.text(text)) }
    }
    guard window != nil, service == current else {
      checkedInput = nil
      return "当前无法打开统一搜索，请稍后重试。"
    }
    aiTask = task
    window?.makeKeyAndOrderFront(nil)
    resize()
    send()
    return nil
  }

  func execute(_ item: PaletteItem, keep: Bool = false) {
    guard fileAction == nil else { return }
    let content = input
    // Keyboard shortcuts can invoke an action even while its button is disabled.
    if item.route == .record, !StatusAction.recording.enabled(model.screenRecorder.phase) { return }
    if item.route == .cleanMemory, model.memoryCleanup.running { return }
    if item.route == .memoryOverview, !model.canOpenMemoryOverview {
      feedback = "请先结束当前操作"
      return
    }
    if [.draft, .group, .pick, .folder, .capture, .pin].contains(item.route)
      && !model.canSwitchGroup
    {
      feedback = "请先结束岛内的当前操作"
      return
    }
    switch item.route {
    case .local(let kind, let key):
      unified.execute(kind, key: key, in: self, process: keep)
      return
    case .useText:
      process(.text(query), from: item.route)
      return
    case .ai(let name):
      if scope == .assistant {
        if let error = startAI(query, task: name) { feedback = error }
        return
      }
      guard let text = input?.text else { return }
      if let error = startAI(text, task: name) { feedback = error }
      return
    case .convert:
      guard let text = content?.text, let tip = ClipSuggestion.classify(text) else { return }
      if let opened = tip.openTarget() {
        if opened { close() } else { feedback = "无法打开目标" }
      } else if let value = tip.output(text) {
        copy(value)
      }
      return
    default: break
    }
    if PaletteItem.catalog.contains(where: { $0.route == item.route }) { remember(item) }
    switch item.route {
    case .pause:
      desktop.clips.state.toggleRecording()
      feedback = model.recordClips ? "记录已开启" : "记录已暂停"
    case .scene(let scene):
      model.profile.scene = scene
      feedback = scene.rawValue + "模式"
    case .pictures: desktop.togglePictures()
    case .ocr, .rename, .collect, .share, .process:
      routeContent(item.route, content)
      return
    default:
      close()
      switch item.route {
      case .split(let layout): desktop.split.show(layout)
      case .settings(let pane): desktop.preferences.show(pane: pane)
      case .clips: desktop.openClips()
      case .capture: desktop.takeScreenshot()
      case .pin: desktop.pinScreenshot()
      case .pinClipboard: desktop.pinClipboard()
      case .restore: desktop.restorePicture()
      case .manage: model.capture.pictures.showGroupManager()
      case .record: desktop.runStatusAction(.recording)
      case .memoryOverview: model.openMemoryOverview()
      case .cleanMemory: desktop.runStatusAction(.cleanMemory)
      case .live:
        desktop.show()
        model.showingMemory = false
        model.showingLive = true
      case .shelf:
        desktop.show()
        model.showingLive = false
      case .draft:
        desktop.show()
        model.editing = true
      case .pick: desktop.pickFiles()
      case .folder:
        desktop.show()
        model.choose(true)
      case .group:
        desktop.show()
        if model.canSwitchGroup { model.newGroup() }
      default: break
      }
      return
    }
    if !keep { close() }
  }

  private func remember(_ item: PaletteItem) {
    guard Self.enabled("recent") else { return }
    recent = Array(([item.id] + recent.filter { $0 != item.id }).prefix(6))
    UserDefaults.standard.set(recent, forKey: "commands.history")
  }

  func copyHistoryItem(_ card: ClipItem) {
    guard fileAction == nil else { return }
    let history = desktop.clips.state.history
    guard let transfer = ClipImageTransfer([card], model: model, history: history) else {
      feedback = "无法确认原图，请重新复制"
      return
    }
    guard !transfer.images.isEmpty else {
      if history.write(card) { close() } else { feedback = "复制失败" }
      return
    }
    checkImages(transfer.images, rendered: nil, pendingWrite: transfer.pendingWrite) { palette, _ in
      let history = palette.desktop.clips.state.history
      guard let current = transfer.currentItems(in: history, lifetime: palette.model.clipLifetime) else {
        palette.feedback = "剪贴板已变化，请重新选择"
        return
      }
      switch history.write(current, pending: transfer.pendingWrite) {
      case .copied: palette.close()
      case .changed: palette.feedback = "剪贴板已变化，请重新选择"
      case .failed: palette.feedback = "复制失败"
      }
    }
  }

  private func checkImages(_ images: [CommandImageSource], rendered: ClipImages.FileSource?,
                           pendingWrite: ClipHistory.PendingWrite? = nil,
                           then commit: @escaping (CommandPalette, [URL: CommandImageSource.Identity]) -> Void) {
    feedback = ""
    fileAction = Task { [weak self] in
      do {
        let identities = try await CommandImageSource.validate(images, rendered: rendered, pendingWrite: pendingWrite)
        guard let self, !Task.isCancelled else { return }
        commit(self, identities)
        if !Task.isCancelled { self.fileAction = nil }
      } catch {
        guard let self, !Task.isCancelled else { return }
        self.fileAction = nil
        self.previewTask?.cancel()
        self.feedback = "无法确认原图，请重新添加或复制"
        self.thumbnail = nil
      }
    }
  }

  private func routeContent(_ route: CommandRoute, _ content: CommandInput?, reusing: Bool = false,
                            checked: [URL: CommandImageSource.Identity]? = nil) {
    guard model.canSwitchGroup else {
      feedback = "请先结束岛内的当前操作"
      return
    }
    var source = content
    var reuseShelf = reusing
    if source == nil {
      if case .process(let action) = route, [.translate, .note, .qr].contains(action) {
        guard !model.draft.isEmpty else {
          feedback = "请按 ⌘V 粘贴文字，或输入后选择「处理输入的文字」"
          return
        }
        source = .text(model.draft)
      } else if !model.activeURLs.isEmpty {
        source = .files(model.activeURLs, origin: .shelf(model.activeEntries))
        reuseShelf = true
      } else {
        let picker = NSOpenPanel()
        picker.allowsMultipleSelection = true
        picker.canChooseDirectories = true
        picker.level = .popUpMenu
        picking = true
        model.isChoosing = true
        let confirmed = picker.runModal() == .OK
        model.isChoosing = false
        picking = false
        window?.makeKeyAndOrderFront(nil)
        guard confirmed else { return }
        source = .files(picker.urls)
      }
    }
    guard let source else { return }
    let kinds = source.kinds
    let advice = ActionRecommendation(kinds: kinds, draft: source.text)
    if case .process(let action) = route, !advice.allows(action) {
      feedback = "内容不适用，请按 ⌘V 粘贴要处理的内容"
      return
    }
    if route == .ocr && kinds != [.image] {
      feedback = "请粘贴单张图片"
      return
    }
    var conflict = false
    // Files just picked in the open panel are an explicit new import.
    if case .files(let urls, let origin) = source, content != nil || reuseShelf {
      var sameBatch = true
      if case .shelf(let entries) = origin {
        let matches = model.activeEntries.elementsEqual(entries, by: { $0 === $1 })
        // The shelf's suggested actions pass an explicit input. Reuse the
        // selection only if these are the very same rows, even after an await.
        if checked == nil && matches { reuseShelf = true }
        sameBatch = !reuseShelf || matches
      }
      guard sameBatch, origin.isCurrent(urls, in: desktop), origin.bind(checked ?? [:]) else {
        previewTask?.cancel()
        thumbnail = nil
        feedback = "原内容已变化，请重新选择"
        return
      }
      if checked == nil {
        let images = CommandImageSource.images(urls, origin: origin, kinds: kinds, scratch: model.scratch)
        if !images.isEmpty {
          checkImages(images, rendered: previewFile) { palette, identities in
            palette.routeContent(route, source, reusing: reuseShelf, checked: identities)
          }
          // A parked source can still be valid after a switch, but a pending
          // command must never start writing into a different group.
          targetGroupUpdates = model.$groupName.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.cancelFileAction()
            self?.feedback = "暂存分组已变化，请重新选择"
          }
          return
        }
      }
      conflict = origin.conflicts(with: model, checked: checked ?? [:], collecting: route == .collect)
      if conflict && route == .collect {
        feedback = "当前分组已有同名路径，请先切换分组"
        return
      }
    }
    if case .files(let urls, _) = source,
      !urls.allSatisfy({ checked?[$0.standardizedFileURL] != nil || FileManager.default.fileExists(atPath: $0.path) })
    {
      feedback = "文件已移动或不可用"
      return
    }
    close()
    model.fileSearch = nil
    model.showingLive = false
    model.error = ""
    let append = route == .collect
    // Never include unrelated shelf items in a command's batch.
    func isolate() {
      var name = "命令面板"
      var i = 1
      while name == model.groupName || model.parked[name] != nil {
        i += 1
        name = "命令面板 \(i)"
      }
      model.switchGroup(name)
    }
    switch source {
    case .text(let text):
      if !append && !model.draft.isEmpty && text != model.draft { isolate() }
      model.draft = append && !model.draft.isEmpty ? model.draft + "\n" + text : text
      model.editing = true
    case .files(let urls, let origin):
      if reuseShelf {
        model.closePreview()
        model.editing = false
      } else {
        // Importing even one external file resets selection. Compare it with
        // the whole shelf before allowing the resulting batch to run.
        if !append && !model.entries.isEmpty && (model.shelfURLs != urls || conflict) { isolate() }
        let refreshImages = if case .shelf = origin { false } else { true }
        model.add(urls, refreshImages: refreshImages, checkedImages: checked ?? [:])
      }
    case .image:
      if !append && !model.entries.isEmpty { isolate() }
      let pb = NSPasteboard.withUniqueName()
      defer { pb.releaseGlobally() }
      guard source.stageImage(on: pb), model.accept(pb) else {
        model.present()
        return
      }
    }
    model.present()
    model.showingLive = false
    switch route {
    case .rename: model.renameFiles()
    case .share: model.airDrop()
    case .ocr:
      if let entry = model.activeEntries.first {
        let selected = !model.selectionIDs.isEmpty
        model.selectedID = entry.id
        model.capture.receive(entry.url, model: model, systemFile: true)
        if selected { model.selectFile(entry.id) }
      }
    case .process(let action):
      if Self.smart { advice.record(action) }
      if action == .translate {
        Task { @MainActor [weak model] in
          await Task.yield()
          if model?.editing == true { model?.translating = true }
        }
      } else {
        model.selectAction(action)
      }
    default: break
    }
  }
}
