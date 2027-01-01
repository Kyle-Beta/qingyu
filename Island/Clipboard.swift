import AppKit
import Combine
import SwiftUI

private struct ClipSearchInput: Sendable {
  let revision: UUID
  let content: String
  let source: String?

  func match(_ term: String) -> ClipMatch {
    if let range = content.localizedStandardRange(of: term) {
      // Only send a short excerpt back to the card, even for multi-megabyte text.
      let start = content.index(range.lowerBound, offsetBy: -36, limitedBy: content.startIndex)
        ?? content.startIndex
      let excerpt = (start == content.startIndex ? "" : "…") + content[start...].prefix(200)
      return ClipMatch(found: true, excerpt: String(excerpt))
    }
    return ClipMatch(found: source?.localizedStandardContains(term) == true, excerpt: nil)
  }
}

private struct ClipMatch: Sendable {
  let found: Bool
  let excerpt: String?
}

struct ClipGroup: Identifiable, Codable, Equatable {
  var id = UUID()
  let name: String
  var members: Set<UUID> = []
}

extension ClipItem {
  var previewTitle: String? {
    if isPreviewPending { return "预览图片" }
    guard canPreview else { return nil }
    if isImagePreview { return "预览图片" }
    return kind == .files ? "查看文件路径" : "查看全文"
  }
}

@MainActor
final class ClipState: ObservableObject {
  let history: ClipHistory
  // Keyboard navigation and SwiftUI redraws share one search over the current history.
  private var cachedResults: [ClipItem]?
  private var searchMatches: [UUID: ClipMatch] = [:]
  private var searchTask: Task<Void, Never>?
  private var pendingSearch = Set<UUID>()
  @Published private(set) var searchingHistory = false
  var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var rangeAnchor: UUID?
  @Published private var entries: [ClipItem] = [] { didSet { cachedResults = nil } }
  @Published var query = "" {
    didSet {
      // Focusing the field can echo its current value after the first click.
      guard oldValue != query else { return }
      if !query.isEmpty && !searchEditing { searchEditing = true }
      cachedResults = nil
      cancelSearch()
      searchMatches.removeAll(keepingCapacity: true)
      refreshSearch()
      clearSelection()
    }
  }
  @Published var colorsOnly = false { didSet { if oldValue != colorsOnly { typeChanged() } } }
  @Published var filter: ClipKind? { didSet { if oldValue != filter { typeChanged() } } }
  private var changingType = false
  private func typeChanged() {
    cachedResults = nil
    if !changingType { clearSelection() }
  }
  func selectType(_ next: ClipKind?, colorsOnly colors: Bool) {
    guard next != filter || colors != colorsOnly else { return }
    changingType = true
    if filter != next { filter = next }
    if colorsOnly != colors { colorsOnly = colors }
    changingType = false
    clearSelection()
  }
  @Published var groups: [ClipGroup] = [] { didSet { cachedResults = nil } }
  @Published var group: UUID? { didSet { cachedResults = nil; resetSelection() } }
  @Published var pinnedOnly = false { didSet { cachedResults = nil; resetSelection() } }
  @Published var creating = false { didSet { if creating { cancelTransfer() } } }
  @Published var groupName = ""
  @Published var confirmingClear = false { didSet { if confirmingClear { cancelTransfer() } } }
  struct LinkPrompt {
    let id: UUID
    let revision: UUID
    let task: String
  }
  private var linkExpiry: AnyCancellable?
  @Published var pendingLinkPrompt: LinkPrompt? {
    didSet {
      if pendingLinkPrompt == nil { linkExpiry = nil }
      else { refreshLinkExpiry(in: history.items, after: lifetime()) }
    }
  }
  @Published private(set) var pendingDeletionCount = 0
  // A batch tracks each card ID and its copy revision when the dialog opens.
  // Only a separate request to clear all has no snapshot.
  private var pendingRemoval: [UUID: UUID]?
  let wheelScroll = PassthroughSubject<CGFloat, Never>()
  // A stationary pointer may overlap a different card after scrolling or
  // reopening. Only the keyboard focus determines what Space will reveal.
  var spaceTarget: ClipItem? {
    guard !waitingForOpeningCopy else { return nil }
    return filtered.first { $0.id == selectedID }
  }
  @Published var focusToken = 0
  @Published var selectedID: UUID? {
    didSet {
      if oldValue != selectedID { cancelTransfer() }
      if selectedID != pendingPreview?.id { pendingPreview = nil }
    }
  }
  @Published var enabled = true {
    didSet { if !enabled && oldValue { discardUndo() } }
  }
  @Published var canPaste = false
  @Published var feedback = ""
  // Preserve selection order and the chosen copies without retaining pixels
  // or rich data. Cache the IDs for the rank displayed by each visible card.
  @Published private(set) var marked: [UUID] = []
  private var markedCopies = [ClipPosition]() {
    didSet {
      cancelTransfer()
      if feedback == Self.mergeSkipped { feedback = "" }
      marked = markedCopies.map(\.id)
    }
  }
  @Published var searchToken = 0
  @Published var searchEditing = false { didSet { if searchEditing { cancelTransfer() } } }
  @Published var showNumbers = false
  var commit: ([ClipItem], Bool, Bool) -> Void = { _, _, _ in }
  var quickAI: (ClipItem, String) -> Void = { _,_ in }
  var commands: (ClipItem) -> Void = { _ in }
  var useSuggestion: (ClipItem) -> Void = { _ in }
  var collect: ([ClipItem]) -> Void = { _ in }
  var showPreview: (ClipItem) -> Void = { _ in }
  var endPreview: () -> Bool = { false }
  private var pendingPreview: (id: UUID, revision: UUID)?
  static let checkingImages = "正在核对原图…"
  fileprivate var imageTransfer: (task: Task<Void, Never>, targetGroup: String?)?
  // Follow the opening read through owner changes until the history is
  // stable. Never move the selection after an intervening user action.
  private var openingCopy: AnyCancellable?
  var waitingForOpeningCopy: Bool { openingCopy != nil }

