import SwiftUI

@MainActor
func checkShelfSelection(in root: URL, withUI: Bool = true) throws {
  let model = Model()
  let files = try (0..<5).map { n -> URL in
    let url = root.appendingPathComponent("Shelf-\(n).md")
    try "text-\(n)".write(to: url, atomically: true, encoding: .utf8)
    return url
  }
  let board = withUI ? NSPasteboard.withUniqueName() : nil
  defer { board?.releaseGlobally() }
  var copied = [URL]()
  var hidden = 0
  model.hide = { hidden += 1 }
  func write(_ urls: [URL]) -> Bool {
    guard let board else { copied = urls; return true }
    board.clearContents()
    guard board.writeObjects(urls as [NSURL]) else { return false }
    copied = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    return true
  }
  model.add(files)
  let ids = model.entries.map(\.id)
  precondition(model.selectionIDs.isEmpty && model.activeURLs == files && model.selectedID == ids.last)
  model.selectFile(ids[3])
  precondition(model.activeURLs == [files[3]] && model.actions.contains(.read))
  model.start(.read)
  precondition(model.draft == "text-3")
  model.editing = false
  model.draft = ""
  model.selectFile(ids[0], modifiers: .command)
  let selected = [files[0], files[3]]
  precondition(model.activeURLs == selected && model.shareItems as? [URL] == selected)
  precondition(!model.actions.contains(.read) && model.dragURLs(for: ids[3]) == selected)
  precondition(model.dragURLs(for: ids[2]) == [files[2]])
  model.copyShelf(write: write)
  precondition(copied == selected && hidden == 1 && model.shelfFeedback == "已复制 2 项")
  model.pinned = true
  model.copyShelf(all: true, write: write)
  precondition(copied == files && hidden == 1)
  model.selectFile(ids[2], modifiers: .shift)
  precondition(model.activeURLs == Array(files.prefix(3)))
  model.selectFile(ids[1], modifiers: .command)
  precondition(model.activeURLs == [files[0], files[2]])
  model.selectAction(.zip)
  precondition(model.archiveScreen == .zip && model.settings.name == "文件合集")
  model.resetArchive()
  model.selectFile(ids[0])
  model.selectAction(.zip)
  precondition(model.settings.name == "Shelf-0")
  model.resetArchive()
  model.selectFile(ids[3], modifiers: .command)
  precondition(!model.reorderFiles(from: ids[3], urls: files, around: ids[4], after: true))
  precondition(model.reorderFiles(from: ids[3], urls: selected, around: ids[4], after: true))
  let ordered = [files[1], files[2], files[4], files[0], files[3]]
  precondition(model.shelfURLs == ordered && model.activeURLs == selected && model.clearNotice.isEmpty)
  model.removeWithUndo(model.selectionIDs)
  model.removeWithUndo([ids[1]])
  let original = model.groupName
  let deadline = model.clearDeadline
  model.switchGroup("B")
  precondition(model.clearNotice.isEmpty && model.selectionIDs.isEmpty)
  model.add([files[2]])
  model.removeWithUndo(Set(model.entries.map(\.id)))
  model.switchGroup(original)
  precondition(model.clearDeadline == deadline && model.clearNotice.contains("2 步"))
  model.undoClear()
  precondition(model.shelfURLs == Array(ordered.prefix(3)) && !model.clearNotice.isEmpty)
  model.undoClear()
  precondition(model.shelfURLs == ordered && model.activeURLs == selected && model.clearNotice.isEmpty)
  model.switchGroup("B")
  model.undoClear()
  precondition(model.shelfURLs == [files[2]] && model.clearNotice.isEmpty)
  model.switchGroup(original)
  model.add([files[3]])
  precondition(model.activeURLs == ordered && model.selectionIDs.isEmpty)
  print("PASS · explicit file selection, scoped copy/share/read/pack/drag, ordered moves and independent group undo")

  if withUI { try checkShelfKeys(model, ids: ids, ordered: ordered) }

  let owner = Model()
  owner.scratch = root.appendingPathComponent("session-undo")
  try FileManager.default.createDirectory(at: owner.scratch, withIntermediateDirectories: true)
  let shared = owner.scratch.appendingPathComponent("shared.md")
  try "shared".write(to: shared, atomically: true, encoding: .utf8)
  owner.add([shared])
  let group = owner.groupName
  owner.removeWithUndo(Set(owner.entries.map(\.id)))
  owner.switchGroup("Other")
  owner.add([shared])
  owner.clearPage()
  owner.finishClear()
  precondition(FileManager.default.fileExists(atPath: shared.path) && owner.referencedFiles.contains(shared))
  owner.switchGroup(group)
  owner.finishClear()
  precondition(!FileManager.default.fileExists(atPath: shared.path))
  print("PASS · shared temporary files stay available until the last group's undo expires")
}

@MainActor
private func checkShelfKeys(_ model: Model, ids: [UUID], ordered: [URL]) throws {
  let panel = IslandPanel(contentRect: NSRect(origin: .zero, size: model.cardSize),
                          styleMask: .borderless, backing: .buffered, defer: false)
  panel.model = model
  func key(_ code: UInt16, flags: NSEvent.ModifierFlags = [], repeatKey: Bool = false) -> Bool {
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
      context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: repeatKey, keyCode: code)!
    return panel.handleFileKey(event)
  }
  precondition(!key(51) && model.shelfURLs == ordered)
  model.selectFile(ids[1])
  precondition(key(125, flags: .shift) && model.activeURLs == Array(ordered.prefix(2)))
  precondition(key(0, flags: .command) && model.selectionIDs.count == ordered.count)
  precondition(key(51, repeatKey: true) && model.shelfURLs == ordered)
  precondition(key(51) && model.shelfURLs.isEmpty)
  precondition(key(6, flags: .command) && model.shelfURLs == ordered)
  model.findFile()
  precondition(!key(51) && !key(0, flags: .command))
  model.fileSearch = nil
  model.editing = true
  precondition(!key(51) && !key(0, flags: .command) && !key(6, flags: .command))
  print("PASS · shelf Shift-arrow, Command-A, Delete and Command-Z keep editors and unselected files intact")
}
