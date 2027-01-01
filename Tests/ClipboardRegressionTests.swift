import AppKit
import CryptoKit

@MainActor
enum ClipboardRegressionTests {
  static func waitForRestore(_ backup: ClipBackup) async throws {
    for _ in 0..<500 where backup.isRestoring { try await Task.sleep(for: .milliseconds(10)) }
    precondition(!backup.isRestoring)
  }

  private static func checkLinkAndSpaceHint(_ board: NSPasteboard) {
    let state = ClipState(ClipHistory(board: board))
    func copyText(_ text: String) -> ClipItem {
      board.clearContents()
      precondition(board.setString(text, forType: .string))
      state.history.poll()
      return state.history.items.first { CommandInput($0.payload).text == text }!
    }
    let address = "https://example.invalid/" + String(repeating: "x", count: 250) + "?id=synthetic"
    var sent = [String]()
    state.quickAI = { item, _ in sent.append(CommandInput(item.payload).text!) }
    func checkConfirmation(_ text: String) {
      let card = copyText(text)
      precondition(card.kind == .link)
      state.requestQuickAI(card, task: "翻译")
      precondition(sent.isEmpty && state.pendingLinkItem?.id == card.id)
      precondition(CommandInput(state.pendingLinkItem!.payload).text!.utf8.elementsEqual(text.utf8))
      state.pendingLinkPrompt = nil
    }
    for prefix in ["\u{200B}", "\u{200E}", "\u{2060}", "\u{200C}", " \t\u{200B}", "\u{E0100}"] {
      checkConfirmation(prefix + address)
    }
    for scheme in ["htt\tps", "ht\ntps", "ht\rtps"] {
      checkConfirmation(scheme + "://example.invalid/path?id=synthetic")
    }
    let text = "htt\u{200D}ps://example.invalid/"
    let legacy = ClipItem(kind: .text, title: text, detail: "", searchable: text,
                          payload: .text(text, url: nil, formats: [:]), byteCount: text.utf8.count)
    precondition(ClipRecord(legacy).item().kind == .link)
    state.history.clear()
    let link = copyText(address), color = copyText("#33aaff")
    state.selectedID = color.id
    var previewed = [UUID]()
    let generation = board.changeCount
    state.showPreview = { previewed.append($0.id) }
    state.useSuggestion = { _ in preconditionFailure("Space must not apply a suggestion") }
    state.commands = { _ in preconditionFailure("Space must not open a command panel") }
    precondition(state.spaceTarget?.id == color.id && state.spaceHint == "空格  查看全文")
    state.performSpace(on: state.spaceTarget!)
    state.markAllVisible()
    state.selectedID = link.id
    precondition(state.marked.count == 2 && state.canMergeSelection)
    precondition(state.spaceTarget?.id == link.id && state.spaceHint == "空格  查看全文")
    state.performSpace(on: state.spaceTarget!)
    precondition(previewed == [color.id, link.id] && board.changeCount == generation)
    var committed = [UUID]()
    state.commit = { items, _, _ in committed = items.map(\.id) }
    state.useSelection()
    precondition(committed == state.marked)
    state.searchEditing = true
    precondition(state.spaceHint == nil)
    board.clearContents()
    print("PASS · hidden links require confirmation, Space only previews and links merge with text")
  }

  private static func checkUndoStack(_ board: NSPasteboard) {
    let state = ClipState(ClipHistory(board: board))
    func copy(_ value: String) -> ClipItem {
      board.clearContents()
      precondition(board.setString(value, forType: .string))
      state.history.poll()
      return state.history.items[0]
    }
    let first = copy("First"), second = copy("Second")
    let group = ClipGroup(name: "Undo", members: [first.id, second.id])
    state.groups = [group]
    _ = state.mountStrip()
    state.remove(first)
    let original = state.undoDeadline!
    state.remove(second)
    precondition(state.history.items.isEmpty && state.deletedCount == 1)
    state.unmountStrip()
    _ = state.mountStrip()
    state.undoRemoval()
    precondition(state.history.items.map(\.id) == [second.id] && state.undoDeadline == original)
    precondition(state.groups[0].members == [second.id])
    state.undoRemoval()
    precondition(state.history.items.map(\.id) == [second.id, first.id] && !state.canUndoRemoval)
    precondition(state.groups == [group])
    state.remove(first)
    state.refreshUndo(after: 0, now: state.undoDeadline!)
    state.undoRemoval()
    precondition(state.history.items.map(\.id) == [second.id] && !state.canUndoRemoval)
    state.remove(second)
    state.refreshUndo(after: 1, now: second.date.addingTimeInterval(1))
    precondition(!state.canUndoRemoval)
    state.remove(copy("Paused"))
    precondition(state.canUndoRemoval)
    state.enabled = false
    precondition(!state.canUndoRemoval)
    state.enabled = true
    state.remove(copy("Cleared"))
    state.history.clear()
    precondition(!state.canUndoRemoval)
    state.unmountStrip()
    print("PASS · sequential undo restores group membership, obeys the original deadline and clears on pause or erase")
  }