  fileprivate func cancelTransfer() {
    openingCopy = nil
    guard let imageTransfer else { return }
    imageTransfer.task.cancel()
    self.imageTransfer = nil
    if feedback == Self.checkingImages { feedback = "" }
  }

  // SwiftUI can run a retiring card's task after orderOut, even if the host's
  // root view has already changed. Authorize only the currently mounted strip.
  private(set) var historySession: UUID?

  func mountStrip() -> ClipStrip {
    let session = UUID()
    historySession = session
    openingCopy = nil
    if history.pendingChange != nil {
      openingCopy = history.$pendingChange.first { $0 == nil }.sink { [weak self] _ in
        guard let self, self.historySession == session else { return }
        self.openingCopy = nil
        self.selectedID = self.filtered.first?.id
      }
    }
    return ClipStrip(state: self, session: session)
  }

  func unmountStrip() {
    historySession = nil
    openingCopy = nil
  }

  func releaseIdleThumbnails() -> Int {
    guard historySession == nil, pendingPreview == nil else { return 0 }
    return history.releaseThumbnails()
  }

  var spaceHint: String? {
    guard !searchEditing, let target = spaceTarget else { return nil }
    return target.previewTitle.map { "空格  " + $0 }
  }

  func performSpace(on item: ClipItem) {
    guard item.previewTitle != nil else {
      _ = cancelPreview()
      feedback = item.filePreviewUnavailable ? item.detail : "图片预览不可用，请重新复制。"
      return
    }
    requestPreview(item)
  }

  // A short press during the first decode should never type into the search field.
  func requestPreview(_ selection: ClipItem, now: Date = Date()) {
    cancelTransfer()
    history.expire(after: lifetime(), now: now)
    // A menu may outlive the thumbnail load or a second copy of a file at
    // the same URL. Only the thumbnail load preserves the copy revision.
    guard let item = filtered.first(where: selection.isSameCopy(as:)) else { return }
    if item.canPreview {
      searchEditing = false
      pendingPreview = nil
      showPreview(item)
    } else if item.isPreviewPending {
      _ = endPreview()
      selectedID = item.id
      if pendingPreview?.id == item.id { pendingPreview = nil }
      else { awaitThumbnail(item) }
    }
  }

  // Thumbnail and selection observers run inside a published update. Check
  // the deadline without mutating history from inside its own notification.
  func allowsPreview(_ item: ClipItem) -> Bool {
    let seconds = lifetime()
    return item.pinned || seconds <= 0 || Date().timeIntervalSince(item.date) < Double(seconds)
  }

  // Full link parameters must disappear at the card's deadline, even when the
  // next periodic history cleanup is still several seconds away. Never retain
  // the payload in the timer, and cancel it on dismissal or a revision change.
  fileprivate func refreshLinkExpiry(in items: [ClipItem], after seconds: Int) {
    guard let prompt = pendingLinkPrompt else { return }
    linkExpiry = nil
    guard let item = items.first(where: { $0.id == prompt.id && $0.searchRevision == prompt.revision })
    else { pendingLinkPrompt = nil; return }
    guard !item.pinned && seconds > 0 else { return }
    let deadline = item.date.addingTimeInterval(Double(seconds))
    guard deadline > Date() else { pendingLinkPrompt = nil; return }
    let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.pendingLinkPrompt?.revision == prompt.revision else { return }
        self.history.expire(after: self.lifetime())
        // A wall-clock adjustment may have moved the deadline into the future.
        if self.pendingLinkPrompt != nil {
          self.refreshLinkExpiry(in: self.history.items, after: self.lifetime())
        }
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    linkExpiry = AnyCancellable { timer.invalidate() }
  }

  func awaitThumbnail(_ item: ClipItem) {
    guard item.isPreviewPending else { return }
    pendingPreview = (item.id, item.searchRevision)
    history.rebuildThumbnail(item.id)
  }

  func cancelPreview() -> Bool {
    cancelTransfer()
    let waiting = pendingPreview != nil
    pendingPreview = nil
    return endPreview() || waiting
  }

  func cancelMultiSelection() {
    cancelTransfer()
    rangeAnchor = nil
    if !marked.isEmpty { markedCopies.removeAll() }
    if !feedback.isEmpty { feedback = "" }
  }

  private func clearSelection() {
    pendingPreview = nil
    rangeAnchor = nil
    if !marked.isEmpty { markedCopies.removeAll() }
    resetSelection()
  }

  // A card may leave the current group, pinned tab or image filter while
  // remaining in history. Keep selection order for the cards still visible.
  private func reconcileSelection() {
    let visible = filtered
    if !marked.isEmpty {
      let ids = Set(visible.map(\.id))
      if !marked.allSatisfy(ids.contains) {
        rangeAnchor = nil
        markedCopies.removeAll { !ids.contains($0.id) }
      }
    }
    if !waitingForOpeningCopy && !visible.contains(where: { $0.id == selectedID }) {
      // An automatic replacement must not reveal another card's contents.
      if selectedID != nil { _ = cancelPreview() }
      selectedID = visible.first?.id
    }
  }

  var close = {}
  var settings = {}
  var toggleRecording = {}
  var pause: (Int) -> Void = { _ in }
  var didClearHistory = {}
  private var updates: AnyCancellable?

  init(_ history: ClipHistory) {
    self.history = history
    history.willClear = { [weak self] in self?.discardUndo() }
    updates = history.$items.sink { [weak self] items in
      guard let self else { return }
      self.entries = items
      if self.pendingLinkPrompt != nil { self.refreshLinkExpiry(in: items, after: self.lifetime()) }
      if !self.searchMatches.isEmpty {
        let revisions = Set(items.map(\.searchRevision))
        self.searchMatches = self.searchMatches.filter { revisions.contains($0.key) }
      }
      self.refreshSearch()
      if !self.groups.isEmpty {
        let active = Set(items.map(\.id))
        for i in self.groups.indices where !self.groups[i].members.isSubset(of: active) {
          self.groups[i].members.formIntersection(active)
        }
      }
      self.reconcileSelection()
      if let pending = self.pendingPreview {
        guard let item = items.first(where: { $0.id == pending.id }),
          item.searchRevision == pending.revision
        else { self.pendingPreview = nil; return }
        guard !item.isPreviewPending else { return }
        self.pendingPreview = nil
        guard self.allowsPreview(item), self.selectedID == item.id,
          !self.creating, !self.confirmingClear else { return }
        if item.isImagePreview && item.canPreview { self.showPreview(item) }
        else { self.feedback = "图片预览不可用，请重新复制。" }
      }
    }
  }

