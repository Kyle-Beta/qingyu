import AppKit
import Combine
import SwiftUI

@MainActor
func checkShelfSwitch(in root: URL) async throws {
  let model = Model()
  let original = model.profile
  defer { model.profile = original }
  model.setShelfPanelVisible(true)
  precondition(!model.shelfKeyboardNavigation)
  model.noteShelfInteraction(.leftMouseDown)
  precondition(!model.shelfKeyboardNavigation)
  model.noteShelfInteraction(.keyDown, keyCode: 48)
  precondition(model.shelfKeyboardNavigation)
  model.noteShelfInteraction(.leftMouseDown)
  precondition(!model.shelfKeyboardNavigation)
  model.noteShelfInteraction(.keyDown, keyCode: 123, editingText: true)
  precondition(!model.shelfKeyboardNavigation)
  model.noteShelfInteraction(.keyDown, keyCode: 124)
  precondition(model.shelfKeyboardNavigation)
  model.setShelfPanelVisible(false)
  model.setShelfPanelVisible(true)
  precondition(!model.shelfKeyboardNavigation)
  model.noteShelfInteraction(.keyDown, keyCode: 48, modifiers: .shift)
  precondition(model.shelfKeyboardNavigation)
  model.setShelfPanelVisible(false)
  precondition(!model.shelfKeyboardNavigation)
  print("PASS · no default header focus ring on open/reopen; explicit Tab and arrows restore native focus indicator")
  model.profile.adaptive = true
  model.profile.grid = false
  let dir = root.appendingPathComponent("shelf-switch", isDirectory: true)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  let urls = try (0..<60).map { index -> URL in
    let url = dir.appendingPathComponent("fixture-\(index).txt")
    try "fixture".write(to: url, atomically: true, encoding: .utf8)
    return url
  }
  model.add(urls)
  model.draft = String(repeating: "多行测试 draft\n", count: 2_000)
  let draft = model.draft
  let ids = model.entries.map(\.id)
  let selected = model.selectedID
  let size = model.cardSize
  precondition(size.height > model.profile.size.size.height)
  var closes = 0
  model.closePreview = { closes += 1 }
  var changes = 0
  let observer = model.objectWillChange.sink { changes += 1 }
  model.selectShelfPage(editing: false)
  precondition(changes == 0 && closes == 0)
  let host = NSHostingView(rootView: IslandView(model: model))
  host.frame = NSRect(origin: .zero, size: size)
  host.layoutSubtreeIfNeeded()
  let start = ContinuousClock.now
  for step in 0..<100 {
    let next = step.isMultiple(of: 2)
    let before = changes
    model.selectShelfPage(editing: next)
    precondition(changes == before + 1, "A page switch should publish once")
    precondition(model.editing == next && model.cardSize == size)
    precondition(model.entries.map(\.id) == ids && model.selectedID == selected && model.draft == draft)
    if next {
      precondition(!model.draftRecommendation.allows(.qr))
    }
    // Force view layout as the user's panel does on the main run loop.
    await Task.yield()
    host.layoutSubtreeIfNeeded()
  }
  precondition(closes == 100 && !model.editing)
  model.draft = "https://example.com"
  precondition(model.draftRecommendation.allows(.qr))
  model.draft = ""
  precondition(!model.draftRecommendation.allows(.qr))
  // Switching from live still returns to the shelf; adaptive sizing remains
  // constant once the file/draft workspace is visible.
  model.showingLive = true
  model.selectShelfPage(editing: true)
  precondition(!model.showingLive && model.cardSize == size)
  withExtendedLifetime(observer) {}
  print("PASS · 100 hosted file/draft switches preserve panel size, selection and long draft; one update per switch (\(start.duration(to: .now)))")

  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  let history = ClipHistory(board: board)
  let clips = ClipState(history)
  for index in 0..<20 {
    board.clearContents()
    board.setString("fixture text \(index)", forType: .string)
    history.poll()
  }
  for url in urls.prefix(20) {
    board.clearContents()
    board.writeObjects([url as NSURL])
    history.poll()
  }
  precondition(clips.filtered.count == 40)
  var selectionEvents = 0
  let selections = clips.$selectedID.dropFirst().sink { _ in selectionEvents += 1 }
  for step in 0..<100 {
    let type: ClipKind = step.isMultiple(of: 2) ? .files : .text
    let before = selectionEvents
    clips.selectType(type, colorsOnly: false)
    precondition(clips.filtered.count == 20 && clips.filtered.allSatisfy { $0.kind == type })
    precondition(clips.selectedID == clips.filtered.first?.id)
    precondition(selectionEvents == before + 1)
    clips.selectType(type, colorsOnly: false)
    precondition(selectionEvents == before + 1)
  }
  clips.selectType(nil, colorsOnly: true)
  precondition(clips.filtered.isEmpty && clips.selectedID == nil)
  clips.selectType(nil, colorsOnly: false)
  precondition(clips.filtered.count == 40 && clips.selectedID == clips.filtered.first?.id)
  withExtendedLifetime(selections) {}
  print("PASS · 100 clipboard file/text filter switches reset selection once, preserve records and ignore no-op selections")
}
