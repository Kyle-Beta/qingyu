import SwiftUI

@MainActor
func checkClipMemory(in scratch: URL) async throws {
  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  let history = ClipHistory(board: board)
  let state = ClipState(history)
  let dir = scratch.appendingPathComponent("clip-memory", isDirectory: true)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let note = dir.appendingPathComponent("note.txt")
  let first = dir.appendingPathComponent("first.png")
  let second = dir.appendingPathComponent("second.png")
  func image(_ width: Int) -> Data {
    let context = CGContext(data: nil, width: width, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(gray: 0.3, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: 32))
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
  }
  func wait(_ condition: () -> Bool, line: UInt = #line) async throws {
    let limit = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
    precondition(condition(), "Timed out waiting for a clipboard preview", line: line)
  }
  func copy(_ urls: [URL]) {
    board.clearContents()
    precondition(board.writeObjects(urls as [NSURL]))
    history.poll()
    precondition(history.items.first?.payload == .files(urls))
  }
  func current() async throws -> ClipItem {
    try await wait { history.items.first?.isPreviewPending == false }
    return history.items[0]
  }
  func expectUnavailable(_ item: ClipItem, line: UInt = #line) {
    precondition(!item.canPreview && !item.hasImageCard && !item.needsThumbnail, line: line)
    precondition(item.kind == .files && item.previewTitle == nil, line: line)
  }

  let large = image(1024), small = image(68)
  try Data("File".utf8).write(to: note)
  try large.write(to: first)
  try small.write(to: second)
  let selection = [note, first, second]
  copy(selection)
  let initial = try await current()
  let generation = board.changeCount
  precondition(initial.title == first.lastPathComponent && initial.thumbnail?.size.width == 512)
  precondition(history.releaseThumbnails() == 1)
  history.rebuildThumbnail(initial.id)
  let same = try await current()
  let enlarged = await same.enlargedImage()
  precondition(same.title == initial.title && enlarged?.size.width == 1024)
  try FileManager.default.removeItem(at: first)
  precondition(history.releaseThumbnails() == 1)
  var opened = false
  state.commands = { _ in opened = true }
  state.showPreview = { _ in opened = true }
  state.performSpace(on: history.items[0])
  let lost = try await current()
  expectUnavailable(lost)
  state.performSpace(on: lost)
  precondition(!opened && board.changeCount == generation && ClipPosition(lost) == ClipPosition(initial))
  precondition(lost.payload == initial.payload && lost.title != second.lastPathComponent)
  print("PASS · clearing mixed previews never changes the source or reroutes a waiting Space action")

  // A replacement with identical bytes and modification time is still a new file.
  try large.write(to: first)
  copy(selection)
  let copied = try await current()
  precondition(copied.id == initial.id && copied.searchRevision != initial.searchRevision && copied.canPreview)
  let date = try first.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
  try large.write(to: first, options: .atomic)
  try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: first.path)
  let changed = await copied.enlargedImage()
  precondition(changed == nil)
  history.releaseThumbnails()
  history.rebuildThumbnail(copied.id)
  expectUnavailable(try await current())
  copy(selection)
  let refreshed = try await current()
  precondition(refreshed.canPreview && refreshed.id == copied.id)
  history.releaseThumbnails()
  try FileManager.default.removeItem(at: first)
  try FileManager.default.createSymbolicLink(at: first, withDestinationURL: second)
  history.rebuildThumbnail(refreshed.id)
  expectUnavailable(try await current())
  print("PASS · thumbnail and enlarged preview reject replacements and symlinks until an explicit re-copy")

  // Cancel before the initial background read has established a file identity.
  try FileManager.default.removeItem(at: first)
  try large.write(to: first)
  copy(selection)
  precondition(history.items[0].isPreviewPending && history.releaseThumbnails() == 0)
  try await Task.sleep(for: .milliseconds(20))
  try small.write(to: first, options: .atomic)
  history.rebuildThumbnail(initial.id)
  expectUnavailable(try await current())
  copy(selection)
  let fresh = try await current()
  precondition(fresh.thumbnail?.size.width == 68)
  print("PASS · deferred initial file reads reject newer content and allow a fresh copy")

  // Renaming an ancestor leaves the replacement image's inode and ctime
  // untouched. A subsequent sibling write can hide the directory rename if
  // only its current mtime and ctime are compared.
  do {
    let fm = FileManager.default
    let original = dir.appendingPathComponent("source", isDirectory: true)
    let replacement = dir.appendingPathComponent("replacement", isDirectory: true)
    let photo = original.appendingPathComponent("nested/photo.png")
    let incoming = replacement.appendingPathComponent("nested/photo.png")
    for file in [photo, incoming] {
      try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    try large.write(to: photo)
    try small.write(to: incoming)
    let deferred = ClipHistory(board: board)
    func startCopy() -> ClipItem {
      board.clearContents()
      precondition(board.writeObjects([photo as NSURL]))
      deferred.poll()
      return deferred.items[0]
    }
    let originalCopy = startCopy()
    precondition(deferred.releaseThumbnails() == 0)
    try Data([1]).write(to: photo.deletingLastPathComponent().appendingPathComponent("sibling"))
    let copiedAt = originalCopy.date
    let originalSource = await Task.detached { ClipImages.LocalBatch().check(photo, since: copiedAt, matching: nil) { _, file in file } }.value
    precondition(originalSource != nil)
    deferred.rebuildThumbnail(originalCopy.id)
    try await wait { deferred.items.first?.canPreview == true }
    precondition(deferred.items[0].thumbnail?.size.width == 512)
    precondition(deferred.releaseThumbnails() == 1)
    try Data([2]).write(to: original.appendingPathComponent("another"))
    deferred.rebuildThumbnail(originalCopy.id)
    try await wait { deferred.items.first?.canPreview == true }
    let pending = startCopy()
    precondition(deferred.releaseThumbnails() == 0 && pending.isPreviewPending)
    try await Task.sleep(for: .milliseconds(20))
    try fm.moveItem(at: original, to: dir.appendingPathComponent("old"))
    try fm.moveItem(at: replacement, to: original)
    try Data([3]).write(to: original.appendingPathComponent("sibling"))
    let beforeMove = pending.date
    let changed = await Task.detached { ClipImages.LocalBatch().check(photo, since: beforeMove, matching: nil) { _, file in file } }.value
    precondition(changed == nil)
    deferred.rebuildThumbnail(pending.id)
    try await wait { deferred.items.first?.isPreviewPending == false }
    expectUnavailable(deferred.items[0])
    let renewed = startCopy()
    try await wait { deferred.items.first?.canPreview == true }
    precondition(renewed.id == pending.id && deferred.items[0].thumbnail?.size.width == 68)
    print("PASS · deferred previews reject ancestor swaps, preserve siblings and accept an explicit fresh copy")
  }

  // File cards reuse their ID on a fresh copy. A pending Space action and
  // a menu opened on the old revision must not reveal the new image.
  var shown = [UUID]()
  state.showPreview = { shown.append($0.searchRevision) }
  precondition(state.releaseIdleThumbnails() == 1)
  state.performSpace(on: history.items[0])
  try large.write(to: first, options: .atomic)
  copy(selection)
  let pending = history.items[0]
  let updated = try await current()
  precondition(updated.id == fresh.id && updated.searchRevision != fresh.searchRevision)
  precondition(updated.thumbnail?.size.width == 512 && shown.isEmpty)
  state.requestPreview(fresh)
  precondition(shown.isEmpty)
  state.requestPreview(pending)
  precondition(shown == [updated.searchRevision])
  precondition(state.releaseIdleThumbnails() == 1)
  state.performSpace(on: history.items[0])
  try await wait { shown.count == 2 }
  precondition(shown.last == updated.searchRevision)
  print("PASS · queued Space and open menus stay with their original copy while fresh actions show the new file")

  do {
    let model = Model()
    let controller = ClipboardController(model: model, board: board)
    let menu = controller.state
    let group = ClipGroup(name: "Test")
    menu.groups = [group]
    func copyNote() -> ClipItem {
      board.clearContents()
      precondition(board.writeObjects([note as NSURL]))
      menu.history.poll()
      return menu.history.items[0]
    }
    let stale = copyNote()
    try Data("New file".utf8).write(to: note, options: .atomic)
    let live = copyNote()
    let generation = board.changeCount
    precondition(stale.id == live.id && stale.searchRevision != live.searchRevision)
    var commands = 0, transfers = 0, commits = 0
    model.openCommands = { _ in commands += 1 }
    menu.collect = { transfers += $0.count }
    menu.commit = { _, _, _ in commits += 1 }
    menu.commands(stale)
    menu.choose(stale, modifiers: [])
    menu.choose(live, modifiers: .command)
    menu.island(stale)
    menu.toggleMembership(stale, in: group.id)
    menu.pin(stale)
    menu.remove(stale)
    precondition(commands == 0 && transfers == 0 && commits == 0 && menu.marked == [live.id])
    precondition(menu.groups[0].members.isEmpty && menu.history.items.map(ClipPosition.init) == [ClipPosition(live)])
    menu.commands(live)
    menu.island(live)
    menu.choose(live, modifiers: [])
    menu.toggleMembership(live, in: group.id)
    menu.pin(live)
    precondition(commands == 1 && transfers == 1 && commits == 1 && menu.history.items[0].pinned)
    precondition(menu.groups[0].members == [live.id] && board.changeCount == generation)
    menu.remove(live)
    precondition(menu.history.items.isEmpty)
    withExtendedLifetime(controller) {}
    print("PASS · old file menus cannot use, pin, regroup or remove a newer copy with the same ID")
  }

  do {
    let batch = ClipState(ClipHistory(board: board))
    var copied = [UUID](), transferred = [UUID]()
    batch.commit = { items, _, _ in copied = items.map(\.searchRevision) }
    batch.collect = { transferred = $0.map(\.searchRevision) }
    func copyText() -> ClipItem {
      board.clearContents()
      precondition(board.setString("Repeated text", forType: .string))
      batch.history.poll()
      return batch.history.items[0]
    }
    board.clearContents()
    precondition(board.writeObjects([first as NSURL]))
    batch.history.poll()
    let file = batch.history.items[0]
    let text = copyText()
    batch.choose(file, modifiers: .command)
    batch.choose(text, modifiers: .command)
    _ = copyText()
    batch.island(file)
    precondition(transferred.isEmpty && batch.marked.isEmpty && !batch.feedback.isEmpty)
    batch.markAllVisible()
    _ = copyText()
    batch.useSelection()
    precondition(copied.isEmpty && batch.marked.isEmpty && !batch.feedback.isEmpty)
    batch.selectedID = file.id
    batch.shift(-1, extending: true)
    precondition(batch.marked == [file.id, text.id])
    let currentText = copyText()
    batch.deleteSelection()
    precondition(!batch.confirmingClear && batch.marked.isEmpty && batch.history.items.count == 2)

    // Pinning, thumbnail refresh, and cancelled dialogs keep the same copies.
    batch.selectedID = file.id
    batch.shift(-1, extending: true)
    batch.pin(file)
    try await wait { batch.history.items.first?.canPreview == true }
    batch.deleteSelection()
    precondition(batch.confirmingClear && batch.pendingDeletionCount == 2)
    batch.cancelRemoval()
    batch.requestClear()
    batch.cancelRemoval()
    precondition(!batch.canMergeSelection)
    batch.useSelection()
    batch.select(copyOnly: true)
    batch.select(plain: true)
    batch.island(file)
    precondition(copied.isEmpty && transferred == [file.searchRevision, currentText.searchRevision])
    batch.clear()
    precondition(batch.history.items.isEmpty && batch.marked.isEmpty)
    print("PASS · changed multi-selections cancel as a batch, current selections survive refresh and dialog cancellation")
  }

  // Simulate authentication completing after a cleanup. Preserve normal first
  // restore, while the deferred path should only decode requested cards.
  let saved = (1...30).map { index in
    let bytes = image(32 + index)
    return ClipItem(kind: .image, title: "图片", detail: "", searchable: "",
      payload: .image(bytes, type: "public.png"), byteCount: bytes.count)
  }
  let normal = ClipHistory(board: board)
  _ = normal.restoreBackup([saved[0]], removed: [], lifetime: 0)
  try await wait { normal.items.first?.canPreview == true }
  let controller = ClipboardController(model: Model(), board: board)
  let visible = controller.state
  let deferred = visible.history
  deferred.releaseThumbnails()
  let view = NSHostingView<ClipStrip?>(rootView: visible.mountStrip())
  view.sizingOptions = []
  view.frame = NSRect(x: 0, y: 0, width: 800, height: 324)
  let panel = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel],
                      backing: .buffered, defer: false)
  panel.contentView = view
  defer { panel.contentView = nil }
  view.layoutSubtreeIfNeeded()
  try await Task.sleep(for: .milliseconds(50))
  _ = deferred.restoreBackup(saved, removed: [], lifetime: 0)
  view.layoutSubtreeIfNeeded()
  try await wait { deferred.items.first?.canPreview == true }
  let last = deferred.items.last!
  precondition(last.isPreviewPending && last.thumbnail == nil)
  visible.requestPreview(last)
  try await wait { deferred.items.last?.canPreview == true }
  precondition(deferred.items.contains { $0.isPreviewPending })
  print("PASS · late clipboard restore loads visible and explicitly requested cards without warming all thumbnails")

  // AppKit may already have hidden the panel. Keep the old cards mounted for
  // another layout pass to force any late SwiftUI tasks to attempt a reload.
  precondition(visible.releaseIdleThumbnails() == 0)
  let oldSession = visible.historySession
  controller.dismiss()
  precondition(visible.historySession == nil && visible.releaseIdleThumbnails() > 0)
  view.layoutSubtreeIfNeeded()
  view.displayIfNeeded()
  try await Task.sleep(for: .milliseconds(150))
  precondition(!deferred.items.contains(where: \.canPreview))
  // Reopen like ClipboardController.toggle, resetting the previous scroll
  // position (the last card was explicitly selected before dismissal).
  view.rootView = nil
  view.layoutSubtreeIfNeeded()
  visible.showGroup()
  view.rootView = visible.mountStrip()
  visible.focusToken += 1
  precondition(visible.historySession != oldSession)
  view.layoutSubtreeIfNeeded()
  try await wait { deferred.items.first?.canPreview == true }
  precondition(deferred.items.last?.thumbnail == nil)
  controller.dismiss()
  view.rootView = nil
  precondition(visible.releaseIdleThumbnails() > 0)
  view.layoutSubtreeIfNeeded()
  try await Task.sleep(for: .milliseconds(150))
  precondition(!deferred.items.contains(where: \.canPreview))
  print("PASS · closing or hiding history blocks retiring cards from reloading until the strip reopens")
  try await checkClipTransfers(in: dir, board: board, original: large, replacement: small)
}