  private func cancelSearch() {
    searchTask?.cancel()
    searchTask = nil
    pendingSearch.removeAll()
    if searchingHistory { searchingHistory = false }
  }

  private func refreshSearch() {
    let term = searchTerm
    guard !term.isEmpty else { return }
    let inputs = entries.compactMap { item -> ClipSearchInput? in
      guard searchMatches[item.searchRevision] == nil else { return nil }
      return ClipSearchInput(revision: item.searchRevision, content: item.searchable, source: item.sourceName)
    }
    let revisions = Set(inputs.map(\.revision))
    guard revisions != pendingSearch else { return }
    cancelSearch()
    if inputs.reduce(0, { $0 + $1.content.utf8.count }) < 65_536 {
      for input in inputs { searchMatches[input.revision] = input.match(term) }
      return
    }
    pendingSearch = revisions
    searchingHistory = true
    searchTask = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
      let worker = Task.detached(priority: .userInitiated) {
        var results = [UUID: ClipMatch]()
        for input in inputs {
          if Task.isCancelled { break }
          results[input.revision] = input.match(term)
        }
        return results
      }
      let results = await withTaskCancellationHandler {
        await worker.value
      } onCancel: { worker.cancel() }
      guard let self, !Task.isCancelled else { return }
      self.searchMatches.merge(results) { _, new in new }
      self.cachedResults = nil
      self.pendingSearch.removeAll()
      self.searchTask = nil
      self.searchingHistory = false
      self.reconcileSelection()
    }
  }

  func cardTitle(_ item: ClipItem) -> String {
    item.kind == .link ? item.title : matchedExcerpt(item)
  }

  func matchedExcerpt(_ item: ClipItem) -> String {
    guard !searchTerm.isEmpty, let match = searchMatches[item.searchRevision] else { return item.title }
    if let excerpt = match.excerpt {
      if item.kind == .text { return excerpt }
      return item.title.localizedStandardContains(searchTerm) ? item.title : excerpt
    }
    return item.sourceName.map { $0 + " · " + item.title } ?? item.title
  }

  var filtered: [ClipItem] {
    if let cachedResults { return cachedResults }
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if term.isEmpty && group == nil && !pinnedOnly && filter == nil && !colorsOnly { return entries }
    let members = groups.first { $0.id == group }?.members
    let results = entries.filter {
      (!pinnedOnly || $0.pinned) && (members?.contains($0.id) ?? true)
        && (!colorsOnly || $0.isColor)
        && (filter == nil || filter == $0.kind || (filter == .image && $0.hasImageCard))
        && (term.isEmpty || searchMatches[$0.searchRevision]?.found == true)
    }
    cachedResults = results
    return results
  }

  func showGroup(_ id: UUID? = nil, pins: Bool = false) {
    pinnedOnly = pins
    group = id
    filter = nil
    colorsOnly = false
    query = ""
    searchEditing = false
    focusToken += 1
  }
  func addGroup() {
    let name = String(groupName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(20))
    guard !name.isEmpty else { return }
    let entry = ClipGroup(name: name)
    groups.append(entry)
    groupName = ""
    creating = false
    showGroup(entry.id)
  }
  func toggleMembership(_ item: ClipItem, in id: UUID) {
    cancelTransfer()
    guard entries.contains(where: item.isSameCopy(as:)),
      let index = groups.firstIndex(where: { $0.id == id }) else { return }
    if groups[index].members.remove(item.id) == nil { groups[index].members.insert(item.id) }
    if group == id { reconcileSelection() }
  }
  func deleteGroup(_ id: UUID) {
    cancelTransfer()
    if group == id { showGroup() }
    groups.removeAll { $0.id == id }
  }
  func resetSelection() {
    cancelTransfer()
    selectedID = filtered.first?.id
  }
  private func extendSelection(in list: [ClipItem], to end: Int) {
    let anchor = rangeAnchor ?? selectedID
    let start = list.firstIndex { $0.id == anchor } ?? end
    rangeAnchor = list[start].id
    let copies = list[min(start, end)...max(start, end)].map(ClipPosition.init)
    markedCopies = start <= end ? copies : Array(copies.reversed())
    selectedID = list[end].id
  }

  func shift(_ delta: Int, extending: Bool = false) {
    let list = filtered
    guard !list.isEmpty else { return }
    let index = list.firstIndex { $0.id == selectedID } ?? 0
    let end = min(list.count - 1, max(0, index + delta))
    if extending {
      guard end != index else { return }
      feedback = ""
      extendSelection(in: list, to: end)
    } else {
      cancelMultiSelection()
      if end != index { selectedID = list[end].id }
    }
  }
  private func currentSelection() -> [ClipItem]? {
    guard !waitingForOpeningCopy else { return nil }
    if marked.isEmpty {
      guard let selectedID else { return nil }
      return ClipItem.ordered([selectedID], in: filtered)
    }
    guard let items = ClipItem.ordered(marked, in: filtered),
      items.count == markedCopies.count,
      zip(items, markedCopies).allSatisfy({ $0.id == $1.id && $0.searchRevision == $1.revision }) else {
      cancelMultiSelection()
      feedback = "选中的记录已变化，请重新选择。"
      return nil
    }
    return items
  }

  static let mixedSelectionHint = "文件、图片、文本（含链接）需分别合并，按 ⌘↩ 可一起送到暂存区"
  private static let mergeSkipped = "未合并，剪贴板未更改"
  var canMergeSelection: Bool {
    guard marked.count > 1 else { return true }
    guard let items = ClipItem.ordered(marked, in: filtered) else { return false }
    return ClipItem.canMerge(items)
  }

  func select(_ index: Int? = nil, plain: Bool = false, copyOnly: Bool = false) {
    // A fast Return must not paste the previous default while the new
    // pasteboard owner is still adding its privacy markers.
    if index == nil && waitingForOpeningCopy { return }
    let list = filtered
    if index == nil && !marked.isEmpty {
      guard let selected = currentSelection() else { return }
      guard ClipItem.canMerge(selected) else {
        feedback = Self.mergeSkipped
        return
      }
      commit(selected, plain, copyOnly)
    } else {
      let position = index ?? list.firstIndex { $0.id == selectedID } ?? 0
      guard list.indices.contains(position) else { return }
      commit([list[position]], plain, copyOnly)
    }
  }
  func useSelection(copyOnly: Bool = false, plain: Bool = false) {
    select(plain: plain, copyOnly: copyOnly)
  }
  func island(_ item: ClipItem? = nil) {
    if let item {
      guard entries.contains(where: item.isSameCopy(as:)) else { return }
      if !marked.contains(item.id) {
        collect([item])
        return
      }
    }
    if let items = currentSelection() { collect(items) }
  }
  func choose(_ selection: ClipItem, modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags) {
    let list = filtered
    guard let end = list.firstIndex(where: selection.isSameCopy(as:)) else { return }
    let item = list[end]
    searchEditing = false
    feedback = ""
    if modifiers.contains(.command) {
      rangeAnchor = nil
      if let index = marked.firstIndex(of: item.id) {
        markedCopies.remove(at: index)
        selectedID = marked.last ?? item.id
        return
      } else {
        markedCopies.append(ClipPosition(item))
      }
    } else if modifiers.contains(.shift) {
      extendSelection(in: list, to: end)
      return
    } else {
      commit([item], false, false)
      return
    }
    selectedID = item.id
  }
  func pin(_ item: ClipItem, now: Date = Date()) {
    cancelTransfer()
    guard entries.contains(where: item.isSameCopy(as:)) else { return }
    // A pin must not revive expired content. Unpinning an old favorite
    // removes it immediately, before any observer can see it as unpinned.
    history.expire(after: lifetime(), now: now, unpinning: item.id)
    history.togglePin(item.id)
    if filtered.contains(where: { $0.id == item.id }) { selectedID = item.id }
  }
  func remove(_ item: ClipItem) {
    cancelTransfer()
    guard entries.contains(where: item.isSameCopy(as:)) else { return }
    removeVisible([item.id])
  }

  func markAllVisible() {
    let visible = filtered
    guard !visible.isEmpty else { return }
    _ = cancelPreview()
    rangeAnchor = nil
    markedCopies = visible.map(ClipPosition.init)
    feedback = ""
  }

  func deleteSelection() {
    guard let requested = currentSelection(), let first = requested.first else { return }
    _ = cancelPreview()
    if requested.count == 1 {
      removeVisible([first.id])
    } else {
      pendingRemoval = Dictionary(uniqueKeysWithValues: requested.map { ($0.id, $0.searchRevision) })
      pendingDeletionCount = requested.count
      confirmingClear = true
    }
  }

  func requestClear() {
    pendingRemoval = nil
    pendingDeletionCount = 0
    confirmingClear = true
  }

  func cancelRemoval() {
    pendingRemoval = nil
    pendingDeletionCount = 0
    confirmingClear = false
  }

  func confirmRemoval() {
    guard confirmingClear else { return }
    let versions = pendingRemoval
    cancelRemoval()
    guard let versions else { clear(); return }
    // A repeat copy can reuse the ID with different rich text or source data.
    let unchanged = filtered.filter { versions[$0.id] == $0.searchRevision }
    removeVisible(Set(unchanged.map(\.id)))
  }

  var lifetime: () -> Int = { 0 }
  var pageDuration: () -> TimeInterval = { 0 }
  private struct UndoBatch {
    var cards: [(Int, ClipItem)]
    var groups: [ClipGroup]
    let deadline: Date
    var inheritedPins = Set<UUID>()
    var backup: ClipHistory.BackupBoundary?
  }
  @Published private var undoBatches = [UndoBatch]()
  private var undoTimeout: Task<Void, Never>?
  var undoDeadline: Date? { undoBatches.last?.deadline }
  var canUndoRemoval: Bool { undoDeadline != nil }
  var deletedCount: Int { undoBatches.last?.cards.count ?? 0 }

  // A delayed startup restore may contain pins and groups for any still
  // undoable copy. Only keep the IDs belonging to that deletion.
  func mergeUndoMetadata(pins: Set<UUID>, groups: [ClipGroup], saved: [ClipItem]) {
    guard !undoBatches.isEmpty else { return }
    let boundary = ClipHistory.BackupBoundary(saved)
    var batches = undoBatches
    for i in batches.indices {
      let pending = Set(batches[i].cards.map { $0.1.id })
      batches[i].inheritedPins = pins.intersection(pending)
      batches[i].backup = boundary
      batches[i].groups += Self.memberships(groups, for: pending)
    }
    undoBatches = batches
  }

  private static func memberships(_ groups: [ClipGroup], for ids: Set<UUID>) -> [ClipGroup] {
    groups.compactMap { group in
      let members = group.members.intersection(ids)
      return members.isEmpty ? nil : ClipGroup(id: group.id, name: group.name, members: members)
    }
  }

  func discardUndo() {
    undoTimeout?.cancel()
    undoTimeout = nil
    if !undoBatches.isEmpty { undoBatches.removeAll() }
  }

  // A single timer observes both independent ten-second undo windows and
  // the original retention limits. Neither reopening nor undo renews either.
  func refreshUndo(after seconds: Int, now: Date = Date()) {
    undoTimeout?.cancel()
    undoTimeout = nil
    guard !undoBatches.isEmpty else { return }
    let cutoff = now.addingTimeInterval(-Double(seconds))
    var batches = undoBatches.filter { $0.deadline > now }
    if seconds > 0 {
      for i in batches.indices {
        batches[i].cards.removeAll { !$0.1.pinned && $0.1.date <= cutoff }
      }
      batches.removeAll { $0.cards.isEmpty }
    }
    // Rapid deletion interleaved with new copies must still fit one history.
    var bytes = 0, count = 0
    for i in batches.indices.reversed() {
      count += batches[i].cards.count
      bytes += batches[i].cards.reduce(0) { $0 + $1.1.byteCount }
      if count > history.capacity || bytes > ClipHistory.byteLimit {
        batches.removeFirst(i + 1)
        break
      }
    }
    undoBatches = batches
    guard var wake = batches.map(\.deadline).min() else { return }
    if seconds > 0 {
      for batch in batches {
        for (_, item) in batch.cards where !item.pinned {
          wake = min(wake, item.date.addingTimeInterval(Double(seconds)))
        }
      }
    }
    let delay = max(0, wake.timeIntervalSince(now))
    undoTimeout = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      guard !Task.isCancelled, let self else { return }
      self.refreshUndo(after: self.lifetime())
    }
  }

  func undoRemoval() {
    guard let batch = undoBatches.popLast() else { return }
    cancelTransfer()
    refreshUndo(after: lifetime())
    guard batch.deadline > Date() else { return }
    let restored = history.restore(batch.cards, lifetime: lifetime(), inheritedPins: batch.inheritedPins,
                                   backup: batch.backup)
    guard !restored.isEmpty else {
      feedback = "记录已过期、重复或空间不足"
      return
    }
    for old in batch.groups {
      guard let index = groups.firstIndex(where: { $0.id == old.id }) else { continue }
      groups[index].members.formUnion(old.members.intersection(restored))
    }
    reconcileSelection()
    if let first = filtered.first(where: { restored.contains($0.id) }) { selectedID = first.id }
    feedback = "已恢复 \(restored.count) 条记录"
  }

  func clean(_ ids: Set<UUID>) {
    cancelTransfer()
    removeVisible(ids.intersection(entries.filter { !$0.pinned }.map(\.id)), all: true)
    reconcileSelection()
  }
  private func removeVisible(_ ids: Set<UUID>, all: Bool = false) {
    let visible = all ? entries : filtered
    let actual = ids.intersection(visible.map(\.id))
    guard !actual.isEmpty else { return }
    let survivor = selectedID.flatMap { id in actual.contains(id) ? nil : id }
    let index = visible.firstIndex { actual.contains($0.id) } ?? 0
    let remaining = visible.filter { !actual.contains($0.id) }
    let next = survivor ?? (remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)].id)
    let removed = entries.enumerated().compactMap { index, item in
      actual.contains(item.id) ? (index, item.undoSnapshot) : nil
    }
    undoBatches.append(UndoBatch(cards: removed, groups: Self.memberships(groups, for: actual),
                                 deadline: Date().addingTimeInterval(10)))
    refreshUndo(after: lifetime())
    history.remove(actual)
    selectedID = next
    feedback = ""
  }

  func clear() {
    cancelRemoval()
    history.clear()
    groups.removeAll()
    didClearHistory()
    showGroup()
  }
}

