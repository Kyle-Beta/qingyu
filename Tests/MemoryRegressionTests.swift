import AppKit
import Synchronization

@MainActor
func checkMemoryCleanup(in scratch: URL) async throws {
  func wait(_ condition: () -> Bool, line: UInt = #line) async throws {
    let limit = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
    precondition(condition(), "Memory cleanup timed out at \(line)")
  }
  let mib: UInt64 = 1 << 20
  var vm = vm_statistics64()
  vm.internal_page_count = 1000
  vm.purgeable_count = 100
  vm.wire_count = 500
  vm.compressor_page_count = 200
  let system = SystemMemory(total: 32 * mib, pages: vm, pageSize: 16384)!
  precondition(system.applications == 900 * 16384 && system.used == 25 * mib)
  precondition(system.available == 7 * mib && system.percent == 78)
  vm.purgeable_count = .max
  vm.wire_count = .max
  let saturated = SystemMemory(total: mib, pages: vm, pageSize: 4096)!
  precondition(saturated.applications == 0 && saturated.available == 0 && saturated.percent == 100)
  precondition(SystemMemory(total: 0, pages: vm, pageSize: 4096) == nil)
  precondition(SystemMemory(total: mib, pages: vm, pageSize: 0) == nil)
  precondition(SystemMemory.footprint(of: -1) == nil && SystemMemory.footprint() != nil)
  let ranks = Dictionary(uniqueKeysWithValues: (1...13).map { (pid_t($0), UInt64($0) * mib) })
  precondition(MemorySnapshot.top(ranks) == (4...13).reversed().map { pid_t($0) })
  precondition(MemorySnapshot.top([7: mib, 3: mib]) == [3, 7] && MemorySnapshot.top([:]).isEmpty)
  let sampling = Task { await MemorySampler().sample() }
  sampling.cancel()
  let cancelled = await sampling.value
  precondition(cancelled == nil)
  for term in ["清理轻屿缓存", "清理缓存", "清理轻屿内存"] {
    let command = PaletteItem.search(PaletteItem.catalog, query: term, pinyin: true, preferred: []).first
    precondition(command?.route == .cleanMemory && command?.id == "清理内存")
  }
  for term in ["内存概览", "高占用应用", "退出应用", "强制退出", "批量退出", "一键退出", "退出所选", "内存管理", "清理内存", "内存清理", "释放内存"] {
    let command = PaletteItem.search(PaletteItem.catalog, query: term, pinyin: true, preferred: ["清理内存"]).first
    precondition(command?.route == .memoryOverview)
  }
  print("PASS · system memory accounting, bounds, process ranking and memory search commands")
  do {
    let capacity = DiskCapacity(total: 256_000_000_000, available: 80_000_000_000)!
    precondition(capacity.used == 176_000_000_000 && capacity.label == "176/256 GB")
    precondition(DiskCapacity(total: 0, available: 0) == nil &&
      DiskCapacity(total: 10, available: -1) == nil &&
      DiskCapacity(total: 10, available: 20)?.used == 0)
    precondition(DiskCapacity(total: 2_000_000_000_000, available: 500_000_000_000)?.label == "1.5/2.0 TB")
    precondition(DiskCapacity.sample() != nil)
    let diskCommands = PaletteItem.search(PaletteItem.catalog, query: "磁盘清理", pinyin: true, preferred: [])
    precondition(diskCommands.contains(where: { $0.route == .settings(.disk) }))
    print("PASS · disk capacity used/total, safe bounds and direct disk cleanup entry")
    let sampler = VitalSampler()
    let first = await sampler.sample()
    precondition(first?.disk != nil && first?.memory != "—")
    let second = await sampler.sample()
    precondition(second != nil && second?.disk == first?.disk)
    let cancelledSample = Task { await sampler.sample() }
    cancelledSample.cancel()
    let discarded = await cancelledSample.value
    precondition(discarded == nil && VitalDisplay() == VitalDisplay())
    print("PASS · background live metric snapshots, disk cache and cancellation")
  }

  do {
    let model = Model()
    let panel = IslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
    panel.model = model
    var opened = 0, hidden = 0
    model.present = { opened += 1 }
    model.hide = { hidden += 1 }
    model.isChoosing = true
    model.openMemoryOverview()
    precondition(!model.showingMemory && opened == 0)
    model.isChoosing = false
    model.openMemoryOverview()
    precondition(model.showingLive && model.showingMemory && opened == 1)
    let find = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
      windowNumber: panel.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f",
      isARepeat: false, keyCode: 3)!
    precondition(panel.performKeyEquivalent(with: find) && model.memoryBrowser.focusRequest == 1)
    model.memoryBrowser.query = "Fixture"
    model.memoryBrowser.onlyQuittable = true
    let choice = MemoryAppControl.Target(app: .current, pid: .max, bundleID: "test.memory.choice",
      bundlePath: "/Applications/Fixture.app", launchedAt: Date(), name: "Fixture")
    model.memoryBrowser.reconcile([.init(id: choice.pid, name: choice.name, bytes: mib, icon: nil, quitTarget: choice)])
    model.memoryBrowser.toggle(choice)
    precondition(model.memoryBrowser.selected == [choice])
    panel.cancelOperation(nil)
    precondition(model.memoryBrowser.selected.isEmpty && model.memoryBrowser.query == "Fixture")
    panel.cancelOperation(nil)
    precondition(model.showingMemory && model.memoryBrowser.query.isEmpty && model.memoryBrowser.onlyQuittable)
    panel.cancelOperation(nil)
    precondition(model.showingLive && !model.showingMemory && hidden == 0 && !model.memoryBrowser.requiresAll)
    panel.cancelOperation(nil)
    precondition(hidden == 1)
    model.openMemoryOverview()
    model.showingLive = false
    precondition(!model.showingMemory)
    print("PASS · memory overview respects modal work, Escape and panel dismissal")
  }

  typealias Report = MemoryCleanup.Report
  let smaller = Report(before: 128 * mib, after: 96 * mib, thumbnails: 1, recognitions: 0)
  precondition(smaller.summary.contains("32.0 MB") && smaller.comparison == "128.0 MB → 96.0 MB")
  precondition(smaller.notice == "已清 1 项 · 净减 32.0 MB")
  for end in [mib - 1, mib, mib + 1] {
    let result = Report(before: mib, after: end, thumbnails: 0, recognitions: 0)
    precondition(result.notice == "无闲置缓存 · 占用基本不变")
    precondition(result.cacheSummary.contains("没有闲置") && result.cacheSummary.contains("未回收"))
  }
  let grew = Report(before: mib, after: 3 * mib, thumbnails: 2, recognitions: 1, allocatorBytes: 8 * mib)
  precondition(grew.notice == "已清 3 项 · 净增 2.0 MB" && grew.cacheSummary.contains("8.0 MB"))
  let maximum = Report(before: mib, after: UInt64.max, thumbnails: 0, recognitions: 0, allocatorBytes: 4096)
  precondition(maximum.summary.hasPrefix("净增") && maximum.cacheSummary.contains("不足 0.1 MB"))
  let missing = Report(before: nil, after: 96 * mib, thumbnails: 1, recognitions: 0)
  precondition(missing.notice == "已清 1 项 · 净变化未知" && missing.comparison == "无法读取 → 96.0 MB")
  let unknown = Report(before: nil, after: nil, thumbnails: 0, recognitions: 0)
  precondition(unknown.notice == "无闲置缓存 · 净变化未知" && unknown.comparison.contains("无法读取"))
  print("PASS · idle cache counts, allocator returns and net process changes are independent")

  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  let model = Model()
  let state = ClipState(ClipHistory(board: board))
  defer { withExtendedLifetime(state) {} }
  let history = state.history
  model.clipState = state
  let context = CGContext(data: nil, width: 320, height: 240, bitsPerComponent: 8,
    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  context.setFillColor(CGColor(gray: 0.3, alpha: 1))
  context.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
  let bitmap = context.makeImage()!
  do {
    let batchModel = Model()
    weak var retired: NSImage?
    autoreleasepool {
      for _ in 0..<120 {
        let image = NSImage(cgImage: bitmap, size: .zero)
        retired = image
        batchModel.previews[UUID()] = image
      }
    }
    let batchCleanup = batchModel.memoryCleanup
    var completions = 0
    for _ in 0..<8 {
      batchCleanup.start(batchModel) { report in
        precondition(report.thumbnails == 120 && retired == nil)
        completions += 1
      }
    }
    // Invalidate all entries synchronously but retire large image sets in
    // smaller turns. A new preview added mid-cleanup must remain untouched.
    precondition(batchModel.previews.isEmpty && retired != nil && completions == 0)
    let next = UUID()
    batchModel.previews[next] = NSImage(cgImage: bitmap, size: .zero)
    try await wait { completions == 1 }
    precondition(!batchCleanup.running && batchModel.previews.keys.first == next)
    print("PASS · bulk image cleanup drains before reporting and preserves newly requested thumbnails")
  }
  let bytes = NSBitmapImageRep(cgImage: bitmap).representation(using: .png, properties: [:])!
  let path = scratch.appendingPathComponent("memory-test.png")
  try bytes.write(to: path)
  model.add([path])
  model.draft = "keep this draft"
  let entry = model.entries.first!
  model.setShelfPanelVisible(true)
  await model.preview(entry)
  precondition(model.previews[entry.id] != nil)
  precondition(model.releaseIdleThumbnails() == 0 && model.previews[entry.id] != nil)
  model.showingLive = true
  precondition(model.releaseIdleThumbnails() == 1)
  model.setShelfPanelVisible(false)
  model.showingLive = false
  await model.preview(entry)
  precondition(model.previews.isEmpty)
  model.setShelfPanelVisible(true)
  await model.preview(entry)
  precondition(model.previews[entry.id] != nil)
  model.setShelfPanelVisible(false)
  print("PASS · closing the live panel does not rebuild idle shelf thumbnails until the next open")
  board.clearContents()
  precondition(board.setData(bytes, forType: .png))
  history.poll()
  let direct = history.items[0].id
  history.togglePin(direct)
  board.clearContents()
  precondition(board.writeObjects([path as NSURL]))
  history.poll()
  let file = history.items.first { $0.kind == .files }!.id
  let generation = board.changeCount
  let positions = history.items.map(ClipPosition.init)
  let originals = history.items.map(\.payload)
  precondition(history.items.allSatisfy(\.isPreviewPending))
  // Cancel initial file and direct-image reads before either has a thumbnail.
  let cleanup = model.memoryCleanup
  var calls = 0
  model.releaseIdleSearchCache = { calls += 1; return 2 }
  model.operation = .compress
  model.progress = 0.25
  for _ in 0..<12 { cleanup.start(model) }
  precondition(cleanup.running && calls == 1 && model.previews.isEmpty)
  try await wait { !cleanup.running }
  let result = cleanup.last!
  precondition(result.before != nil && result.after != nil && cleanup.showingResult)
  precondition(result.thumbnails == 1 && result.recognitions == 2)
  precondition(model.operation == .compress && model.progress == 0.25)
  model.operation = nil
  precondition(history.items.allSatisfy(\.isPreviewPending) && history.items.allSatisfy { !$0.isImagePreview })
  precondition(model.draft == "keep this draft" && model.entries.first === entry)
  precondition(model.files == [path] && (try? Data(contentsOf: path)) == bytes)
  precondition(history.items.map(ClipPosition.init) == positions && history.items.map(\.payload) == originals)
  precondition(board.changeCount == generation && state.filtered.contains { $0.id == direct && $0.pinned })
  print("PASS · concurrent requests coalesce and preserve files, draft, pins, copy revisions and in-progress work")

  await model.preview(entry)
  precondition(model.previews.isEmpty)
  model.setShelfPanelVisible(true)
  await model.preview(entry)
  precondition(model.previews[entry.id] != nil)
  model.setShelfPanelVisible(false)
  history.rebuildThumbnail(file)
  try await wait { history.items.first(where: { $0.id == file })?.canPreview == true }
  precondition(history.items.first(where: { $0.id == direct })?.isPreviewPending == true)
  var shown: UUID?
  state.showPreview = { shown = $0.id }
  state.requestPreview(history.items.first { $0.id == direct }!)
  precondition(state.releaseIdleThumbnails() == 0)
  try await wait { shown == direct }
  precondition(history.items.allSatisfy(\.canPreview))
  model.editing = true
  model.clearPage()
  precondition(!model.clearNotice.isEmpty)
  cleanup.start(model)
  precondition(cleanup.running && !cleanup.showingResult)
  try await wait { !cleanup.running }
  precondition(cleanup.last?.thumbnails == 3 && history.items.allSatisfy { $0.thumbnail == nil })
  cleanup.dismissResult()
  precondition(!cleanup.showingResult && cleanup.last?.thumbnails == 3)
  model.undoClear()
  precondition(model.draft == "keep this draft" && model.files == [path])
  precondition(history.items.map(ClipPosition.init) == positions && board.changeCount == generation)
  history.remove(file)
  history.rebuildThumbnail(file)
  precondition(history.items.map(\.id) == [direct])
  print("PASS · deferred thumbnails rebuild on demand, pending preview and undo survive memory cleanup")

  let image = NSImage(cgImage: bitmap, size: .zero)
  CaptureRedactions.excludeAll.attach(to: image)
  let search = UnifiedSearch()
  let first = await search.recognize(image) { _, masks in
    precondition(masks === CaptureRedactions.excludeAll)
    return []
  }
  precondition(first != nil && search.releaseRecognitions() == 1)
  precondition(CaptureRedactions.of(image) === CaptureRedactions.excludeAll)
  let entered = Mutex(false)
  let gate = DispatchSemaphore(value: 0)
  let reading = Task {
    await search.recognize(image) { _, masks in
      precondition(masks === CaptureRedactions.excludeAll)
      entered.withLock { $0 = true }
      precondition(gate.wait(timeout: .now() + 8) == .success)
      return []
    }
  }
  try await wait { entered.withLock { $0 } }
  precondition(search.releaseRecognitions() == 0)
  gate.signal()
  let late = await reading.value
  precondition(late == nil && search.releaseRecognitions() == 0)
  let fresh = await search.recognize(image) { _, masks in
    precondition(masks === CaptureRedactions.excludeAll)
    return []
  }
  precondition(fresh != nil && fresh?.id != first?.id && board.changeCount == generation)
  print("PASS · stale OCR cannot refill the cleared cache and fresh recognition retains privacy masks")
}

