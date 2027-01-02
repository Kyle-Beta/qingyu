import AppKit
import ImageIO
import SwiftUI

@MainActor
final class Model: NSObject, ObservableObject, NSSharingServiceDelegate {
  @Published var groupName = "默认"
  @Published var parked: [String:ShelfGroup] = [:]
  @Published var archiveScreen: Action?
  @Published var settings = ArchiveSettings()
  @Published var query = ""
  @Published var sharing = false
  var service: NSSharingService?
  var shareItems: [Any] {
    if let outcome { return outcome.files }
    if editing { return draft.isEmpty ? [] : [draft] }
    return activeURLs
  }
  var hasShareItems: Bool {
    if let outcome { return !outcome.files.isEmpty }
    return editing ? !draft.isEmpty : !entries.isEmpty
  }
  func airDrop() {
    let items = shareItems
    guard !sharing, !items.isEmpty, let sender = NSSharingService(named: .sendViaAirDrop),
      sender.canPerform(withItems: items)
    else {
      error = "当前无法使用隔空投送，请检查设备或先压缩文件夹。"
      return
    }
    error = ""
    service = sender
    sender.delegate = self
    sharing = true
    hide()
    sender.perform(withItems: items)
  }

  func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
    sharing = false
    service = nil
  }

  func sharingService(
    _ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error
  ) {
    sharing = false
    service = nil
    if (error as NSError).code != NSUserCancelledError { self.error = error.localizedDescription }
    present()
  }

  func resetArchive() {
    archiveScreen = nil
    settings = ArchiveSettings()
    query = ""
    error = ""
  }
  func selectAction(_ action: Action) {
    if action == .zip || action == .browse {
      let typed = settings.password
      resetArchive()
      if action == .browse { settings.password = typed }
      archiveScreen = action
      if action == .zip {
        settings.name = activeEntries.count == 1 ? ArchiveSettings.basename(activeEntries[0].url) : "文件合集"
      } else {
        start(.browse)
      }
    } else {
      start(action)
    }
  }

  func loaded(_ list: [ArchiveTool.Member]) {
    settings.index = list
    settings.selected = []
    query = ""
    showingLive = false
    operation = nil
    active = nil
    cancelling = false
  }

  @Published var profile = SettingsStore.load() {
    didSet { profile.save() }
  }
  @Published var quietApps = UserDefaults.standard.dictionary(forKey: "quietApps") as? [String:String] ?? [:] {
    didSet { UserDefaults.standard.set(quietApps, forKey: "quietApps") }
  }
  @Published var fixedScreen = UserDefaults.standard.string(forKey: "fixedScreen") ?? "" {
    didSet { UserDefaults.standard.set(fixedScreen, forKey: "fixedScreen") }
  }
  var quietApp: Bool { quietApps[NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""] != nil }
  var quiet: Bool { profile.scene != .work || quietApp }
  var allowBadge: Bool {
    !quietApp && (profile.scene == .work || (profile.scene == .focus && live.attention != nil))
  }
  var preferredScreen: NSScreen? {
    NSScreen.screens.first { $0.isletID == fixedScreen }
  }
  @Published var failedExtras = Set<ShortcutAction>()
  @Published var recording: ShortcutAction?
  @Published var shortcutMessage = ""
  var hoverExpand: Bool {
    get { profile.hoverExpand }
    set { profile.hoverExpand = newValue }
  }
  var motion: Bool {
    get { profile.motion }
    set { profile.motion = newValue }
  }
  var removeAfterDrop: Bool {
    get { profile.removeAfterDrop }
    set { profile.removeAfterDrop = newValue }
  }
  var sensitivity: Int {
    get { profile.sensitivity }
    set { profile.sensitivity = newValue }
  }
  var shakeEnabled: Bool {
    get { profile.shakeEnabled }
    set { profile.shakeEnabled = newValue }
  }
  var automatic: Bool {
    get { profile.automatic }
    set { profile.automatic = newValue }
  }
  @Published var systemScreenshots = !UserDefaults.standard.bool(forKey:"disableSystemScreenshots") {
    didSet { UserDefaults.standard.set(!systemScreenshots,forKey:"disableSystemScreenshots") }
  }
  @Published var avoidFullScreen = !UserDefaults.standard.bool(forKey:"showInFullScreen") {
    didSet { UserDefaults.standard.set(!avoidFullScreen,forKey:"showInFullScreen") }
  }
  let capture = IslandCapture()
  let screenRecorder = ScreenRecorder()
  @Published var minimalCapsule = !UserDefaults.standard.bool(forKey: "alwaysShowShelf")
  @Published var badgeUntil: Date?
  @Published var captureKey = !UserDefaults.standard.bool(forKey: "disableCaptureKey")
  @Published var captureKeyFailed = false
  @Published var restoreShelf = !UserDefaults.standard.bool(forKey: "disableShelfRecovery")
  @Published var capsuleEnabled =
    (UserDefaults.standard.object(forKey: "capsuleEnabled") as? Bool) ?? true
  {
    didSet { UserDefaults.standard.set(capsuleEnabled, forKey: "capsuleEnabled") }
  }
  @Published var hotkeyEnabled =
    (UserDefaults.standard.object(forKey: "hotkeyEnabled") as? Bool) ?? true
  {
    didSet { UserDefaults.standard.set(hotkeyEnabled, forKey: "hotkeyEnabled") }
  }
  weak var clipState: ClipState?
  @Published var clipCapacity = [50,100,200,500].first { $0 == UserDefaults.standard.integer(forKey: "clipCapacity") } ?? 50 {
    didSet { UserDefaults.standard.set(clipCapacity, forKey: "clipCapacity") }
  }
  @Published var pausedUntil = UserDefaults.standard.object(forKey: "pauseUntil") as? Date {
    didSet { UserDefaults.standard.set(pausedUntil, forKey: "pauseUntil") }
  }
  @Published var lastBackup: Date?
  var backupNow: () -> Bool = { false }
  @Published var backupClips = !UserDefaults.standard.bool(forKey: "disableClipboardBackup") {
    // @Published calls the synchronous erase subscriber before didSet. Record
    // the user's choice before that subscriber can block on an old reader.
    willSet { UserDefaults.standard.set(!newValue, forKey: "disableClipboardBackup") }
  }
  @Published var clipBackupError = ""
  @Published var clipLifetime = UserDefaults.standard.integer(forKey: "clipLifetime") {
    didSet { UserDefaults.standard.set(clipLifetime, forKey: "clipLifetime") }
  }
  @Published var excludedApps = UserDefaults.standard.dictionary(forKey: "excludedClipApps") as? [String: String] ?? [:] {
    didSet { UserDefaults.standard.set(excludedApps, forKey: "excludedClipApps") }
  }
  @Published var recordClips = !UserDefaults.standard.bool(forKey: "pauseClipHistory") {
    didSet { UserDefaults.standard.set(!recordClips, forKey: "pauseClipHistory") }
  }
  @Published var clipHotkey = !UserDefaults.standard.bool(forKey: "disableClipKey") {
    didSet { UserDefaults.standard.set(!clipHotkey, forKey: "disableClipKey") }
  }
  @Published var autoPaste = !UserDefaults.standard.bool(forKey: "copyClipsOnly") {
    didSet { UserDefaults.standard.set(!autoPaste, forKey: "copyClipsOnly") }
  }
  @Published var clipKeyFailed = false
  @Published var hotkeyFailed = false
  var openHistory = {}
  var openClipSettings = {}
  // The cursor also tracks imports and Quick Look. Only explicit selections
  // narrow a batch, so dropping several files still processes them together.
  @Published var selectedID: UUID?
  @Published private(set) var selectionIDs = Set<UUID>()
  private var selectionAnchor: UUID?
  private(set) var activeEntries: [Entry] = []
  private(set) var activeURLs: [URL] = []
  private var entryIndices = [UUID: Int]()

  private func updateActiveFiles() {
    let previous = activeEntries
    if selectionIDs.isEmpty {
      activeEntries = entries
      activeURLs = shelfURLs
    } else {
      activeEntries = entries.filter { selectionIDs.contains($0.id) }
      activeURLs = activeEntries.map(\.url)
    }
    if !settings.password.isEmpty, Set(previous.map(\.id)) != Set(activeEntries.map(\.id)) {
      settings.password = ""
    }
    let kinds = activeEntries.map(\.kind)
    fileActions = Action.options(for: kinds)
    fileRecommendation = ActionRecommendation(kinds: kinds, draft: nil)
  }

  private func setSelection(_ ids: Set<UUID>, focus: UUID?, anchor: UUID?) {
    hoveredID = nil
    selectionAnchor = anchor
    if selectedID != focus { selectedID = focus }
    guard selectionIDs != ids else { return }
    selectionIDs = ids
    updateActiveFiles()
  }

  func selectFile(_ id: UUID, modifiers: NSEvent.ModifierFlags = []) {
    guard canFindFile, let index = entryIndices[id] else { return }
    if fileSearch != nil {
      selectedID = id
      return
    }
    let anchor = selectionAnchor ?? selectedID ?? id
    if modifiers.contains(.shift), let start = entryIndices[anchor] {
      let range = entries[min(start, index)...max(start, index)].map(\.id)
      var ids = modifiers.contains(.command) ? selectionIDs : []
      ids.formUnion(range)
      setSelection(ids, focus: id, anchor: anchor)
    } else if modifiers.contains(.command) {
      var ids = selectionIDs
      if !ids.insert(id).inserted { ids.remove(id) }
      let focus = ids.contains(id) ? id : activeEntries.last(where: { ids.contains($0.id) })?.id
      setSelection(ids, focus: focus, anchor: focus)
    } else {
      setSelection([id], focus: id, anchor: id)
    }
  }

  func selectAllFiles() {
    guard canFindFile, fileSearch == nil else { return }
    setSelection(Set(entryIndices.keys), focus: selectedID ?? entries.first?.id, anchor: entries.first?.id)
  }

  func deselectFiles() {
    setSelection([], focus: selectedID, anchor: nil)
  }
  var hoveredID: UUID?
  var quickAI: (String,String) -> String? = { _,_ in nil }
  var openCommands: (CommandInput?) -> Void = { _ in }
  var runStatusAction: (StatusAction) -> Void = { _ in }
  var openSettings = {}
  var openToolbarSettings = {}
  var openDiskCleanup = {}
  var installUpdate: (String, URL) async -> InstalledUpdate.Outcome = { _, _ in .init("当前不能自动更新。") }
  var openTerminalUpdate: () async -> String = { "当前不能启动终端更新。" }
  var togglePreview: (Int) -> Void = { _ in }
  var closePreview = {}
  var refreshCapsule = {}
  var receivedDrop = {}
  var resultReady = {}
  var failureReady = {}
  // Quick Look indexes the whole list. Copy and drag must instead agree on
  // exactly the rows the user selected, or on the generated result.
  var files: [URL] { outcome?.files ?? shelfURLs }
  var transferURLs: [URL] { outcome?.files ?? activeURLs }
  var activeFileScope: String {
    (selectionIDs.isEmpty ? "全部" : "所选") + " \(activeURLs.count) 项"
  }
  // Filtering alone never changes the batch. Return selects the located file.
  private var cursorBeforeSearch: UUID?
  @Published var fileSearch: String? {
    didSet {
      if oldValue == nil, fileSearch != nil { cursorBeforeSearch = selectedID }
      if oldValue != nil, fileSearch == nil {
        if let cursorBeforeSearch, entryIndices[cursorBeforeSearch] != nil {
          selectedID = cursorBeforeSearch
        }
        cursorBeforeSearch = nil
      }
      updateMatches()
    }
  }
  @Published private(set) var searchFocusRequest = 0
  private(set) var reorderCount = 0
  private(set) var matches: [Entry] = []
  var canFindFile: Bool {
    !editing && !entries.isEmpty && !busy && !showingLive && !sharing
      && outcome == nil && archiveScreen == nil && !isChoosing && !translating
  }
  func findFile() {
    guard canFindFile else { return }
    closePreview()
    hoveredID = nil
    if fileSearch == nil { fileSearch = "" }
    searchFocusRequest &+= 1
  }
  private func updateMatches() {
    guard let term = fileSearch?.trimmingCharacters(in: .whitespacesAndNewlines) else {
      matches = []
      return
    }
    matches = term.isEmpty ? entries : entries.filter { $0.url.lastPathComponent.localizedStandardContains(term) }
    if let first = matches.first, !matches.contains(where: { $0.id == selectedID }) {
      selectedID = first.id
    }
  }
  func stepSelection(_ direction: Int, extending: Bool = false) {
    guard canFindFile, direction == -1 || direction == 1 else { return }
    let list = fileSearch == nil ? entries : matches
    guard !list.isEmpty else { return }
    let current = fileSearch == nil ? selectedID.flatMap { entryIndices[$0] }
      : list.firstIndex(where: { $0.id == selectedID })
    let index = current ?? (direction > 0 ? -1 : list.count)
    hoveredID = nil
    selectFile(list[min(max(0, index + direction), list.count - 1)].id,
               modifiers: extending ? .shift : [])
  }
  func locateFile(_ id: UUID) {
    guard fileSearch != nil, matches.contains(where: { $0.id == id }) else { return }
    hoveredID = nil
    fileSearch = nil
    selectFile(id)
  }
  var previewIndex: Int {
    if outcome != nil { return 0 }
    return (hoveredID ?? selectedID).flatMap { entryIndices[$0] } ?? 0
  }
  func removeWithUndo(_ ids: Set<UUID>) {
    guard !busy, !ids.isEmpty else { return }
    let removed = entries.enumerated().filter { ids.contains($0.element.id) }
    guard !removed.isEmpty else { return }
    shelfUndo.record(.files(removed.map(\.element), positions: removed.map(\.offset),
                            cursor: selectedID, selection: selectionIDs, image: capture.image), for: self)
    remove(ids)
  }
  func remove(_ ids: Set<UUID>) {
    guard !busy else { return }
    closePreview()
    entries.removeAll { ids.contains($0.id) }
    if !previews.isEmpty { previews = previews.filter { !ids.contains($0.key) } }
    if let selectedID, ids.contains(selectedID) { self.selectedID = selectionIDs.isEmpty ? nil : activeEntries.first?.id }
    if let hoveredID, ids.contains(hoveredID) { self.hoveredID = nil }
    if entries.isEmpty && !draft.isEmpty { editing = true }
    refreshCapsule()
  }
  func finishDrag(_ urls: [URL]) {
    guard removeAfterDrop, !busy else { return }
    if let result = outcome {
      guard result.files == urls else { return }
      outcome = nil
      // Finished files live on disk. Dismissing the result returns to the originals.
      refreshCapsule()
    } else {
      let sent = Set(urls)
      removeWithUndo(Set(entries.filter { sent.contains($0.url) }.map(\.id)))
    }
  }
  let notice = BriefNotice()
  // Keep a local confirmation for a visible shelf when banners are suppressed.
  @Published private(set) var shelfFeedback = ""
  private var feedbackExpiry: Task<Void, Never>?
  func showShelfFeedback(_ message: String, source: BriefNotice.Kind = .shelf, on screen: NSScreen? = nil) {
    feedbackExpiry?.cancel()
    if !shelfFeedback.isEmpty { shelfFeedback = "" }
    if message.isEmpty { notice.dismiss(source); return }
    guard !notice.show(message, for: source, on: screen) else { return }
    shelfFeedback = message
    feedbackExpiry = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
      self?.shelfFeedback = ""
    }
  }

  func copyShelf(all: Bool = false, write: ([URL]) -> Bool = { files in
    let board = NSPasteboard.general
    board.clearContents()
    return board.writeObjects(files as [NSURL])
  }) {
    let batch = all ? files : transferURLs
    guard !busy, !batch.isEmpty else { return }
    guard write(batch) else {
      showShelfFeedback("")
      error = "未能复制文件，请重试。"
      return
    }
    error = ""
    if !pinned { hide() }
    showShelfFeedback("已复制 \(batch.count) 项")
  }

  func dragURLs(for id: UUID) -> [URL] {
    guard let index = entryIndices[id] else { return [] }
    if fileSearch == nil, selectionIDs.contains(id) { return activeURLs }
    return [entries[index].url]
  }

  /// Move the exact dragged rows in shelf order. Reordering must never run
  /// finishDrag, which can remove files after a successful external copy.
  @discardableResult
  func reorderFiles(from source: UUID, urls: [URL], around target: UUID, after: Bool) -> Bool {
    guard canFindFile, canEditShelf, fileSearch == nil, !urls.isEmpty,
          let targetIndex = entryIndices[target], urls == dragURLs(for: source) else { return false }
    let ids: Set<UUID> = selectionIDs.contains(source) ? selectionIDs : [source]
    guard !ids.contains(target) else { return false }
    let moved = entries.filter { ids.contains($0.id) }
    let split = targetIndex + (after ? 1 : 0)
    var result = entries[..<split].filter { !ids.contains($0.id) }
    result.append(contentsOf: moved)
    result.append(contentsOf: entries[split...].filter { !ids.contains($0.id) })
    guard !entries.elementsEqual(result, by: { $0 === $1 }) else { return true }
    closePreview()
    setSelection(ids, focus: source, anchor: source)
    reorderCount &+= 1
    entries = result
    return true
  }
  private(set) var shelfURLs: [URL] = []
  private(set) var repeatedNames = Set<String>()
  private var fileActions: [Action] = []
  private(set) var fileRecommendation = ActionRecommendation(kinds: [], draft: nil)
  @Published var entries: [Entry] = [] {
    didSet {
      entryIndices = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($1.id, $0) })
      if !selectionIDs.isEmpty {
        let remaining = selectionIDs.filter { entryIndices[$0] != nil }
        if remaining != selectionIDs { selectionIDs = remaining }
      }
      if let selectionAnchor, entryIndices[selectionAnchor] == nil { self.selectionAnchor = nil }
      shelfURLs = entries.map(\.url)
      var names = Set<String>()
      var repeated = Set<String>()
      for url in shelfURLs {
        let name = url.lastPathComponent
        if !names.insert(name).inserted { repeated.insert(name) }
      }
      repeatedNames = repeated
      updateActiveFiles()
      if fileSearch != nil {
        if entries.isEmpty { fileSearch = nil } else { updateMatches() }
      }
      capture.prune()
    }
  }
  func moveEntry(_ id: UUID, by step: Int) {
    guard !busy, outcome == nil, step == -1 || step == 1,
      let from = entries.firstIndex(where: { $0.id == id }),
      entries.indices.contains(from + step) else { return }
    hoveredID = nil
    if !selectionIDs.isEmpty && !selectionIDs.contains(id) { selectFile(id) }
    selectedID = id
    reorderCount &+= 1
    entries.swapAt(from, from + step)
  }
  @Published var previews = [UUID: NSImage]()
  let memoryCleanup = MemoryCleanup()
  let memoryBrowser = MemoryBrowser()
  let memoryExits = MemoryExitSession()
  var canCleanMemory: Bool { !memoryCleanup.running && !memoryExits.running }
  private(set) var thumbnailRelease: Task<Void, Never>?
  var shelfBadgeVisible: () -> Bool = { false }
  var releaseIdleSearchCache: () -> Int = { 0 }
  // Ordered-out panels can keep their SwiftUI rows mounted. A nil request
  // suspends new reads, and each reopen invalidates results from older rows.
  @Published private(set) var previewRequest: UUID?
  // A newly opened panel may receive AppKit's default keyboard focus even
  // when it was opened by the pointer. Show the native focus ring only
  // after an explicit keyboard navigation event, not on initial presentation.
  @Published private(set) var shelfKeyboardNavigation = false
  func noteShelfInteraction(_ type: NSEvent.EventType, keyCode: UInt16 = 0,
                            modifiers: NSEvent.ModifierFlags = [], editingText: Bool = false) {
    guard previewRequest != nil else { return }
    switch type {
    case .leftMouseDown, .rightMouseDown, .otherMouseDown:
      if shelfKeyboardNavigation { shelfKeyboardNavigation = false }
    case .keyDown:
      let flags = modifiers.intersection([.command, .option, .control, .shift])
      let tab = keyCode == 48 && (flags.isEmpty || flags == .shift)
      let arrow = (123...126).contains(keyCode) && flags.isEmpty && !editingText
      if (tab || arrow) && !shelfKeyboardNavigation { shelfKeyboardNavigation = true }
    default: break
    }
  }
  private var shelfRowsVisible: Bool {
    previewRequest != nil && !showingLive && !editing && !busy && outcome == nil && archiveScreen == nil
  }

  func setShelfPanelVisible(_ visible: Bool) {
    guard visible != (previewRequest != nil) else { return }
    if shelfKeyboardNavigation { shelfKeyboardNavigation = false }
    previewRequest = visible ? UUID() : nil
  }

  @discardableResult
  func releaseIdleThumbnails() -> Int {
    // Updating both collections is atomic from the UI's point of view. Hold
    // large batches briefly so destroying hundreds of AppKit images doesn't
    // all happen in the button's event, or on a background thread.
    let batch = 24
    var retiring = [NSImage]()
    if (clipState?.history.items.count ?? 0) + previews.count > batch {
      for item in clipState?.history.items ?? [] where item.isImagePreview {
        if let image = item.thumbnail { retiring.append(image) }
      }
      if !shelfRowsVisible { retiring.append(contentsOf: previews.values) }
    }
    var count = clipState?.releaseIdleThumbnails() ?? 0
    if !shelfRowsVisible {
      if previewRequest != nil { previewRequest = UUID() }
      // Keep the same thumbnails that the collapsed shelf is displaying.
      let keep = shelfBadgeVisible() && !badgeShowsLive && !busy && error.isEmpty && outcome == nil
        ? Set(activeEntries.prefix(3).map(\.id)) : []
      if !previews.isEmpty {
        let retained = keep.isEmpty ? [:] : previews.filter { keep.contains($0.key) }
        count += previews.count - retained.count
        if retained.count != previews.count { previews = retained }
      }
    }
    if count > batch {
      let previous = thumbnailRelease
      thumbnailRelease = Task { @MainActor in
        await previous?.value
        while !retiring.isEmpty {
          autoreleasepool { retiring.removeLast(min(batch, retiring.count)) }
          if !retiring.isEmpty { try? await Task.sleep(for: .milliseconds(1)) }
        }
      }
    }
    return count
  }

  let live = IslandLive()
  let organizer = Organizer()
  @Published var showingMemory = false {
    didSet {
      if !showingMemory {
        memoryBrowser.reset()
        memoryExits.conceal()
      }
    }
  }
  @Published var showingLive = false {
    didSet {
      if showingLive && fileSearch != nil { fileSearch = nil }
      if !showingLive && showingMemory { showingMemory = false }
    }
  }
  var canOpenMemoryOverview: Bool {
    !isChoosing && !renaming && !sharing && !translating && archiveScreen == nil
      && !capture.selecting && !capture.pictures.annotating
  }
  func openMemoryOverview() {
    guard canOpenMemoryOverview else { return }
    closePreview()
    showingLive = true
    showingMemory = true
    present()
  }
  @Published var editing = false {
    didSet {
      if fileSearch != nil { fileSearch = nil }
      if showingLive { showingLive = false }
    }
  }
  // Only the control's thumb animates. Do not animate the incoming native
  // editor or lazy file list: creating them and moving their layers at the
  // same time delays the first readable frame and competes with text focus.
  func selectShelfPage(editing next: Bool) {
    guard next != editing else { return }
    closePreview()
    editing = next
    if !error.isEmpty { error = "" }
  }
  @Published var draft = "" {
    didSet { cachedDraftRecommendation = nil }
  }
  private var cachedDraftRecommendation: ActionRecommendation?
  var draftRecommendation: ActionRecommendation {
    if let cachedDraftRecommendation { return cachedDraftRecommendation }
    let result = ActionRecommendation(kinds: [], draft: draft)
    cachedDraftRecommendation = result
    return result
  }
  // An exit from the previous drop view can arrive after the next view entered.
  @Published var hoverTarget: ObjectIdentifier?
  var hover: Bool { hoverTarget != nil }
  @Published var translating = false
  @Published var pinned = false
  @Published var error = ""
  @Published var limit = 1_000_000
  @Published var outcome: Outcome?
  @Published var operation: Action?
  @Published var progress: Double = 0
  @Published var cancelling = false
  @Published var outputRoot: URL {
    didSet { UserDefaults.standard.set(outputRoot.path, forKey: "outputRoot") }
  }
  var active: Task<Void, Never>?
  var hide = {}
  var present = {}
  var reopenPanel = {}
  @Published var isChoosing = false
  @Published var renaming = false
  var busy: Bool { operation != nil }
  var actions: [Action] {
    editing ? [.translate, .qr, .note] : fileActions
  }
  var empty: Bool { entries.isEmpty && draft.isEmpty && !editing }
  var scratch: URL = FileManager.default.temporaryDirectory.appendingPathComponent(
    "DropIsland-" + UUID().uuidString)

  override init() {
    outputRoot =
      UserDefaults.standard.string(forKey: "outputRoot").map { URL(fileURLWithPath: $0) }
      ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("轻屿")
  }

  func choose(_ folder: Bool = false) {
    guard !busy, !isChoosing else { return }
    let panel = NSOpenPanel()
    panel.canChooseFiles = !folder
    panel.canChooseDirectories = true
    panel.canCreateDirectories = folder
    panel.allowsMultipleSelection = !folder
    panel.prompt = folder ? "选为保存位置" : "添加"
    panel.level = .popUpMenu
    isChoosing = true
    let accepted = panel.runModal() == .OK
    isChoosing = false
    present()
    guard accepted, let url = panel.urls.first else { return }
    if folder { outputRoot = url } else { add(panel.urls) }
  }

  let shelfUndo = ShelfUndo()
  var referencedFiles: [URL] {
    var urls = shelfURLs + (outcome?.files ?? [])
    urls += parked.values.flatMap { $0.entries.map(\.url) }
    urls += shelfUndo.retained.map(\.url)
    return urls
  }
  @Published private(set) var clearNotice = ""
  private(set) var clearDeadline = Date.distantPast
  func updateUndoNotice(_ step: ShelfUndo.Step?, count: Int) {
    clearDeadline = step?.deadline ?? .distantPast
    clearNotice = (step?.content.title ?? "") + (count > 1 ? " · 可撤销 \(count) 步" : "")
  }
  var canRemoveSelection: Bool {
    canFindFile && fileSearch == nil && !selectionIDs.isEmpty && canEditShelf
      && !capture.selecting && !capture.pictures.annotating && recording == nil
  }
  var canClearPage: Bool {
    canEditShelf && !capture.selecting && !capture.pictures.annotating
      && recording == nil && clearNotice.isEmpty
      && (editing ? !draft.isEmpty : !entries.isEmpty)
  }
  var canClearFromShortcut: Bool { outcome == nil && fileSearch == nil && canClearPage }

  func finishClear() { shelfUndo.finish(self) }

  func clearPage() {
    // Never let two consecutive clicks clear both pages or the remaining files.
    guard canClearPage else { return }
    closePreview()
    resetArchive()
    outcome = nil
    badgeUntil = nil
    if editing {
      shelfUndo.record(.text(draft), for: self)
      draft = ""
      editing = false
    } else if !selectionIDs.isEmpty {
      removeWithUndo(selectionIDs)
      return
    } else {
      shelfUndo.record(.files(entries, positions: nil, cursor: selectedID,
                              selection: [], image: capture.image), for: self)
      selectedID = nil
      hoveredID = nil
      entries = []
      previews.removeAll()
      editing = !draft.isEmpty
    }
    refreshCapsule()
  }

  func undoClear() {
    guard canEditShelf, outcome == nil, let saved = shelfUndo.pop(self) else { return }
    closePreview()
    fileSearch = nil
    switch saved {
    case .text(let old):
      draft = old + (draft.isEmpty || old.hasSuffix("\n") ? "" : "\n") + draft
      editing = true
    case .files(let old, let indices, let selected, let ids, let image):
      let current = Set(entries.map { $0.url.standardizedFileURL })
      if let indices {
        // Merge once even when restoring thousands of noncontiguous rows.
        var result = [Entry]()
        result.reserveCapacity(entries.count + old.count)
        var next = 0
        for (index, item) in zip(indices, old) where !current.contains(item.url.standardizedFileURL) {
          while next < entries.count && result.count < index {
            result.append(entries[next])
            next += 1
          }
          result.append(item)
        }
        result.append(contentsOf: entries[next...])
        entries = result
      } else {
        entries.insert(contentsOf: old.filter { !current.contains($0.url.standardizedFileURL) }, at: 0)
      }
      editing = false
      if let image, capture.image == nil, let source = old.first(where: { $0.url == image }),
        entries.contains(where: { $0 === source }) {
        capture.receive(image, model: self, systemFile: true)
      }
      let focus = selected.flatMap { entryIndices[$0] == nil ? nil : $0 }
      setSelection(ids.filter { entryIndices[$0] != nil }, focus: focus, anchor: focus)
    }
    refreshCapsule()
  }

  func clear() {
    guard !busy else { return }
    finishClear()
    closePreview()
    selectedID = nil
    hoveredID = nil
    resetArchive()
    entries = []
    previews.removeAll()
    editing = false
    draft = ""
    error = ""
    outcome = nil
    badgeUntil = nil
    if parked.isEmpty { discardClipboardFiles() }
    refreshCapsule()
  }
  func discardClipboardFiles() {
    try? FileManager.default.removeItem(at: scratch)
  }

  func add(_ urls: [URL], refreshImages: Bool = true,
           checkedImages: [URL: CommandImageSource.Identity] = [:]) {
    guard !busy else { return }
    closePreview()
    editing = false
    error = ""
    outcome = nil
    // A newly dropped file can replace an archive at exactly the same URL.
    resetArchive()
    deselectFiles()
    var seen = Set(entries.map { $0.url.standardizedFileURL })
    var repeated = Set<URL>()
    func imported(_ url: URL, id: UUID = UUID()) -> Entry {
      let entry = Entry(url, id: id)
      if entry.kind == .image { entry.imageSource = checkedImages[url.standardizedFileURL]?.source }
      return entry
    }
    let additions = urls.filter {
      let key = $0.standardizedFileURL
      if seen.insert(key).inserted { return true }
      repeated.insert(key)
      return false
    }.map { imported($0) }
    if repeated.isEmpty {
      entries.append(contentsOf: additions)
    } else {
      // An explicit drop may authorize a replacement. Retrying OCR or undoing
      // a removal must not silently authorize a different image at this path.
      var refreshed = Set<UUID>()
      entries = entries.map { entry in
        let key = entry.url.standardizedFileURL
        guard repeated.contains(key) else { return entry }
        if !refreshImages, entry.imageSource == nil, let checked = checkedImages[key], checked.matches(entry) {
          entry.imageSource = checked.source
        }
        guard entry.kind == .archive || (refreshImages && entry.kind == .image) else { return entry }
        if entry.kind == .image { refreshed.insert(entry.id) }
        return imported(entry.url, id: entry.id)
      } + additions
      if !refreshed.isEmpty {
        if let image = capture.image, repeated.contains(image.standardizedFileURL) { capture.resetOCR() }
        previews = previews.filter { !refreshed.contains($0.key) }
      }
    }
    if let last = additions.last { selectedID = last.id }
  }

  func preview(_ entry: Entry) async {
    guard entry.kind == .image, previews[entry.id] == nil, let request = previewRequest,
      shelfRowsVisible, !Task.isCancelled, entries.contains(where: { $0 === entry }) else { return }
    let url = entry.url
    let original = entry.imageSource, received = entry.imageReceivedAt, inode = entry.receivedInode
    let managed = original?.managed ??
      (url.deletingLastPathComponent().standardizedFileURL.path == scratch.standardizedFileURL.path)
    let task = Task.detached(priority: .utility) { () -> (CGImage, CaptureRedactions.OCRSource.Identity)? in
      guard !Task.isCancelled, let file = try? CaptureRedactions.OCRSource(url, managed: managed)
      else { return nil }
      if original == nil {
        do { try file.validateReceived(at: received, inode: inode) } catch { return nil }
      }
      guard let identity = try? file.identity(), original == nil || original == identity,
        !Task.isCancelled, let src = try? file.source() else { return nil }
      let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 88,
      ]
      guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
        !Task.isCancelled, (try? file.identity()) == identity else { return nil }
      return (image, identity)
    }
    let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    if let (thumbnail, identity) = result, !Task.isCancelled, request == previewRequest, shelfRowsVisible,
      entries.contains(where: { $0 === entry }), entry.imageSource == nil || entry.imageSource == identity {
      entry.imageSource = identity
      previews[entry.id] = NSImage(cgImage: thumbnail, size: .zero)
    }
  }

  nonisolated static let pasteImageFormats: [(NSPasteboard.PasteboardType, String)] = [
    (.png, "png"), (.tiff, "tiff"), (.init("public.jpeg"), "jpg"),
    (.init("public.heic"), "heic"), (.init("public.heif"), "heif"),
    (.init("org.webmproject.webp"), "webp"), (.init("com.compuserve.gif"), "gif"),
    (.init("public.avif"), "avif"), (.init("com.microsoft.bmp"), "bmp"),
  ]

  typealias PasteSnapshot = ImagePasteSnapshot

  private enum PastePart {
    case file(URL), image(URL), text(String)
  }

  private func savePastedImage(_ data: Data, extension ext: String, masks: CaptureRedactions?) throws -> URL {
    try FileManager.default.createDirectory(
      at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let url = scratch.appendingPathComponent("粘贴图片-" + UUID().uuidString.prefix(8) + "." + ext)
    // Only a file created here can be removed if a write fails partway.
    let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
      // Install exclusions before writing any pixels. A failed xattr write
      // rolls back this file with the rest of the paste transaction.
      try masks?.store(on: url)
      try handle.write(contentsOf: data)
      try handle.close()
      return url
    } catch {
      try? handle.close()
      try? FileManager.default.removeItem(at: url)
      throw error
    }
  }

  private func pastePart(_ entry: PasteSnapshot.Entry) throws -> PastePart {
    if let file = entry.file { return .file(file) }
    if let marked = entry.marked {
      return .image(try savePastedImage(marked.data, extension: marked.type == .png ? "png" : "tiff",
                                        masks: marked.masks))
    }
    let item = entry.item
    let types = item.types
    let link = types.contains(.URL) ? item.string(forType: .URL) : nil
    var offersImage = false
    for (type, ext) in Self.pasteImageFormats where types.contains(type) {
      offersImage = true
      guard let data = item.data(forType: type), !data.isEmpty,
        let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
        CGImageSourceGetCount(source) > 0, CGImageSourceGetStatus(source) == .statusComplete
      else { continue }
      return .image(try savePastedImage(data, extension: ext, masks: nil))
    }
    if offersImage { throw IslandError("图片数据不完整或格式无效。") }
    if let text = item.string(forType: .string), !text.isEmpty { return .text(text) }
    if let link, !link.isEmpty { return .text(link) }
    throw IslandError("仅支持本地文件、图片、文字或网址。")
  }

  @discardableResult func accept(_ pb: NSPasteboard, didAccept: ((Int, Int) -> Void)? = nil) -> Bool {
    guard !busy else { return false }
    guard let snapshot = PasteSnapshot(pb) else {
      error = "请放入本地文件、图片、文字或网址"
      return false
    }
    let items = snapshot.entries
    var files: [URL] = []
    var created: [URL] = []
    var text = ""
    do {
      // Preserve AppKit's file URL objects for a normal Finder drop. A
      // partial read must not discard the non-file items in a mixed batch.
      if snapshot.fileURLsOnly {
        guard let urls = snapshot.readFiles(pb) else { throw IslandError("文件已变化，请重新复制。") }
        files = urls
      } else {
        for item in items {
          switch try autoreleasepool(invoking: { try pastePart(item) }) {
          case .file(let url): files.append(url)
          case .image(let url):
            created.append(url)
            files.append(url)
          case .text(let value):
            if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
            text += value
          }
        }
      }
      guard snapshot.unchanged(on: pb) else { throw IslandError("内容已变化，请重新复制。") }
    } catch {
      for url in created { try? FileManager.default.removeItem(at: url) }
      self.error = (items.count > 1 ? "整批未添加。" : "") + error.localizedDescription
      return false
    }
    // Publish only after the entire batch has been read and written.
    let before = entries.count
    if files.isEmpty {
      resetArchive()
      editing = true
      outcome = nil
      error = ""
    } else {
      add(files)
    }
    if !text.isEmpty {
      if !draft.isEmpty && !draft.hasSuffix("\n") { draft += "\n" }
      draft += text
    }
    // Count original items, including text snippets merged into one draft.
    // Report only counts so the drop indicator never needs the payload.
    didAccept?(items.count, files.count - (entries.count - before))
    return true
  }

  func start(_ action: Action) {
    guard !busy else { return }
    error = ""
    if action == .read, let input = activeEntries.first?.url {
      do {
        guard let size = try input.resourceValues(forKeys: [.fileSizeKey]).fileSize,
          size <= 1_000_000
        else { throw IslandError("仅支持 1 MB 以内的文本。") }
        let content = try String(contentsOf: input, encoding: .utf8)
        draft += draft.isEmpty ? content : "\n" + content
        editing = true
      } catch { self.error = error.localizedDescription }
      return
    }
    let urls = activeURLs
    var options = settings
    if options.secret != nil && (action == .browse || action == .unpack) {
      for entry in activeEntries { options.passwordSources[entry.url] = entry.archiveSource }
      guard urls.allSatisfy({ options.passwordSources[$0] != nil }) else {
        resetArchive()
        error = ArchiveTool.SourceChanged().localizedDescription
        return
      }
    }
    operation = action
    progress = 0
    cancelling = false
    if action != .browse { settings.password = "" }
    active = Task.detached(priority: .userInitiated) { [self, outputRoot, draft, limit, options] in
      do {
        if action == .browse, let url = urls.first {
          let list = try await ArchiveTool.list(url, password: options.secret, source: options.passwordSources[url])
          try Task.checkCancellation()
          await loaded(list)
          return
        }
        let output = try await Worker.process(
          action, urls: urls, text: draft, limit: limit, root: outputRoot, settings: options
        ) { fraction in
          Task { @MainActor in
            let next = min(1, fraction)
            if self.operation == action, next > self.progress,
              next == 1 || next - self.progress >= 0.002 {
              self.progress = next
            }
          }
        }
        await finish(output, message: "")
      } catch {
        if error is ArchiveTool.SourceChanged { await resetArchive() }
        await finish(nil, message: Task.isCancelled ? "操作已取消" : error.localizedDescription)
      }
    }
  }

  private func finish(_ result: Outcome?, message: String) {
    if let result, let operation {
      showShelfFeedback("已保存 \(result.files.count) 项")
      live.recordCompletion(operation.info.0 + "完成", result: result.files.first)
      resetArchive()
    }
    if result == nil && !cancelling && message != "操作已取消" { live.soundReminder() }
    outcome = result
    error = message
    showingLive = false
    operation = nil
    active = nil
    cancelling = false
    if result != nil { resultReady() } else { failureReady() }
  }

}