  static func run() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    checkLinkAndSpaceHint(board)
    checkUndoStack(board)
    let history = ClipHistory(board: board)
    let state = ClipState(history)
    func copy(_ value: String?, url: String? = nil, html: String? = nil, rtf: String? = nil) {
      let item = NSPasteboardItem()
      if let value { precondition(item.setString(value, forType: .string)) }
      if let url { precondition(item.setString(url, forType: .URL)) }
      if let html { precondition(item.setData(Data(html.utf8), forType: .html)) }
      if let rtf { precondition(item.setData(Data(rtf.utf8), forType: .rtf)) }
      board.clearContents()
      precondition(board.writeObjects([item]))
      history.poll()
    }

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let key = SymmetricKey(size: .bits256)
    func store() -> ClipStore { ClipStore(directory: directory, key: { _ in key }) }
    try checkWideBackup(directory: directory, store: store)
    let token = "sk-" + String(repeating: "X", count: 24)
    let safeURL = "https://example.invalid/"
    let sensitiveURL = safeURL + "?id=" + token
    let encodedURL = sensitiveURL.replacingOccurrences(of: "sk-", with: "%73k%2D")
    let html = #"<a href="\#(encodedURL)">Preview</a>"#
    let rtf = #"{\rtf1\ansi{\field{\*\fldinst HYPERLINK "\#(sensitiveURL)"}{\fldrslt Preview}}}"#
    let entities = ["&lowbar;", "&UnderBar;", "&#0000000000095;", "&#x00000000005F;",
                    "&#95", "&percnt;5F", "&fjlig;", "&#9;", "&Tab;", "&#x0a;", "&#13;",
                    "&ZeroWidthSpace;", "&zwj;", "&zwnj;", "&shy;", "&#8203;", "\u{feff}",
                    "&NewLine;", "\t", "\n", "\r\n"].map { separator in
      let hidden = "sk-" + String(repeating: "K", count: 10) + separator + String(repeating: "Z", count: 18)
      return #"<a href="\#(safeURL)?id=\#(hidden)">Preview</a>"#
    }
    var split = ["{\\b \(token.suffix(12))}", "{\(token.suffix(12))}", "\\i \(token.suffix(12))"]
      .map { "{\\rtf1\\ansi " + token.dropLast(12) + $0 + "}" }
    for escaped in [#"\u88\'58"#, #"\uc2\u88??"#, #"\'58"#] {
      split.append("{\\rtf1\\ansi " + token.dropLast(12) + "{\\b" + escaped + token.suffix(11) + "}}")
    }
    let inline = ["</span><span>", "<!-- note -->", "<b></b>"].map {
      "<span>" + token.dropLast(12) + $0 + token.suffix(12) + "</span>"
    }
    for raw in split {
      precondition(NSAttributedString(rtf: Data(raw.utf8), documentAttributes: nil)?.string == token)
    }