@MainActor
private func checkClipTransfers(in dir: URL, board: NSPasteboard, original: Data, replacement: Data) async throws {
  let model = Model()
  model.scratch = dir.appendingPathComponent("staged", isDirectory: true)
  let controller = ClipboardController(model: model, board: board)
  defer { controller.stop() }
  let state = controller.state
  let file = dir.appendingPathComponent("transfer.png")
  var presented = 0
  model.present = { presented += 1 }
  func copy(_ writer: NSPasteboardWriting) -> ClipItem {
    board.clearContents()
    precondition(board.writeObjects([writer]))
    state.history.poll()
    return state.history.items[0]
  }
  func copyImage() async throws -> ClipItem {
    let fresh = copy(file as NSURL)
    for _ in 0..<500 where state.history.items[0].isPreviewPending {
      try await Task.sleep(for: .milliseconds(10))
    }
    let card = state.history.items[0]
    precondition(card.isSameCopy(as: fresh) && card.canPreview)
    return card
  }
  func finish(line: UInt = #line) async throws {
    precondition(state.feedback == ClipState.checkingImages, line: line)
    for _ in 0..<500 where state.feedback == ClipState.checkingImages {
      try await Task.sleep(for: .milliseconds(10))
    }
    precondition(state.feedback != ClipState.checkingImages, line: line)
  }

  let text = copy("Batch" as NSString)
  try original.write(to: file)
  let old = try await copyImage()
  try replacement.write(to: file, options: .atomic)
  let generation = board.changeCount
  controller.toggle()
  guard let panel = NSApp.windows.first(where: { $0.delegate === controller }) else {
    preconditionFailure("Missing clipboard strip")
  }
  // A key-loss notification from an old session may still be queued when
  // the same panel reopens and starts another image check.
  let oldSession = state.historySession
  controller.windowDidResignKey(.init(name: NSWindow.didResignKeyNotification, object: panel))
  controller.dismiss()
  controller.toggle()
  state.collect([text, old])
  state.query = ""  // TextField can write back its initial value when it gains focus.
  try await finish()
  precondition(state.historySession != nil && state.historySession != oldSession)
  precondition(model.empty && presented == 0 && !state.feedback.isEmpty)
  state.commit([old], false, true)
  try await finish()
  precondition(controller.isVisible && board.changeCount == generation && !state.feedback.isEmpty)

  let live = try await copyImage()
  let observed = board.changeCount
  state.commit([live], false, true)
  state.history.ignoreCurrent()
  try await finish()
  precondition(board.changeCount == observed && controller.isVisible && !state.feedback.isEmpty)
  _ = copy("Original" as NSString)
  let current = board.changeCount
  state.commit([live], false, true)
  precondition(board.setString("Changed in place", forType: .string))
  try await finish()
  precondition(board.changeCount == current && board.string(forType: .string) == "Changed in place")
  precondition(controller.isVisible && !state.feedback.isEmpty)

  // Force a final update synchronously as the progress message disappears.
  // The clipboard comparison must still be ahead of us at this point.
  _ = copy("Read before completion" as NSString)
  let late = board.changeCount
  let subscription = state.$feedback.dropFirst().first(where: \.isEmpty).sink { _ in
    precondition(board.setString("Latest", forType: .string))
  }
  state.commit([live], false, true)
  try await finish()
  subscription.cancel()
  precondition(board.changeCount == late && board.string(forType: .string) == "Latest")
  precondition(controller.isVisible && !state.feedback.isEmpty)
  print("PASS · reopening ignores an old focus callback, while revocation and in-place changes cancel delayed copies")

  state.collect([live])
  state.selectedID = state.selectedID == text.id ? live.id : text.id
  precondition(state.feedback.isEmpty)
  state.collect([live])
  model.switchGroup("Next")
  precondition(state.feedback.isEmpty)
  state.searchEditing = true
  state.collect([live])
  panel.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
    context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53)!)
  precondition(controller.isVisible && !state.searchEditing && state.feedback.isEmpty)
  state.collect([live])
  state.close()
  precondition(!controller.isVisible && state.feedback.isEmpty)
  controller.toggle()
  state.commit([live], false, true)
  board.clearContents()
  precondition(board.setString("Later", forType: .string))
  try await finish()
  precondition(model.empty && presented == 0 && board.string(forType: .string) == "Later")

  // Only the last click can commit. Carry the checked identity onto the shelf.
  state.collect([live])
  state.collect([live])
  try await finish()
  let expected = try CaptureRedactions.OCRSource(file, managed: false).identity()
  precondition(presented == 1 && model.files == [file] && model.entries[0].imageSource == expected)
  precondition(board.string(forType: .string) == "Later")
  try original.write(to: file, options: .atomic)
  let changed = try await copyImage()
  controller.toggle()
  state.collect([text, changed])
  try await finish()
  precondition(presented == 1 && model.draft.isEmpty && model.entries[0].imageSource == expected)
  let before = board.changeCount
  state.commit([changed], false, true)
  try await finish()
  precondition(board.changeCount != before && !controller.isVisible)
  precondition(board.readObjects(forClasses: [NSURL.self]) as? [URL] == [file])

  let folder = dir.appendingPathComponent("folder.png", isDirectory: true)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
  let directory = copy(folder as NSURL)
  controller.toggle()
  state.commit([changed, directory], false, true)
  try await finish()
  precondition(!controller.isVisible && PasteboardFiles.read(board, matching: [file, folder]) == [file, folder])
  controller.toggle()
  state.commit([text], false, true)
  precondition(!controller.isVisible && board.string(forType: .string) == "Batch")
  controller.toggle()
  state.commit([directory], false, true)
  precondition(!controller.isVisible && PasteboardFiles.read(board, matching: [folder]) == [folder])
  let bitmap = NSPasteboardItem()
  precondition(bitmap.setData(original, forType: .png))
  let pixels = copy(bitmap)
  state.collect([text, directory, pixels])
  precondition(presented == 2 && model.draft == "Batch" && model.files.count == 3 && model.files[1] == folder)
  print("PASS · clipboard copy and transfer reject changed images and superseded actions, bind checked files and preserve immediate paste")
}