@MainActor
func checkShelfPreviews(in scratch: URL) async throws {
  func png(_ width: Int, _ height: Int) -> Data {
    let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    return NSBitmapImageRep(cgImage: bitmap.makeImage()!).representation(using: .png, properties: [:])!
  }
  let directory = scratch.appendingPathComponent("previews-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let wide = png(280, 80), tall = png(80, 280)
  let model = Model()
  model.scratch = directory
  let file = directory.appendingPathComponent("shelf.png")
  try wide.write(to: file)
  model.add([file])
  model.setShelfPanelVisible(true)
  let original = model.entries[0]
  await model.preview(original)
  precondition(model.previews[original.id]?.size.width == 88 && original.imageSource != nil)
  model.setShelfPanelVisible(false)
  precondition(model.releaseIdleThumbnails() == 1)
  try tall.write(to: file, options: .atomic)
  model.setShelfPanelVisible(true)
  await model.preview(original)
  precondition(model.previews.isEmpty)
  model.add([file])
  let replacement = model.entries[0]
  precondition(original.id == replacement.id && original !== replacement)
  await model.preview(replacement)
  precondition(model.previews[original.id]?.size.height == 88)
  model.setShelfPanelVisible(false)
  precondition(model.releaseIdleThumbnails() == 1)
  try CaptureRedactions.excludeAll.store(on: file)
  model.setShelfPanelVisible(true)
  await model.preview(replacement)
  precondition(model.previews.isEmpty)
  model.add([file])
  await model.preview(replacement)
  precondition(model.previews.isEmpty)
  await model.preview(model.entries[0])
  precondition(model.previews[original.id]?.size.height == 88)
  model.clearPage()
  try wide.write(to: file, options: .atomic)
  model.undoClear()
  await model.preview(model.entries[0])
  precondition(model.previews.isEmpty)
  print("PASS · cleared previews reject changed files, masks and stale rows until explicitly re-added")

  let unviewed = directory.appendingPathComponent("unviewed.png")
  try wide.write(to: unviewed)
  let second = Model()
  second.add([unviewed])
  let plan = RenameStep.plan([unviewed], rule: RenameRule(prefix: "ok-"))
  let result = await second.applyRenames(plan)
  precondition(result.error == nil && second.files == [plan[0].to] && second.entries[0].imageSource != nil)
  second.setShelfPanelVisible(true)
  await second.preview(second.entries[0])
  precondition(second.previews[second.entries[0].id]?.size.width == 88)
  second.setShelfPanelVisible(false)
  precondition(second.releaseIdleThumbnails() == 1)
  let undone = await second.applyRenames(result.moved.map(\.reverse))
  precondition(undone.error == nil && second.files == [unviewed])
  second.setShelfPanelVisible(true)
  await second.preview(second.entries[0])
  precondition(second.previews[second.entries[0].id]?.size.width == 88)
  second.add([unviewed])
  try await Task.sleep(for: .milliseconds(2))
  try tall.write(to: unviewed, options: .atomic)
  let changed = await second.applyRenames(RenameStep.plan([unviewed], rule: RenameRule(prefix: "new-")))
  precondition(changed.error == nil)
  await second.preview(second.entries[0])
  precondition(second.previews.isEmpty)
  print("PASS · rename before first load and undo preserve previews without accepting substituted images")

  let groups = Model(), shared = directory.appendingPathComponent("shared.png")
  let first = groups.groupName
  try wide.write(to: shared)
  // A resource value cached on the URL for one group must not supersede
  // the file the user explicitly adds to a different group.
  _ = try shared.resourceValues(forKeys: [.fileIdentifierKey])
  groups.add([shared])
  groups.switchGroup("New")
  try tall.write(to: shared, options: .atomic)
  groups.add([shared])
  let renamed = await groups.applyRenames(RenameStep.plan([shared], rule: RenameRule(prefix: "both-")))
  precondition(renamed.error == nil)
  groups.setShelfPanelVisible(true)
  await groups.preview(groups.entries[0])
  precondition(groups.previews[groups.entries[0].id]?.size.height == 88)
  groups.switchGroup(first)
  await groups.preview(groups.entries[0])
  precondition(groups.files == [renamed.moved[0].to] && groups.previews.isEmpty)
  print("PASS · same-path images in different groups preserve distinct sources across batch rename")

  let badge = Model()
  badge.add((1...4).map { directory.appendingPathComponent("\($0).png") })
  badge.previews = Dictionary(uniqueKeysWithValues: badge.entries.map {
    ($0.id, NSImage(size: NSSize(width: 8, height: 8)))
  })
  badge.shelfBadgeVisible = { true }
  precondition(badge.releaseIdleThumbnails() == 1)
  precondition(Set(badge.previews.keys) == Set(badge.entries.prefix(3).map(\.id)))
  badge.shelfBadgeVisible = { false }
  precondition(badge.releaseIdleThumbnails() == 3 && badge.previews.isEmpty)
  print("PASS · cleanup keeps the three visible capsule thumbnails until the capsule is hidden")
}

@MainActor
func checkMemoryMenu(_ desktop: Desktop) async throws {
  let model = desktop.model
  let actions = model.profile.statusActions
  defer {
    desktop.model.notice.dismiss()
    model.memoryCleanup.dismissResult()
    model.profile.statusActions = actions
  }
  desktop.hide()
  model.profile.statusActions = [.memoryOverview, .cleanMemory]
  let overview = desktop.statusMenu().item(withTitle: StatusAction.memoryOverview.label.0)!
  precondition(overview.isEnabled && overview.representedObject as? String == StatusAction.memoryOverview.rawValue)
  model.isChoosing = true
  precondition(desktop.statusMenu().item(withTitle: StatusAction.memoryOverview.label.0)?.isEnabled == false)
  desktop.runStatusAction(.memoryOverview)
  precondition(!desktop.panel.isVisible && !model.showingMemory)
  model.isChoosing = false
  let item = desktop.statusMenu().item(withTitle: StatusAction.cleanMemory.label.0)!
  precondition(item.isEnabled && item.representedObject as? String == StatusAction.cleanMemory.rawValue)
  let files = model.files, draft = model.draft
  let keyWindow = NSApp.keyWindow
  desktop.runStatusAction(.cleanMemory)
  precondition(model.memoryCleanup.running && !desktop.panel.isVisible && !model.showingLive)
  precondition(desktop.statusMenu().item(withTitle: "正在清理轻屿缓存…")?.isEnabled == false)
  let end = ContinuousClock.now + .seconds(5)
  while model.memoryCleanup.running && ContinuousClock.now < end {
    try await Task.sleep(for: .milliseconds(10))
  }
  precondition(!model.memoryCleanup.running && model.memoryCleanup.last != nil)
  precondition(!desktop.panel.isVisible && !model.showingMemory && !model.showingLive)
  precondition(NSApp.keyWindow === keyWindow && model.files == files && model.draft == draft)
  precondition(desktop.statusMenu().item(withTitle: StatusAction.cleanMemory.label.0)?.isEnabled == true)
  print("PASS · menu cleanup leaves the task panel closed, preserves focus and disables duplicate actions")
}