    // Simulate a link that was admitted by an older version, including its group.
    let legacy = ClipItem(kind: .link, title: sensitiveURL, detail: "example.invalid",
      searchable: sensitiveURL, payload: .text("Preview", url: sensitiveURL, formats: [:]),
      byteCount: sensitiveURL.utf8.count + 7)
    let formats = [(NSPasteboard.PasteboardType.html, html), (.rtf, rtf)]
      + (entities + inline).map { (.html, $0) } + split.map { (.rtf, $0) }
    let rich = formats.map { type, value in
      ClipItem(kind: .text, title: "Preview", detail: "", searchable: "Preview",
               payload: .text("Preview", url: nil, formats: [type.rawValue: Data(value.utf8)]),
               byteCount: value.utf8.count + 7)
    }
    let previous = [legacy] + rich
    let group = ClipGroup(name: "Saved", members: Set(previous.map(\.id)))
    try store().save(.init(items: previous, groups: [group]), records: previous.map(ClipRecord.init))
    let backup = ClipBackup(store: store())
    backup.start(state, enabled: true)
    defer { backup.stop() }
    try await waitForRestore(backup)
    precondition(history.items.isEmpty && state.groups.first?.members.isEmpty == true)
    copy(token)
    copy(token, url: safeURL)
    copy(nil, url: sensitiveURL)
    copy("Preview", url: sensitiveURL)
    let ascii = safeURL + "sk-" + String(repeating: "K", count: 24)
    let lookalike = ascii.replacingOccurrences(of: "K", with: "\u{212a}")
    precondition(lookalike == ascii && !lookalike.utf8.elementsEqual(ascii.utf8))
    precondition(ClipPayload.containsAPIKey(lookalike, url: ascii))
    copy("Preview", url: encodedURL)
    copy(encodedURL)
    copy("Preview", html: html)
    for value in entities + inline { copy("Preview", html: value) }
    for raw in split { copy("Preview", rtf: raw) }
    copy("Preview", rtf: rtf)
    copy("Preview", html: html.replacingOccurrences(of: "%2D", with: "&#x2d;"))
    let wide = html.replacingOccurrences(of: "%2D", with: "&#x2d;")
      .replacingOccurrences(of: "%73", with: "%2573")
    for encoding: String.Encoding in [.utf16LittleEndian, .utf16BigEndian] {
      let formats = [NSPasteboard.PasteboardType.html.rawValue: wide.data(using: encoding)!]
      precondition(ClipPayload.containsAPIKey("Preview", url: nil, formats: formats))
    }
    copy("Preview", rtf: rtf.replacingOccurrences(of: "sk-", with: #"sk\'2d"#))
    copy(String(repeating: "%", count: 100_000) + encodedURL)
    precondition(history.items.isEmpty)
    let padding = String(repeating: "<b>sk-</b> ", count: 40_000)
    copy("Preview", html: padding + "s\u{200B}k-" + token.suffix(24), rtf: "{\\rtf1 safe}")
    precondition(history.isScreening && history.items.isEmpty)
    for _ in 0..<500 where history.isScreening { try await Task.sleep(for: .milliseconds(10)) }
    precondition(!history.isScreening && history.items.isEmpty)
    copy("Preview", html: padding + html, rtf: "{\\rtf1 safe}")
    precondition(history.isScreening && history.items.isEmpty)
    precondition(backup.flush())
    let (pending, _) = try store().load(lifetime: 0)
    precondition(pending.isEmpty)
    for _ in 0..<500 where history.isScreening { try await Task.sleep(for: .milliseconds(10)) }
    precondition(!history.isScreening && history.items.isEmpty)
    print("PASS · no display or backup of large rich copies before or after rejection")
    copy("Preview", url: safeURL)
    precondition(history.items.count == 1 && history.items[0].kind == .link)
    precondition(backup.flush())
    let (saved, _) = try store().load(lifetime: 0)
    precondition(saved.count == 1 && saved[0].1.payload == history.items[0].payload)
    let oldFile = directory.appendingPathComponent(legacy.searchRevision.uuidString + ".clip")
    precondition(!FileManager.default.fileExists(atPath: oldFile.path))
    for item in rich {
      let file = directory.appendingPathComponent(item.searchRevision.uuidString + ".clip")
      precondition(!FileManager.default.fileExists(atPath: file.path))
    }
    print("PASS · plain, encoded, HTML and RTF sensitive addresses blocked on capture and restore")

    state.clear()
    state.lifetime = { 60 }
    var previews = [UUID]()
    state.showPreview = { previews.append($0.id) }
    copy("preview expiry")
    let preview = history.items[0]
    state.requestPreview(preview, now: preview.date.addingTimeInterval(59))
    state.requestPreview(preview, now: preview.date.addingTimeInterval(60))
    precondition(previews == [preview.id] && history.items.isEmpty)
    copy("pin expiry")
    let stale = history.items[0]
    state.pin(stale, now: stale.date.addingTimeInterval(60))
    precondition(history.items.isEmpty)
    copy("pinned until released")
    let favorite = history.items[0]
    state.pin(favorite, now: favorite.date.addingTimeInterval(59))
    state.requestPreview(favorite, now: favorite.date.addingTimeInterval(61))
    precondition(previews.last == favorite.id && history.items.first?.pinned == true)
    state.pin(favorite, now: favorite.date.addingTimeInterval(61))
    precondition(history.items.isEmpty && backup.flush())
    let (afterExpiry, _) = try store().load(lifetime: 0)
    precondition(afterExpiry.isEmpty)
    print("PASS · expired cards cannot be previewed, pinned or retained after unpinning")

    state.lifetime = { 0 }
    copy("other")
    copy("A", html: "<b>A</b>")
    copy("B")
    let initial = history.items[1]
    state.choose(history.items[0], modifiers: .command)
    state.choose(initial, modifiers: .command)
    state.deleteSelection()
    precondition(state.confirmingClear && state.pendingDeletionCount == 2)
    copy("A", html: "<i>A</i>")
    let replacement = history.items[0]
    precondition(replacement.id == initial.id && replacement.searchRevision != initial.searchRevision)
    state.confirmRemoval()
    precondition(history.items.map(\.title) == ["A", "other"] && state.deletedCount == 1)
    state.undoRemoval()
    precondition(history.items.map(\.title) == ["A", "B", "other"])
    precondition(history.items[0].payload == replacement.payload)
    state.markAllVisible()
    state.deleteSelection()
    for name in ["other", "B", "A"] { copy(name) }
    state.confirmRemoval()
    precondition(history.items.count == 3 && !state.canUndoRemoval)
    state.requestClear()
    state.confirmRemoval()
    precondition(history.items.isEmpty)
    print("PASS · batch delete and undo preserve repeat copies made while confirmation is open")
    try await checkConcurrentRestore(board: board, store: store)
  }

  private static func checkWideBackup(directory: URL, store: () -> ClipStore) throws {
    let start = "sk-" + String(repeating: "A", count: 10)
    let end = String(repeating: "Z", count: 12)
    func legacy(_ text: String, _ html: String, tail: Data = Data()) -> ClipItem {
      let data = "<p>\(html)</p>".data(using: .utf16BigEndian)! + tail
      return ClipItem(kind: .text, title: text, detail: "Text", searchable: text, recency: 9,
        pinned: true, sourceName: "Example", sourceBundleID: "example.app",
        payload: .text(text, url: nil, formats: [NSPasteboard.PasteboardType.html.rawValue: data]),
        byteCount: text.utf8.count + data.count)
    }
    let single = start + "中" + end
    let safe = [single, start + "中华" + end, start + "中午" + end, "严格 " + single,
                "並 " + single, "50% 引用 " + single, single + " mask-test"].map { legacy($0, $0) }
    let mixed = "sk-獫-" + String(repeating: "Q", count: 23)
    let original = safe + [legacy("Preview", start + end), legacy("Other", start + "中华" + end),
                           legacy(mixed, mixed), legacy("NUL", "x\0" + start + "\0" + end),
                           legacy("Unpaired", start + "\u{200b}" + end, tail: Data([0xd8, 0])),
                           legacy("Odd", start + "\u{200b}" + end, tail: Data([0])),
                           legacy("Hidden", start + "<b style='display&#58;none'> . </b>" + end)]
    let group = ClipGroup(name: "Wide", members: Set(original.map(\.id)))
    try store().save(.init(items: original, groups: [group]), records: original.map(ClipRecord.init))
    let (records, groups) = try store().load(lifetime: 0)
    let items = records.map { $0.1.item(at: $0.0) }
    precondition(items.map(\.id) == safe.map(\.id) && groups.first?.members == Set(safe.map(\.id)))
    for (item, old) in zip(items, safe) {
      precondition(item.searchRevision != old.searchRevision && item.date == old.date && item.pinned)
      precondition(item.recency == old.recency && item.sourceName == old.sourceName)
      precondition(item.sourceBundleID == old.sourceBundleID && item.byteCount == old.title.utf8.count)
      precondition(item.payload == .text(old.title, url: nil, formats: [:]))
    }
    try store().save(.init(items: items, groups: groups), records: items.map(ClipRecord.init))
    for item in original {
      let file = directory.appendingPathComponent(item.searchRevision.uuidString + ".clip")
      precondition(!FileManager.default.fileExists(atPath: file.path))
    }
    let (again, restoredGroups) = try store().load(lifetime: 0)
    precondition(again.map { $0.0 } == items.map(ClipPosition.init) && restoredGroups == groups)
    precondition(again.map { $0.1.payload } == items.map(\.payload))
    print("PASS · ambiguous UTF-16 backups keep safe cards and replace old rich payloads on save")
  }

  private static func checkConcurrentRestore(board: NSPasteboard, store: () -> ClipStore) async throws {
    func copy(_ text: String, into state: ClipState) {
      board.clearContents()
      precondition(board.setString(text, forType: .string))
      state.history.poll()
    }
    let seed = ClipState(ClipHistory(board: board))
    for text in ["old", "duplicate", "deleted"] { copy(text, into: seed) }
    seed.pin(seed.history.items[1])
    let items = seed.history.items
    let group = ClipGroup(name: "Earlier", members: Set(items.map(\.id)))
    try store().save(.init(items: items, groups: [group]), records: items.map(ClipRecord.init))

    let state = ClipState(ClipHistory(board: board))
    let backup = ClipBackup(store: store())
    backup.start(state, enabled: true)
    // No suspension between starting and these mutations. Even on a very fast
    // disk the main-actor completion must not have applied its snapshot yet.
    precondition(backup.isRestoring && state.history.items.isEmpty)
    copy("deleted", into: state)
    state.remove(state.history.items[0])
    copy("duplicate", into: state)
    let fresh = state.history.items[0]
    copy("latest", into: state)
    state.groups = [ClipGroup(name: "New", members: [fresh.id])]
    try await waitForRestore(backup)
    precondition(state.history.items.map(\.title) == ["duplicate", "latest", "old"])
    precondition(state.history.items[0].id == fresh.id && state.history.items[0].pinned)
    precondition(state.groups.count == 2 && state.groups[0].members == [fresh.id])
    precondition(state.groups[1].members == [fresh.id, items.last!.id])
    backup.stop()

    let next = ClipBackup(store: store())
    let quitting = ClipState(ClipHistory(board: board))
    next.start(quitting, enabled: true)
    copy("last copy", into: quitting)
    next.stop()
    let (saved, _) = try store().load(lifetime: 0)
    precondition(saved.map { $0.1.title } == ["duplicate", "last copy", "latest", "old"])

    // A lower preference must not evict pinned items while the old index is
    // loading, even when a newer unpinned copy temporarily fills the shelf.
    seed.pin(items[2]) // Pin an older copy last to put it ahead of a newer one.
    let favorites = seed.history.items
    precondition(favorites.prefix(2).map(\.title) == ["old", "duplicate"])
    try store().save(.init(items: favorites, groups: [group]), records: favorites.map(ClipRecord.init))
    let limited = ClipState(ClipHistory(board: board))
    let constrained = ClipBackup(store: store())
    constrained.start(limited, enabled: true)
    limited.history.capacity = 1
    copy("fills capacity", into: limited)
    try await waitForRestore(constrained)
    precondition(limited.history.items.count == 2 && limited.history.items.allSatisfy(\.pinned))
    constrained.stop()
    let (pinned, _) = try store().load(lifetime: 0)
    precondition(pinned.map { $0.0.id } == favorites.prefix(2).map(\.id))
    print("PASS · lower capacity during restore retains every pin in its explicit order on disk")

    let favorite = favorites[0]
    for undoBeforeMerge in [true, false] {
      try store().save(.init(items: [favorite], groups: [group]), records: [ClipRecord(favorite)])
      let current = ClipState(ClipHistory(board: board))
      let reader = ClipBackup(store: store())
      reader.start(current, enabled: true)
      copy(favorite.title, into: current)
      let pending = current.history.items[0]
      current.remove(pending)
      if !undoBeforeMerge {
        precondition(reader.flush())
        let (removed, groups) = try store().load(lifetime: 0)
        precondition(removed.isEmpty && groups.first?.members.isEmpty == true)
      }
      current.undoRemoval()
      reader.stop()
      let (restored, groups) = try store().load(lifetime: 0)
      precondition(restored.count == 1 && restored[0].0.pinned)
      precondition(restored[0].0.id == pending.id && restored[0].0.revision == pending.searchRevision)
      precondition(groups.count == 1 && groups[0].members == [pending.id])
    }
    // A second copy after deletion is a new record. It must survive undo
    // without inheriting metadata belonging to the removed ID.
    let newer = ClipState(ClipHistory(board: board))
    let restoring = ClipBackup(store: store())
    restoring.start(newer, enabled: true)
    copy(favorite.title, into: newer)
    let removed = newer.history.items[0]
    newer.remove(removed)
    copy(favorite.title, into: newer)
    let freshCopy = newer.history.items[0]
    precondition(removed.id != freshCopy.id && restoring.flush())
    newer.undoRemoval()
    restoring.stop()
    let (kept, keptGroups) = try store().load(lifetime: 0)
    precondition(kept.count == 1 && kept[0].0.id == freshCopy.id && !kept[0].0.pinned)
    precondition(keptGroups.first?.members.isEmpty == true)
    print("PASS · startup undo preserves pins and groups on either side of restore and respects newer copies")
    try checkFullUndo(board: board, store: store)

    for clearing in [true, false] {
      let reset = ClipState(ClipHistory(board: board))
      let reader = ClipBackup(store: store())
      reader.start(reset, enabled: true)
      if clearing { reset.clear() } else { reader.setEnabled(false) }
      try await Task.sleep(for: .milliseconds(20))
      precondition(reset.history.items.isEmpty && reset.groups.isEmpty)
      reader.stop()
      let (empty, groups) = try store().load(lifetime: 0)
      precondition(empty.isEmpty && groups.isEmpty)
      if clearing {
        try store().save(.init(items: items, groups: [group]), records: items.map(ClipRecord.init))
      }
    }
    print("PASS · asynchronous restore merges copies, group and pin, honors deletion, quit, clear and disable")
  }

  private static func checkFullUndo(board: NSPasteboard, store: () -> ClipStore) throws {
    func copy(_ value: String, into state: ClipState) {
      board.clearContents()
      precondition(board.setString(value, forType: .string))
      state.history.poll()
    }
    let source = ClipState(ClipHistory(board: board))
    for i in 1...49 { copy("old-\(i)", into: source) }
    let oldest = source.history.items.last!
    source.pin(source.history.items[0])
    let otherPin = source.history.items[0]
    copy("A", into: source)
    source.pin(source.history.items.first { $0.title == "A" }!)
    let saved = source.history.items
    let group = ClipGroup(name: "Original", members: [saved[0].id, oldest.id, otherPin.id])
    for undoBeforeMerge in [true, false] {
      try store().save(.init(items: saved, groups: [group]), records: saved.map(ClipRecord.init))
      let current = ClipState(ClipHistory(board: board))
      let backup = ClipBackup(store: store())
      backup.start(current, enabled: true)
      copy("A", into: current)
      let pending = current.history.items[0]
      current.remove(pending)
      copy("B", into: current)
      let newer = current.history.items[0]
      if !undoBeforeMerge { precondition(backup.flush()) }
      current.undoRemoval()
      backup.stop()
      let (restored, groups) = try store().load(lifetime: 0)
      precondition(restored.count == 50 && restored.prefix(2).allSatisfy { $0.0.pinned })
      precondition(restored.prefix(3).map { $0.0.id } == [pending.id, otherPin.id, newer.id])
      precondition(restored[0].0.revision == pending.searchRevision)
      precondition(!restored.contains { $0.0.id == oldest.id })
      precondition(groups.count == 1 && groups[0].members == [pending.id, otherPin.id])
    }
    print("PASS · full startup undo preserves newer copies, pins and groups before and after restore")
  }
}
