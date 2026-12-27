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
    precondition(item.kind == .files && item.spaceAction(smart: true) == .unavailable, line: line)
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
  state.performSpace(on: history.items[0], smart: true)
  let lost = try await current()
  expectUnavailable(lost)
  state.performSpace(on: lost, smart: true)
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

  // File cards reuse their ID on a fresh copy. A pending Space action and
  // a menu opened on the old revision must not reveal the new image.
  var shown = [UUID]()
  state.showPreview = { shown.append($0.searchRevision) }
  precondition(state.releaseIdleThumbnails() == 1)
  state.performSpace(on: history.items[0], smart: false)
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
  state.performSpace(on: history.items[0], smart: false)
  try await wait { shown.count == 2 }
  precondition(shown.last == updated.searchRevision)
  print("PASS · queued Space and open menus stay with their original copy while fresh actions show the new file")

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
}