private final class ClipWindow: NSPanel {
  weak var host: NSHostingView<ClipStrip?>?
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  var state: ClipState!
  override func cancelOperation(_ sender: Any?) { state.close() }

  private func handle(_ event: NSEvent) -> Bool {
    if state.pendingLinkPrompt != nil {
      if event.keyCode == 53 { state.pendingLinkPrompt = nil; return true }
      return false
    }
    let text = firstResponder as? NSTextView
    if text?.hasMarkedText() == true || attachedSheet != nil { return false }
    let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if state.creating || state.confirmingClear {
      if event.keyCode == 53 {
        state.creating = false
        state.cancelRemoval()
        state.focusToken += 1
        return true
      }
      if event.keyCode == 36 || event.keyCode == 76 {
        if state.creating { state.addGroup() }
        else if state.pendingDeletionCount > 0 && !event.isARepeat {
          state.confirmRemoval()
          state.searchToken += 1
        }
        return true
      }
      return false
    }
    let editingSearch = text != nil && state.searchEditing
    if mods == .command {
      if event.keyCode == 36 || event.keyCode == 76 {
        if !event.isARepeat { state.island() }
        return true
      }
      let key = event.charactersIgnoringModifiers
      if key == "f" {
        state.searchEditing = true
        state.searchToken += 1
        return true
      }
      if key == "z", !editingSearch {
        if !event.isARepeat { state.undoRemoval() }
        return true
      }
      if key == "a", !editingSearch {
        if !event.isARepeat { state.markAllVisible() }
        return true
      }
      if key == "w" {
        state.close()
        return true
      }
      if key == "c", (text?.selectedRange().length ?? 0) == 0 {
        state.select(copyOnly: true)
        return true
      }
      if let key, let number = Int(key), (1...9).contains(number) {
        state.select(number - 1)
        return true
      }
    }
    if mods.isEmpty || mods == .shift {
      switch event.keyCode {
      case 36, 76:
        if !event.isARepeat { state.select(plain: mods == .shift) }
        return true
      case 49 where mods.isEmpty && !editingSearch:
        guard let item = state.spaceTarget else { return state.waitingForOpeningCopy }
        if !event.isARepeat { state.performSpace(on: item) }
        return true
      case 51, 117:
        guard mods.isEmpty, !editingSearch else { return false }
        if !event.isARepeat { state.deleteSelection() }
        return true
      case 53:
        if state.cancelPreview() { return true }
        if state.searchEditing {
          state.searchEditing = false
          state.searchToken += 1
        } else if !state.marked.isEmpty {
          state.cancelMultiSelection()
        } else {
          state.close()
        }
        return true
      case 123, 124, 125, 126:
        // Leave native text selection and cursor movement to the field editor.
        if editingSearch && mods == .shift { return false }
        if editingSearch, !state.query.isEmpty, event.keyCode == 123 || event.keyCode == 124 {
          return false
        }
        state.searchEditing = false
        state.shift(event.keyCode == 123 || event.keyCode == 126 ? -1 : 1, extending: mods == .shift)
        return true
      default: break
      }
    }
    return false
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    handle(event) || super.performKeyEquivalent(with: event)
  }
  override func sendEvent(_ event: NSEvent) {
    if event.type == .scrollWheel, attachedSheet == nil, state.pendingLinkPrompt == nil,
      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
      abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), !state.filtered.isEmpty
    {
      // Discrete wheels report lines, precise devices report points.
      state.wheelScroll.send(-event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 48))
      return
    }
    if event.type == .flagsChanged { state.showNumbers = event.modifierFlags.contains(.command) }
    if event.type == .keyDown && handle(event) { return }
    super.sendEvent(event)
  }
}

