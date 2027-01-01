import AppKit

@MainActor
enum WorkspaceRegressionTests {
  static func run(in root: URL) throws {
    let model = Model()
    let file = root.appendingPathComponent("input.zip")
    let other = root.appendingPathComponent("other.zip")
    model.add([file])
    model.draft = "keep draft"
    for lock in [\Model.isChoosing, \.sharing, \.renaming, \.translating] {
      model[keyPath: lock] = true
      for draft in [true, false] {
        model.editing = draft
        precondition(!model.canClearPage)
        model.clearPage()
        precondition(model.draft == "keep draft" && model.shelfURLs == [file] && model.clearNotice.isEmpty)
      }
      model[keyPath: lock] = false
    }
    for draft in [false, true] {
      model.editing = draft
      precondition(model.canClearFromShortcut)
      model.outcome = Outcome(files: [other], summary: "done")
      precondition(model.canClearPage && !model.canClearFromShortcut && !model.canSwitchGroup)
      model.clearPage()
      precondition(model.outcome == nil && !model.clearNotice.isEmpty)
      precondition(model.draft.isEmpty == draft && model.entries.isEmpty != draft)
      model.undoClear()
      precondition(model.draft == "keep draft" && model.shelfURLs == [file])
    }
    print("PASS · result-page clear and undo work for files and text while global clear stays blocked")
    try Data("first archive".utf8).write(to: file)
    model.settings.password = "A"
    try Data("replacement archive".utf8).write(to: file, options: .atomic)
    model.add(model.shelfURLs)
    precondition(model.settings.secret == nil && model.shelfURLs == [file])
    model.settings.password = "A"
    model.switchGroup("B")
    precondition(model.settings.secret == nil)
    model.add([file, other])
    model.settings.password = "B"
    model.moveEntry(model.entries[0].id, by: 1)
    precondition(model.settings.secret == "B")
    model.remove([model.entries.first!.id])
    precondition(model.settings.secret == nil)
    model.settings.password = "C"
    model.switchGroup("默认")
    precondition(model.settings.secret == nil)
    print("PASS · blocked clearing during modal operations and isolated passwords by group and batch")

    let panes = SettingsPane.sidebarItems(matching: "")
    precondition(panes == [.general, .appearance, .statusMenu, .shortcuts, .commands,
                           .clipboard, .capture, .drag, .modes, .permissions, .about])
    precondition(SettingsPane.split.root == .shortcuts)
    for display in [CGRect(x: 0, y: 0, width: 1440, height: 900),
                    CGRect(x: -1280, y: -50, width: 1280, height: 720)] {
      let center = CGPoint(x: display.midX, y: display.midY)
      for x in [display.minX+3, display.midX, display.maxX-3] {
        for y in [display.minY+3, display.midY, display.maxY-3] {
          let point = CGPoint(x: x, y: y)
          precondition(WindowLayout.ringFits(at: point, in: display) == (point == center))
          precondition(display.contains(WindowLayout.buttonFrame(at: point, in: display)))
        }
      }
    }
    print("PASS · settings sidebar order and clickable layouts at corners, edges and display seams")
    try checkSharedImage(in: root)
    try checkImageHandover(in: root)
    try checkReplacedImage(in: root)
  }