@MainActor
final class ClipboardController: NSObject, NSWindowDelegate {
  private let model: Model
  private let board: NSPasteboard
  let state: ClipState
  private var subscriptions = Set<AnyCancellable>()
  private var timer: Timer?
  private var resumeTimer: Timer?
  private var expiryTimer: Timer?
  private var sessionActive = true
  private var window: ClipWindow?
  private let preview = ClipPicturePanel()
  var previewID: UUID? { preview.currentID }
  private var origin: NSRunningApplication?
  private lazy var relay = PasteRelay(notice: model.notice)
  private var backup: ClipBackup?
  private weak var localEditor: NSTextView?
  var isVisible: Bool { window?.isVisible == true }
  var frame: NSRect? { window?.frame }

  // A click in a SwiftUI card can also reach AppKit's global monitor while
  // the button is tracking. Only an outside click should dismiss the strip.
  func containsClick(at point: NSPoint) -> Bool {
    guard let window, window.isVisible else { return false }
    return window.frame.contains(point) || preview.contains(point)
  }

  init(model: Model, board: NSPasteboard = .general) {
    self.model = model
    self.board = board
    state = ClipState(ClipHistory(board: board))
    super.init()
    // Hiding the app can make isVisible false without a key-window callback.
    // Close the panel before AppKit can queue it for restoration on unhide.
    NotificationCenter.default.publisher(for: NSApplication.willHideNotification, object: NSApp)
      .sink { [weak self] _ in self?.dismiss() }
      .store(in: &subscriptions)
    state.lifetime = { [weak model] in model?.clipLifetime ?? 0 }
    state.pageDuration = { [weak model] in model?.profile.pageDuration ?? 0 }
    state.close = { [weak self] in self?.cancel() }
    state.endPreview = { [weak self] in self?.preview.close() ?? false }
    state.showPreview = { [weak self] item in
      guard let self, let window = self.window, window.isVisible else { return }
      if self.preview.currentID == item.id {
        self.preview.close()
      } else {
        self.state.selectedID = item.id
        // Switching cards with an open preview also runs the selection observer.
        if self.preview.currentID != item.id { self.preview.show(item, above: window) }
      }
    }
    state.$selectedID.removeDuplicates().sink { [weak self] id in
      guard let self, let previous = self.preview.currentID, previous != id else { return }
      guard let window = self.window, let next = self.state.filtered.first(where: { $0.id == id }),
        next.hasImageCard, self.state.allowsPreview(next)
      else {
        self.preview.close()
        return
      }
      if next.canPreview {
        self.preview.show(next, above: window)
      } else {
        self.preview.close()
        self.state.awaitThumbnail(next)
      }
    }.store(in: &subscriptions)
    state.quickAI = { [weak self] selection,task in
      guard let self, let item = self.currentItems([selection])?.first,
        let text = CommandInput(item.payload).text,
        let shown = CommandInput(selection.payload).text, text.utf8.elementsEqual(shown.utf8)
      else { return }
      if let error = self.model.quickAI(text,task) {self.state.feedback=error}
    }
    state.commands = { [weak self] selection in
      guard let self, let item = self.currentItems([selection])?.first else { return }
      self.model.openCommands(CommandInput(item))
    }
    state.useSuggestion = { [weak self] selection in
      guard let self, let item = self.currentItems([selection])?.first,
        let suggestion = item.suggestion else { return }
      if self.board.name == .general, let opened = suggestion.openTarget() {
        if opened { self.dismiss() }
        else { self.state.feedback = "无法打开目标" }
        return
      }
      guard let result = suggestion.output(item.searchable) else {
        self.state.feedback = "无法转换这段内容"
        return
      }
      self.board.clearContents()
      self.state.feedback = self.board.setString(result, forType:.string) ? "已复制转换结果" : "复制失败"
    }
    state.collect = { [weak self] selection in
      self?.submit(selection, to: .shelf)
    }
    model.$groupName.removeDuplicates().dropFirst().sink { [weak state] _ in
      if state?.imageTransfer?.targetGroup != nil { state?.cancelTransfer() }
    }.store(in: &subscriptions)
    state.settings = { [weak self] in
      self?.state.cancelTransfer()
      self?.model.openClipSettings()
    }
    state.pause = { [weak self] seconds in
      self?.state.cancelTransfer()
      self?.model.pausedUntil = Date().addingTimeInterval(Double(seconds))
    }
    state.toggleRecording = { [weak self] in
      guard let self else { return }
      self.state.cancelTransfer()
      if let until = self.model.pausedUntil, until > Date() { self.model.pausedUntil = nil } else { self.model.recordClips.toggle() }
    }
    state.commit = { [weak self] selection, plain, copy in
      self?.submit(selection, to: .clipboard(plain: plain, copyOnly: copy))
    }
  }

  // A context menu can outlive its card. Revalidate every selected copy
  // before copying, opening a link or transferring data to the persistent shelf.
  private func currentItems(_ selection: [ClipItem]) -> [ClipItem]? {
    state.cancelTransfer()
    let history = state.history
    history.expire(after: model.clipLifetime)
    guard let items = ClipItem.ordered(selection.map(\.id), in: history.items),
      zip(items, selection).allSatisfy({ $0.isSameCopy(as: $1) }) else {
      state.feedback = "记录已过期、变化或移除，请重新选择。"
      return nil
    }
    return items
  }

  private func startBackup() {
    let backup = ClipBackup(clearDefaults: .standard)
    self.backup = backup
    backup.report = { [weak model, weak backup] message in
      if message.isEmpty { model?.lastBackup = backup?.lastSavedAt }
      if model?.clipBackupError != message { model?.clipBackupError = message }
    }
    backup.start(state, enabled: model.backupClips)
    model.$backupClips.dropFirst().sink { [weak backup] enabled in
      backup?.setEnabled(enabled)
    }.store(in: &subscriptions)
  }

  func start(session: MemorySessionMonitor? = nil) {
    let session = session ?? .shared
    if board.name == .general {
      model.clipState = state
      model.backupNow = { [weak self] in self?.flushBackup() ?? false }
      if session.active || !model.backupClips {
        startBackup()
      } else {
        // The history key is only accessible when unlocked. A login item
        // launched behind the lock screen must not treat that as a bad backup.
        session.$active.first { $0 }.sink { [weak self] _ in
          self?.startBackup()
        }.store(in: &subscriptions)
      }
    }
    model.$clipCapacity.sink { [weak self] in self?.state.history.capacity = $0 }.store(in: &subscriptions)
    model.$excludedApps.sink { [weak self] apps in
      self?.state.history.excludedApps = Set(apps.keys.map { $0.lowercased() })
    }.store(in: &subscriptions)
    model.$clipLifetime.sink { [weak self] seconds in
      guard let self else { return }
      self.state.refreshUndo(after: seconds)
      self.expiryTimer?.invalidate()
      self.expiryTimer = nil
      // @Published sends the new value before model.clipLifetime changes.
      // Use it even if expiry synchronously refreshed the list of cards.
      defer { self.state.refreshLinkExpiry(in: self.state.history.items, after: seconds) }
      guard seconds > 0 else { return }
      self.state.history.expire(after: seconds)
      let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.state.history.expire(after: seconds)
        }
      }
      timer.tolerance = 3
      self.expiryTimer = timer
      RunLoop.main.add(timer, forMode: .common)
    }.store(in: &subscriptions)
    model.$recordClips.combineLatest(model.$pausedUntil, session.$active).sink { [weak self] recording, until, active in
      guard let self else { return }
      self.sessionActive = active
      self.resumeTimer?.invalidate()
      let delay = until?.timeIntervalSinceNow ?? 0
      let enabled = active && recording && delay <= 0
      if let until, delay > 0 {
        let timer = Timer(fire: until, interval: 0, repeats: false) { [weak self] _ in
          MainActor.assumeIsolated { self?.model.pausedUntil = nil }
        }
        self.resumeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
      }
      self.state.enabled = enabled
      self.timer?.invalidate()
      self.timer = nil
      // Skip the suspended interval on resume, including a new pasteboard
      // owner that appeared after the last poll but before the lock.
      self.state.history.ignoreCurrent()
      if !active {
        self.state.discardUndo()
        self.state.cancelTransfer()
        self.relay.reset()
        self.dismiss()
      } else if enabled {
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
          MainActor.assumeIsolated {
            guard let self, self.sessionActive, self.state.enabled else { return }
            self.state.history.poll()
          }
        }
        timer.tolerance = 0.045
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
      }
    }.store(in: &subscriptions)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(sleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
  }

  func flushBackup() -> Bool { backup?.flush() ?? true }

  @objc private func sleep() {
    state.history.cancelPendingRead()
    state.discardUndo()
    dismiss()
    _ = flushBackup()
  }
  func stop() {
    resumeTimer?.invalidate()
    dismiss()
    timer?.invalidate()
    expiryTimer?.invalidate()
    subscriptions.removeAll()
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    backup?.stop()
    backup = nil
    state.history.clear()
  }

  private func makeWindow(size: NSSize) -> ClipWindow {
    let frame = NSRect(origin: .zero, size: size)
    let panel = ClipWindow(
      contentRect: frame, styleMask: [.borderless],
      backing: .buffered, defer: false)
    panel.title = "剪贴板历史"
    panel.state = state
    panel.level = .popUpMenu
    panel.collectionBehavior = [
      .canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary,
    ]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.isRestorable = false
    panel.delegate = self
    let container = NSView(frame: frame)
    let host = NSHostingView<ClipStrip?>(rootView: state.mountStrip())
    panel.host = host
    host.sizingOptions = []
    container.addGlass(radius: 0)
    host.frame = frame
    host.autoresizingMask = [.width, .height]
    container.addSubview(host)
    panel.contentView = container
    return panel
  }

  // Anchor to the physical display, including its Dock area, even on offset displays.
  static func stripFrame(in display: NSRect) -> NSRect {
    NSRect(x: display.minX, y: display.minY, width: display.width, height: 324)
  }

  func toggle() {
    guard sessionActive else { return }
    if isVisible {
      cancel()
      return
    }
    guard
      let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
        ?? NSScreen.main
    else { return }
    relay.reset()
    if board.name == .general {
      origin = NSWorkspace.shared.frontmostApplication
      localEditor = NSApp.keyWindow?.firstResponder as? NSTextView
    }
    state.showNumbers = false
    state.enabled = model.recordClips && (model.pausedUntil ?? .distantPast) <= Date()
    state.refreshUndo(after: model.clipLifetime)
    state.history.prepareForDisplay(recording: state.enabled, lifetime: model.clipLifetime)
    state.feedback = model.clipBackupError
    if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny {
      state.feedback = "系统已阻止读取剪贴板，请在系统设置中允许从其他 App 粘贴。"
    }
    state.canPaste =
      board.name == .general && model.autoPaste && origin != nil
      && (origin == NSRunningApplication.current ? localEditor != nil : PasteRelay.allowed)
    state.creating = false
    state.cancelRemoval()
    state.showGroup()
    let destination = Self.stripFrame(in: screen.frame)
    let size = destination.size
    if let window, window.frame.size == size {
      window.host?.rootView = state.mountStrip()
    } else {
      window = makeWindow(size: size)
    }
    guard let window else { return }
    window.setFrame(destination, display: true)
    if board.name == .general {
      NSApp.activate(ignoringOtherApps: true)
      window.makeKeyAndOrderFront(nil)
    } else {
      // Private boards have no external paste target. Avoid taking focus.
      window.orderFront(nil)
    }
    state.focusToken += 1
    if model.motion && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
      let view = window.contentView
    {
      view.wantsLayer = true
      let slide = CABasicAnimation(keyPath: "transform.translation.y")
      slide.fromValue = view.isFlipped ? size.height : -size.height
      slide.toValue = 0
      slide.duration = 0.23
      slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.19, 0.82, 0.32, 1)
      view.layer?.add(slide, forKey: "slideUp")
    }
  }

  func dismissIfOutside(_ clicked: NSWindow?) {
    if let clicked, clicked !== window, clicked.parent !== window,
      clicked.level.rawValue < NSWindow.Level.popUpMenu.rawValue
    {
      dismiss()
    }
  }

  func windowDidResignKey(_ notification: Notification) {
    guard let window, window === notification.object as? NSWindow,
      let session = state.historySession else { return }
    // Reopening can reuse this same window before the queued check runs.
    DispatchQueue.main.async { [weak self] in
      guard let self, self.state.historySession == session, self.window?.isKeyWindow == false else { return }
      self.dismiss()
    }
  }

  func dismiss() {
    state.pendingLinkPrompt = nil
    _ = state.cancelPreview()
    guard state.historySession != nil || isVisible else { return }
    state.unmountStrip()
    if !state.enabled { state.discardUndo() }
    window?.orderOut(nil)
    // Keep recording copies, but detach the card views and their timelines while hidden.
    window?.host?.rootView = nil
    origin = nil
    localEditor = nil
    state.query = ""
    state.cancelMultiSelection()
  }

  private func cancel() {
    let target = origin
    dismiss()
    if board.name == .general { relay.restore(target) }
  }

  private enum Destination {
    case shelf
    case clipboard(plain: Bool, copyOnly: Bool)
  }

  private func submit(_ selection: [ClipItem], to destination: Destination) {
    guard let items = currentItems(selection) else { return }
    guard let transfer = ClipImageTransfer(items, model: model, history: state.history) else {
      state.feedback = "无法确认原图，请重新复制。"
      return
    }
    if transfer.images.isEmpty {
      deliver(items, to: destination, checked: [:])
      return
    }
    // Only the URLs and copy identities survive the await. Re-resolve the
    // entire batch before replacing the pasteboard or adding its first item.
    let session = state.historySession
    let targetGroup: String? = if case .shelf = destination { model.groupName } else { nil }
    let pending = targetGroup == nil ? transfer.pendingWrite : nil
    state.feedback = ClipState.checkingImages
    let task = Task { [weak self] in
      let checked = try? await CommandImageSource.validate(transfer.images, rendered: nil, pendingWrite: pending)
      guard let self, !Task.isCancelled else { return }
      let live: [ClipItem]?
      if checked != nil, self.state.historySession == session, targetGroup == nil || targetGroup == self.model.groupName {
        live = transfer.currentItems(in: self.state.history, lifetime: self.model.clipLifetime)
      } else { live = nil }
      guard !Task.isCancelled else { return }
      self.state.imageTransfer = nil
      self.state.feedback = ""
      guard self.state.historySession == session, let live, let checked else {
        self.state.feedback = "原图或剪贴板内容已变化，请重新选择。"
        return
      }
      if case .shelf = destination, transfer.conflicts(with: self.model, checked: checked) {
        self.state.feedback = "当前分组已有这张图片的其他版本，请先切换分组。"
        return
      }
      self.deliver(live, to: destination, checked: checked, pending: pending)
    }
    state.imageTransfer = (task, targetGroup)
  }

  private func deliver(_ items: [ClipItem], to destination: Destination,
                       checked: [URL: CommandImageSource.Identity], pending: ClipHistory.PendingWrite? = nil) {
    if case .clipboard(let plain, let copyOnly) = destination {
      choose(items, plain: plain, copyOnly: copyOnly, pending: pending)
      return
    }
    guard model.canEditShelf else {
      state.feedback = "请先结束岛内的当前操作。"
      return
    }
    let staging = NSPasteboard.withUniqueName()
    defer { staging.releaseGlobally() }
    var completed = 0
    for item in items {
      if case .files(let urls) = item.payload {
        model.add(urls, refreshImages: false, checkedImages: checked)
        completed += 1
        continue
      }
      let accepted = autoreleasepool {
        state.history.stage(item, on: staging) && model.accept(staging)
      }
      if accepted { completed += 1 }
    }
    guard completed > 0 else {
      state.feedback = "未能加入Islet。"
      return
    }
    dismiss()
    if completed < items.count { model.error = "已加入 \(completed) 项，部分项目未能加入。" }
    model.present()
  }

  private func choose(_ items: [ClipItem], plain: Bool, copyOnly: Bool, pending: ClipHistory.PendingWrite?) {
    guard isVisible, !items.isEmpty else { return }
    let recipient = origin
    let editor = localEditor
    switch state.history.write(items, plain: plain, pending: pending) {
    case .copied: break
    case .changed:
      state.feedback = "剪贴板内容已变化，请重新选择。"
      return
    case .failed:
      state.feedback = "这些内容无法一起粘贴，按 ⌘↩ 可一起送到Islet。"
      return
    }
    let change = board.changeCount
    dismiss()
    guard board.name == .general else { return }
    if recipient == NSRunningApplication.current, let editor, !copyOnly && model.autoPaste,
      let owner = editor.window, owner.isVisible, editor.isEditable
    {
      owner.makeKeyAndOrderFront(nil)
      owner.makeFirstResponder(editor)
      editor.paste(nil)
      return
    }
    relay.deliver(to: recipient, change: change, paste: model.autoPaste && !copyOnly)
  }
}