  private static func checkReplacedImage(in root: URL) throws {
    let fm = FileManager.default
    let date = Date(timeIntervalSince1970: 1_720_000_000)
    let old = Data("image-A".utf8), new = Data("image-B".utf8)
    for keepFirst in [false, true] {
      for removeSource in [false, true] {
        let folder = root.appendingPathComponent(UUID().uuidString)
        let backup = folder.appendingPathComponent("shelf")
        let owner = Model()
        owner.restoreShelf = true
        owner.scratch = folder.appendingPathComponent("original")
        try fm.createDirectory(at: owner.scratch, withIntermediateDirectories: true)
        let image = owner.scratch.appendingPathComponent("same.png")
        try old.write(to: image)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: image.path)
        let storage = ShelfRecovery(directory: backup)
        storage.start(owner)
        owner.add([image])
        precondition(storage.stop(keepObserving: true))
        let first = owner.groupName
        owner.switchGroup("B")
        // Keep pathname, size and modification date identical, changing only
        // the file identity and contents before another group imports it.
        try new.write(to: image, options: .atomic)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: image.path)
        owner.add([image])
        if !keepFirst {
          owner.switchGroup(first)
          owner.removeWithUndo(Set(owner.entries.map(\.id)))
          owner.switchGroup("B")
        }
        if removeSource { try fm.removeItem(at: image) }
        precondition(storage.stop())
        let reader = Model()
        reader.restoreShelf = true
        reader.scratch = folder.appendingPathComponent("restored")
        let loader = ShelfRecovery(directory: backup)
        loader.start(reader)
        precondition(reader.groupName == "B" && reader.error.isEmpty)
        if removeSource {
          precondition(reader.entries.isEmpty, "Never restore A's private backup into group B")
          if keepFirst {
            reader.switchGroup(first)
            precondition(reader.entries.count == 1 && (try? Data(contentsOf: reader.entries[0].url)) == old)
          }
        } else {
          precondition(reader.entries.count == 1 && (try? Data(contentsOf: reader.entries[0].url)) == new)
        }
        precondition(loader.stop())
      }
    }
    print("PASS · equal-size and equal-time image replacement never inherits the previous group's private backup")
  }

  private static func checkImageHandover(in root: URL) throws {
    let fm = FileManager.default
    let model = Model()
    model.restoreShelf = true
    model.scratch = root.appendingPathComponent("handover-source")
    try fm.createDirectory(at: model.scratch, withIntermediateDirectories: true)
    let file = model.scratch.appendingPathComponent("shared.png")
    let original = Data("first image".utf8)
    try original.write(to: file)
    let directory = root.appendingPathComponent("handover-backup")
    let storage = ShelfRecovery(directory: directory)
    storage.start(model)
    model.add([file])
    precondition(storage.stop(keepObserving: true))
    let first = model.groupName
    model.switchGroup("B")
    model.add([file])
    // No intervening save. A disappears before B's first snapshot.
    model.switchGroup(first)
    model.removeWithUndo(Set(model.entries.map(\.id)))
    model.switchGroup("B")
    try fm.removeItem(at: file)
    precondition(storage.stop())

    let reader = Model()
    reader.restoreShelf = true
    reader.scratch = root.appendingPathComponent("handover-restored")
    let recovery = ShelfRecovery(directory: directory)
    recovery.start(reader)
    precondition(reader.groupName == "B" && reader.entries.count == 1)
    let restored = reader.entries[0].url
    let bytes = try Data(contentsOf: restored)
    precondition(bytes == original)
    // Removing every reference and importing another file at the same path
    // must not give a new row the previous file's private backup.
    reader.remove(Set(reader.entries.map(\.id)))
    try Data("second image".utf8).write(to: restored, options: .atomic)
    reader.add([restored])
    try fm.removeItem(at: restored)
    precondition(recovery.stop())
    let copies = try fm.contentsOfDirectory(atPath: directory.path)
    precondition(!copies.contains { $0.hasSuffix(".clip") })
    print("PASS · unsaved group handover retains the shared backup without resurrecting a reused path")
  }

  private static func checkSharedImage(in root: URL) throws {
    let directory = root.appendingPathComponent("shared-shelf")
    let fm = FileManager.default
    let owner = Model()
    owner.scratch = root.appendingPathComponent("original")
    owner.restoreShelf = true
    let storage = ShelfRecovery(directory: directory)
    storage.start(owner)
    try fm.createDirectory(at: owner.scratch, withIntermediateDirectories: true)
    let file = owner.scratch.appendingPathComponent("shared.png")
    let original = Data("image bytes".utf8)
    try original.write(to: file)
    owner.add([file])
    owner.draft = "text on an inactive file page"
    owner.editing = false
    owner.switchGroup("B")
    owner.add([file])
    owner.draft = "B draft"
    owner.editing = true
    // Flush the first autosave without reloading, then change the group whose
    // entry comes first. The original can disappear before the second write.
    precondition(storage.stop(keepObserving: true))
    let copies = try fm.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".clip") }
    precondition(copies.count == 1)
    owner.switchGroup("默认")
    try fm.removeItem(at: file)
    precondition(storage.stop())
    let retained = try fm.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".clip") }
    precondition(retained == copies)
    owner.discardClipboardFiles()

    for round in 1...3 {
      let reader = Model()
      reader.restoreShelf = true
      reader.scratch = root.appendingPathComponent("restore-\(round)")
      let occupied = reader.scratch.appendingPathComponent("shared.png")
      if round == 1 {
        try fm.createDirectory(at: reader.scratch, withIntermediateDirectories: true)
        try Data([0]).write(to: occupied)
      }
      if round == 3 {
        // Old manifests have no per-group page. Fall back to the draft heuristic.
        let manifest = directory.appendingPathComponent("shelf.json")
        var state = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as! [String: Any]
        state.removeValue(forKey: "groupEditing")
        try JSONSerialization.data(withJSONObject: state).write(to: manifest)
      }
      let loader = ShelfRecovery(directory: directory)
      loader.start(reader)
      let other = reader.groupName == "默认" ? "B" : "默认"
      let parked = reader.parked[other]!
      precondition(reader.entries.count == 1 && parked.entries.count == 1)
      precondition(parked.entries[0].id != reader.entries[0].id)
      let url = reader.entries[0].url
      precondition(parked.entries[0].url == url && (try? Data(contentsOf: url)) == original)
      if round == 1 { precondition((try? Data(contentsOf: occupied)) == Data([0])) }
      precondition(reader.editing == (reader.groupName == "B"))
      reader.switchGroup(other)
      precondition(reader.editing == (other == "B" || round == 3))
      precondition(loader.stop())
      reader.discardClipboardFiles()
    }
    print("PASS · shared image survives source removal and group change, filename collision, per-group page and legacy restart")
  }

  static func checkArchiveCommand(_ desktop: Desktop, archives: [URL], in root: URL) async throws {
    let model = desktop.model
    let prior = model.outputRoot
    let stored = UserDefaults.standard.object(forKey: "outputRoot")
    defer {
      model.clear()
      model.outputRoot = prior
      UserDefaults.standard.set(stored, forKey: "outputRoot")
    }
    model.outputRoot = root.appendingPathComponent("palette-unpack")
    model.add(archives)
    model.settings.password = "automatic-test-only"
    let action = PaletteItem.catalog.first { $0.route == .process(.unpack) }!
    desktop.commands.input = nil
    desktop.commands.execute(action)
    precondition(model.settings.secret == nil)
    await model.active?.value
    guard let folder = model.outcome?.files.first else { fatalError(model.error) }
    let contents = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    precondition(contents.count == 2)
    print("PASS · palette unpacks encrypted shelf archive with this batch's password")

    let replaced = root.appendingPathComponent("replaced-in-place.zip")
    let bytes = try Data(contentsOf: archives[0])
    try bytes.write(to: replaced, options: .atomic)
    model.clear()
    model.add([replaced])
    for action in [Action.browse, .unpack] {
      model.settings.password = "automatic-test-only"
      // Even an identical archive could be a different file at the same URL.
      try bytes.write(to: replaced, options: .atomic)
      model.selectAction(action)
      await model.active?.value
      precondition(model.settings.secret == nil && model.settings.index == nil && model.outcome == nil)
      precondition(model.error == ArchiveTool.SourceChanged().localizedDescription)
      model.add([replaced])
      precondition(model.entries.count == 1)
    }
    model.settings.password = "automatic-test-only"
    model.selectAction(.browse)
    await model.active?.value
    precondition(model.settings.index != nil && model.error.isEmpty)
    print("PASS · archive replaced externally rejects a previous password until re-added")
  }
}
