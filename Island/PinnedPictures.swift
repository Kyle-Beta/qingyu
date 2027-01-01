import AppKit
import Combine
import CoreImage
import UniformTypeIdentifiers

@MainActor
final class PinnedPictures: NSObject {
  private(set) var windows: [Picture] = []
  let invalidatedSearch = PassthroughSubject<UUID, Never>()
  @Published private(set) var annotating = false

  private var previous: [String: Picture] = [:]
  private var hidden = false
  private(set) var groups = ["Default"]
  private(set) var activeGroup = "Default"
  private let defaults: UserDefaults?
  private let sessionDirectory: URL?
  static let disableResumeKey = "disablePictureResume"
  private var resumePins: Bool { defaults?.bool(forKey: Self.disableResumeKey) != true }
  fileprivate struct Snapshot: Codable {
    let file: UUID
    let size: CGSize
    let frame: CGRect
    let group: String
    let alpha: CGFloat
    let shadow, smooth, gray, inverted, horizontal, vertical: Bool
    let angle: Int
    let source: URL?
    let exclusions: [CGRect]?
  }
  private struct Session: Codable {
    let hidden: Bool
    let items: [Snapshot]
  }
  @objc private func toggleResume(_ sender: NSMenuItem) {
    setResumePins(!resumePins)
    sender.state = resumePins ? .on : .off
  }
  func setResumePins(_ enabled: Bool) {
    defaults?.set(!enabled, forKey: Self.disableResumeKey)
    if !enabled { clearSession() }
  }
  private func clearSession() {
    if let sessionDirectory { try? FileManager.default.removeItem(at: sessionDirectory) }
  }
  // Only live pins survive a normal quit. Closed pins and capture history stay in memory.
  func saveSession() {
    guard let folder = sessionDirectory else { return }
    clearSession()
    guard resumePins, !windows.isEmpty else { return }
    do {
      try FileManager.default.createDirectory(
        at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      var directory = folder
      var attributes = URLResourceValues()
      attributes.isExcludedFromBackup = true
      try? directory.setResourceValues(attributes)
      var items: [Snapshot] = []
      for window in windows {
        if let record = try autoreleasepool(invoking: { try window.snapshot(in: folder) }) {
          items.append(record)
        }
      }
      let data = try PropertyListEncoder().encode(Session(hidden: hidden, items: items))
      try data.write(to: folder.appendingPathComponent("session.plist"), options: .atomic)
    } catch {
      clearSession()
      NSLog("无法保存贴图会话 (%ld)", (error as NSError).code)
    }
  }
  func restoreSession() {
    guard let folder = sessionDirectory, windows.isEmpty else { return }
    defer { clearSession() }
    guard resumePins,
      let data = try? Data(contentsOf: folder.appendingPathComponent("session.plist")),
      let session = try? PropertyListDecoder().decode(Session.self, from: data)
    else { return }
    hidden = session.hidden
    for item in session.items {
      autoreleasepool {
        guard groups.contains(item.group), item.size.width > 0, item.size.height > 0,
          !item.frame.isEmpty, !item.frame.isInfinite,
          let png = try? Data(
            contentsOf: folder.appendingPathComponent(item.file.uuidString + ".png")),
          let image = NSImage(data: png)
        else { return }
        image.size = item.size
        if let boxes = item.exclusions {
          guard let masks = try? CaptureRedactions.restore(boxes) else { return }
          masks.attach(to: image)
        }
        guard pin(image, sourceURL: item.source, restoring: true), let panel = windows.last else {
          return
        }
        panel.restore(item)
      }
    }
    refresh()
  }
  init(defaults: UserDefaults? = nil, sessionDirectory: URL? = nil) {
    self.sessionDirectory = sessionDirectory
    self.defaults = defaults
    super.init()
    if let stored = defaults?.stringArray(forKey: "pictureGroups"), !stored.isEmpty,
      Set(stored).count == stored.count, stored.allSatisfy({ !$0.isEmpty })
    {
      groups = stored
      activeGroup = stored[0]
    }
    if let name = defaults?.string(forKey: "activePictureGroup"), groups.contains(name) {
      activeGroup = name
    }
  }
  func count(in name: String) -> Int { windows.filter { $0.group == name }.count }
  private func updateAnnotationState() {
    let active = !hidden && windows.contains { $0.group == activeGroup && $0.editor != nil }
    if annotating != active { annotating = active }
  }
  private func refresh() {
    updateAnnotationState()
    manager?.reload()
    for panel in windows {
      let target = panel.editor ?? panel
      if hidden || panel.group != activeGroup {
        // Ordering out a pin keeps its editor alive. Stop pending recognition
        // before a hidden panel can start a translation in the background.
        if let host = panel.editor?.contentView {
          CaptureOCRView.current(in: host)?.suspendForHiddenPin()
        }
        target.orderOut(nil)
      } else if !target.isVisible {
        target.orderFrontRegardless()
      }
    }
  }
  func reveal(_ pin:Picture){
    guard windows.contains(pin) else{return}
    switchGroup(pin.group)
    if let editor=pin.editor { editor.makeKeyAndOrderFront(nil) } else {pin.focusPicture()}
  }
  func switchGroup(_ name: String) {
    guard groups.contains(name) else { return }
    activeGroup = name
    defaults?.set(name, forKey: "activePictureGroup")
    hidden = false
    refresh()
    if let front = windows.last(where: { $0.group == name }), front.editor == nil {
      front.focusPicture()
    }
  }
  func move(_ panel: Picture, to name: String) {
    guard groups.contains(name), windows.contains(panel) else { return }
    panel.group = name
    refresh()
  }
  @discardableResult func createGroup(_ raw: String, moving panel: Picture? = nil, activate: Bool)
    -> Bool
  {
    let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, !groups.contains(name) else { return false }
    groups.append(name)
    saveGroups()
    if let panel { move(panel, to: name) }
    if activate { switchGroup(name) }
    return true
  }
  func promptGroup(moving panel: Picture? = nil) {
    let alert = NSAlert()
    alert.messageText = "创建新组"
    let input = NSTextField(frame: CGRect(x: 0, y: 33, width: 215, height: 24))
    let label = NSTextField(labelWithString: "组名:")
    label.setFrameOrigin(CGPoint(x: 0, y: 66))
    label.sizeToFit()
    let activate = NSButton(checkboxWithTitle: "创建后立即激活", target: nil, action: nil)
    activate.sizeToFit()
    let box = NSView(frame: CGRect(x: 0, y: 0, width: 215, height: 90))
    for v in [input, label, activate] { box.addSubview(v) }
    alert.accessoryView = box
    alert.window.initialFirstResponder = input
    alert.addButton(withTitle: "确定")
    alert.addButton(withTitle: "取消")
    while alert.runModal() == .alertFirstButtonReturn {
      if createGroup(input.stringValue, moving: panel, activate: activate.state == .on) { return }
      alert.informativeText = "请输入未使用的组名。"
      input.selectText(nil)
    }
  }
  @objc private func chooseGroup(_ item: NSMenuItem) {
    if let name = item.representedObject as? String { switchGroup(name) } else { promptGroup() }
  }
  private var manager: GroupManager?
  @objc func showGroupManager() {
    if manager == nil { manager = GroupManager(self) }
    manager?.present()
  }
  private func saveGroups() {
    defaults?.set(groups, forKey: "pictureGroups")
    defaults?.set(activeGroup, forKey: "activePictureGroup")
    manager?.reload()
  }
  @discardableResult func renameGroup(_ old: String, to raw: String) -> Bool {
    let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let i = groups.firstIndex(of: old), !name.isEmpty, !groups.contains(name) else {
      return false
    }
    groups[i] = name
    if activeGroup == old { activeGroup = name }
    for pin in windows where pin.group == old { pin.group = name }
    if let closed = previous.removeValue(forKey: old) {
      closed.group = name
      previous[name] = closed
    }
    saveGroups()
    return true
  }
  @discardableResult func reorderGroup(_ name: String, to index: Int) -> Bool {
    guard let i = groups.firstIndex(of: name), groups.indices.contains(index) else { return false }
    groups.insert(groups.remove(at: i), at: index)
    saveGroups()
    return true
  }
  @discardableResult func deleteGroup(_ name: String) -> Bool {
    guard groups.count > 1, let i = groups.firstIndex(of: name) else { return false }
    groups.remove(at: i)
    if activeGroup == name { activeGroup = groups[0] }
    for pin in windows where pin.group == name { pin.group = activeGroup }
    if let closed = previous.removeValue(forKey: name) {
      closed.group = activeGroup
      if previous[activeGroup] == nil {
        previous[activeGroup] = closed
      } else {
        windows.append(closed)
      }
    }
    saveGroups()
    refresh()
    return true
  }

  @MainActor private final class GroupManager: NSObject, NSTableViewDataSource, NSTableViewDelegate
  {
    weak var owner: PinnedPictures?
    let panel = NSPanel(
      contentRect: CGRect(x: 0, y: 0, width: 404, height: 316), styleMask: [.titled, .closable],
      backing: .buffered, defer: false)
    let table = NSTableView()
    private var buttons: [NSButton] = []
    init(_ owner: PinnedPictures) {
      self.owner = owner
      super.init()
      panel.title = "管理贴图组"
      panel.isReleasedWhenClosed = false
      panel.level = .floating
      panel.hidesOnDeactivate = false
      panel.center()
      let scroll = NSScrollView(frame: CGRect(x: 16, y: 58, width: 372, height: 242))
      scroll.hasVerticalScroller = true
      scroll.borderType = .bezelBorder
      table.style = .inset
      table.rowHeight = 27
      table.allowsColumnReordering = false
      table.allowsEmptySelection = false
      table.usesAlternatingRowBackgroundColors = true
      for (title, width) in [("组名", 254.0), ("贴图数量", 86.0)] {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(title))
        column.title = title
        column.width = width
        table.addTableColumn(column)
      }
      table.dataSource = self
      table.delegate = self
      table.target = self
      table.doubleAction = #selector(activateGroup)
      scroll.documentView = table
      panel.contentView?.addSubview(scroll)
      let actions: [(String, String, Selector)] = [
        ("新分组", "plus", #selector(addGroup)), ("删除", "minus", #selector(removeGroup)),
        ("重命名", "pencil", #selector(rename)), ("上移", "arrow.up", #selector(up)),
        ("下移", "arrow.down", #selector(down)),
      ]
      for (i, action) in actions.enumerated() {
        let (label, symbol, selector) = action
        let button = NSButton(
          image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: self,
          action: selector)
        button.bezelStyle = .rounded
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.frame = CGRect(x: 14 + CGFloat(i * 39), y: 13, width: 38, height: 32)
        panel.contentView?.addSubview(button)
        buttons.append(button)
      }
      let activate = NSButton(title: "激活", target: self, action: #selector(activateGroup))
      activate.keyEquivalent = "\r"
      activate.frame = CGRect(x: 299, y: 13, width: 94, height: 32)
      panel.contentView?.addSubview(activate)
      panel.initialFirstResponder = table
    }
    func numberOfRows(in tableView: NSTableView) -> Int { owner?.groups.count ?? 0 }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
      guard let owner, owner.groups.indices.contains(row) else { return nil }
      let name = owner.groups[row]
      let first = column === table.tableColumns.first
      let label = NSTextField(
        labelWithString: first
          ? (owner.activeGroup == name ? "✓  " : "    ") + name : String(owner.count(in: name)))
      label.lineBreakMode = .byTruncatingTail
      if !first { label.alignment = .center }
      return label
    }
    private var selection: String? {
      guard let owner, owner.groups.indices.contains(table.selectedRow) else { return nil }
      return owner.groups[table.selectedRow]
    }
    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }
    private func updateButtons() {
      guard buttons.count == 5, let owner else { return }
      buttons[1].isEnabled = selection != nil && owner.groups.count > 1
      buttons[2].isEnabled = selection != nil
      buttons[3].isEnabled = table.selectedRow > 0
      buttons[4].isEnabled = selection != nil && table.selectedRow + 1 < owner.groups.count
    }
    func present() {
      reload(owner?.activeGroup)
      NSApp.activate(ignoringOtherApps: true)
      panel.makeKeyAndOrderFront(nil)
    }
    func reload(_ name: String? = nil) {
      guard let owner else { return }
      let index = owner.groups.firstIndex(of: name ?? selection ?? owner.activeGroup) ?? 0
      table.reloadData()
      table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
      table.scrollRowToVisible(index)
      updateButtons()
    }
    @objc private func activateGroup() {
      guard let name = selection else { return }
      panel.orderOut(nil)
      owner?.switchGroup(name)
    }
    @objc private func addGroup() {
      guard let owner else { return }
      let count = owner.groups.count
      owner.promptGroup()
      if owner.groups.count > count { reload(owner.groups.last) }
      panel.makeKeyAndOrderFront(nil)
    }
    @objc private func removeGroup() {
      guard let owner, let name = selection, owner.groups.count > 1 else { return }
      let alert = NSAlert()
      alert.messageText = "删除贴图组“\(name)”？"
      let destination =
        name == owner.activeGroup ? owner.groups.first { $0 != name }! : owner.activeGroup
      alert.informativeText = "组内贴图将移到“\(destination)”，源文件会保留。"
      alert.addButton(withTitle: "删除")
      alert.addButton(withTitle: "取消")
      if alert.runModal() == .alertFirstButtonReturn {
        owner.deleteGroup(name)
        reload(owner.activeGroup)
      }
    }
    @objc private func rename() {
      guard let owner, let name = selection else { return }
      let alert = NSAlert()
      alert.messageText = "重命名贴图组"
      let input = NSTextField(frame: CGRect(x: 0, y: 0, width: 240, height: 24))
      input.stringValue = name
      alert.accessoryView = input
      alert.window.initialFirstResponder = input
      alert.addButton(withTitle: "确定")
      alert.addButton(withTitle: "取消")
      while alert.runModal() == .alertFirstButtonReturn {
        if input.stringValue == name || owner.renameGroup(name, to: input.stringValue) {
          reload()
          return
        }
        alert.informativeText = "请输入未使用的组名。"
      }
    }
    private func shift(_ offset: Int) {
      guard let name = selection else { return }
      if owner?.reorderGroup(name, to: table.selectedRow + offset) == true { reload(name) }
    }
    @objc private func up() { shift(-1) }
    @objc private func down() { shift(1) }
  }
  func groupMenu(moving panel: Picture? = nil) -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    let width = groups.map { $0.count }.max() ?? 0
    func add(_ title: String) -> NSMenuItem {
      let item = menu.addItem(
        withTitle: title,
        action: panel == nil ? #selector(chooseGroup(_:)) : #selector(Picture.moveGroup(_:)),
        keyEquivalent: "")
      if let panel { item.target = panel } else { item.target = self }
      return item
    }
    for name in groups {
      let item = add(
        name + String(repeating: " ", count: max(2, width - name.count + 2))
          + String(count(in: name)))
      item.representedObject = name
      item.state = name == (panel?.group ?? activeGroup) ? .on : .off
      item.isEnabled = panel?.group != name
    }
    menu.addItem(.separator())
    _ = add("新分组…")
    if panel == nil {
      if sessionDirectory != nil {
        let item = menu.addItem(
          withTitle: "重启后恢复打开的贴图", action: #selector(toggleResume(_:)), keyEquivalent: "")
        item.target = self
        item.state = resumePins ? .on : .off
      }
      menu.addItem(withTitle: "管理贴图组…", action: #selector(showGroupManager), keyEquivalent: "")
        .target = self
    }
    return menu
  }
  func toggleVisibility() {
    guard count(in: activeGroup) > 0 else { return }
    hidden.toggle()
    refresh()
  }
  func restoreLast() {
    guard let panel = previous.removeValue(forKey: activeGroup) else { return }
    hidden = false
    windows.append(panel)
    refresh()
    panel.focusPicture()
  }

  private static func fileImage(at url: URL) -> NSImage? {
    // Recheck the opened target after loading. A replacement or ambiguous
    // orientation must not let a pin OCR in the previous image's coordinates.
    guard let file = try? CaptureRedactions.OCRSource(url, managed: false) else { return nil }
    guard let image = file.displayImage() else {
      guard let fallback = NSImage(contentsOf: url), fallback.isValid else { return nil }
      CaptureRedactions.excludeAll.attach(to: fallback)
      return fallback
    }
    let masks = (try? file.masks()) ?? .excludeAll
    if !masks.isEmpty { masks.forDisplay(try? file.source()).attach(to: image) }
    return image
  }

  private static func clipboardContent(_ board: NSPasteboard) -> (image: NSImage, source: URL?)? {
    guard let snapshot = ImagePasteSnapshot(board),
      let content = clipboardContent(board, entries: snapshot.entries),
      snapshot.unchanged(on: board) else { return nil }
    return content
  }

  private static func clipboardContent(_ board: NSPasteboard, entries: [ImagePasteSnapshot.Entry])
    -> (image: NSImage, source: URL?)?
  {
    if entries.contains(where: { $0.marked != nil }) {
      // Select the first image, never the first item's masks for a different raster.
      for entry in entries {
        if let marked = entry.marked {
          guard let image = NSImage(data: marked.data), image.isValid else { return nil }
          let source = CGImageSourceCreateWithData(marked.data as CFData, nil)
          marked.masks.forDisplay(source).attach(to: image)
          return (image, nil)
        }
        if let file = entry.file {
          if let image = fileImage(at: file) { return (image, file) }
        } else if let data = entry.item.data(forType: .png) ?? entry.item.data(forType: .tiff),
          let image = NSImage(data: data), image.isValid {
          return (image, nil)
        }
      }
      return nil
    }
    let url = entries.compactMap(\.file).first
    if let url, let image = fileImage(at: url) { return (image, url) }
    if let image = NSImage(pasteboard: board) {
      if url != nil { CaptureRedactions.excludeAll.attach(to: image) }
      return (image, nil)
    }
    guard let text = url?.path ?? board.string(forType: .string), !text.isEmpty else { return nil }
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var swatch: NSColor?
    if value.hasPrefix("#"), [4, 7].contains(value.count) {
      let hex =
        value.count == 4
        ? value.dropFirst().map { "\($0)\($0)" }.joined() : String(value.dropFirst())
      if let rgb = Int(hex, radix: 16) {
        swatch = NSColor(
          srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
          blue: CGFloat(rgb & 255) / 255, alpha: 1)
      }
    } else {
      let parts = value.split { ", ，".contains($0) }
      let rgb = parts.compactMap { Double($0) }
      if parts.count == 3, rgb.count == 3, rgb.allSatisfy({ (0...255).contains($0) }) {
        let scale: CGFloat = value.contains(".") && rgb.allSatisfy({ $0 <= 1 }) ? 1 : 255
        swatch = NSColor(
          srgbRed: rgb[0] / scale, green: rgb[1] / scale, blue: rgb[2] / scale, alpha: 1)
      }
    }
    let content = NSAttributedString(
      string: text,
      attributes: [.font: NSFont.systemFont(ofSize: 17), .foregroundColor: NSColor.black])
    let box = content.boundingRect(
      with: NSSize(width: 560, height: 4000), options: [.usesLineFragmentOrigin, .usesFontLeading])
    let size = NSSize(
      width: max(165, ceil(box.width) + 32),
      height: ceil(box.height) + 32 + (swatch == nil ? 0 : 92))
    let image = NSImage(size: size)
    image.lockFocus()
    NSColor.white.setFill()
    CGRect(origin: .zero, size: size).fill()
    if let swatch {
      swatch.setFill()
      CGRect(x: 0, y: size.height - 92, width: size.width, height: 92).fill()
    }
    content.draw(
      with: CGRect(x: 16, y: 16, width: size.width - 32, height: ceil(box.height)),
      options: [.usesLineFragmentOrigin, .usesFontLeading])
    image.unlockFocus()
    return (image, nil)
  }

  static func clipboardImage(_ board: NSPasteboard) -> NSImage? {
    clipboardContent(board)?.image
  }

  @discardableResult
  func pinClipboard(_ board: NSPasteboard) -> Bool {
    guard let content = Self.clipboardContent(board) else { return false }
    return pin(content.image, sourceURL: content.source, restoring: false)
  }
  @discardableResult
  func pin(_ image: NSImage) -> Bool {
    pin(image, sourceURL: nil, restoring: false)
  }
  private func pin(_ image: NSImage, sourceURL: URL?, restoring: Bool) -> Bool {
    guard image.isValid, image.size.width > 0, image.size.height > 0,
      let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
        ?? NSScreen.main
    else { return false }
    let panel = Picture(
      contentRect: .zero, styleMask: [.borderless],
      backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.isRestorable = false
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = true
    panel.title = "轻屿贴图"
    panel.sourceURL = sourceURL
    let view = PictureView(image: image)
    view.imageScaling = .scaleProportionallyUpOrDown
    view.toolTip = "拖动吸附 · ⌥ 自由移动 · 双指或滚轮缩放 · ⌘滚轮调透明度 · 右键菜单 · 双击关闭"
    panel.contentView = view
    panel.original = image
    panel.owner = self
    panel.group = activeGroup
    panel.resizeImage(on: screen, center: NSEvent.mouseLocation, factor: nil)
    if restoring {
      windows.append(panel)
      return true
    }
    if hidden {
      hidden = false
      refresh()
    }
    windows.append(panel)
    manager?.reload()
    panel.focusPicture()
    return true
  }

  #if INTEGRATION
  // Attach an offscreen editor without showing a full-screen pin in a test.
  func attachPinFixture(_ image: NSImage, editor: EditorPanel) {
    precondition(pin(image, sourceURL: nil, restoring: true))
    windows.last?.editor = editor
    updateAnnotationState()
  }
  #endif

  func closeAll() {
    for window in windows { window.close() }
    previous.removeAll()
    hidden = false
  }

  // Filter results are already rendered into each pin's own CGImage. The
  // shared renderer can be discarded without re-rendering any active pins.
  @discardableResult
  static func releaseFilterCache() -> Bool {
    guard let context = PictureView.cachedContext else { return false }
    context.clearCaches()
    PictureView.cachedContext = nil
    return true
  }

  private final class PictureView: NSImageView {
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var smooth = true
    // Invert encoded sRGB values even when the source uses a different display profile.
    private static let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
    static var cachedContext: CIContext?
    private static var context: CIContext {
      if let cachedContext { return cachedContext }
      let context = CIContext(options: [.workingColorSpace: rgb, .cacheIntermediates: false])
      cachedContext = context
      return context
    }
    private(set) var monochrome = false
    private(set) var inverted = false
    private var filtered: NSImage?
    var displayed: NSImage? { filtered ?? image }
    override var image: NSImage? { didSet { applyEffects(gray: monochrome, invert: inverted) } }
    func applyEffects(gray: Bool, invert: Bool) {
      // The window can outlive the raster that produced a search hit.
      // This also covers edits, replacements, transforms and crop undo.
      defer { (window as? Picture)?.invalidateSearch() }
      filtered = nil
      monochrome = false
      inverted = false
      needsDisplay = true
      guard gray || invert, let image else { return }
      guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        NSSound.beep()
        return
      }
      var source = CIImage(cgImage: cg)
      if gray {
        let weights = CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0)
        source = source.applyingFilter(
          "CIColorMatrix",
          parameters: [
            "inputRVector": weights, "inputGVector": weights, "inputBVector": weights,
          ])
      }
      if invert { source = source.applyingFilter("CIColorInvert") }
      guard
        let result = Self.context.createCGImage(
          source, from: source.extent, format: .RGBA8, colorSpace: Self.rgb)
      else {
        NSSound.beep()
        return
      }
      filtered = NSImage(cgImage: result, size: image.size)
      if let filtered { CaptureRedactions.of(image).attach(to: filtered) }
      monochrome = gray
      inverted = invert
    }
    override func draw(_ dirtyRect: NSRect) {
      NSGraphicsContext.saveGraphicsState()
      defer { NSGraphicsContext.restoreGraphicsState() }
      NSGraphicsContext.current?.imageInterpolation = smooth ? .high : .none
      displayed?.draw(
        in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
        hints: [
          .interpolation: NSNumber(value: (smooth ? NSImageInterpolation.high : .none).rawValue)
        ])
    }
  }
  final class Picture: NSPanel {
    weak var owner: PinnedPictures?
    fileprivate var original: NSImage?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    private var picture: NSImage? { (contentView as? NSImageView)?.image }

    private var pictureView: PictureView? { contentView as? PictureView }
    private var gray: Bool { pictureView?.monochrome == true }
    private var inverted: Bool { pictureView?.inverted == true }
    var displayedImage: NSImage? { pictureView?.displayed }
    @objc private func toggleGray() { pictureView?.applyEffects(gray: !gray, invert: inverted) }
    @objc private func toggleInvert() { pictureView?.applyEffects(gray: gray, invert: !inverted) }

    // Keep tools outside the image so they cannot become part of a crop, copy or saved pin.
    private final class ToolPanel: NSPanel {
      override var canBecomeKey: Bool { false }
      override var canBecomeMain: Bool { false }
      let percent = NSButton()
      static let size = CGSize(width: 334, height: 36)

      init(for picture: Picture) {
        super.init(contentRect: CGRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "贴图工具栏"
        level = .floating
        collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        let bar = NSView(frame: CGRect(origin: .zero, size: Self.size))
        bar.addGlass(radius: 11)
        bar.setAccessibilityElement(true)
        bar.setAccessibilityRole(.toolbar)
        bar.setAccessibilityLabel(title)
        contentView = bar

        var x: CGFloat = 6
        func button(_ name: String, _ icon: String?, _ action: Selector, _ shortcut: String = "") {
          let button = icon == nil ? percent : NSButton()
          let width: CGFloat = icon == nil ? 55 : 30
          button.frame = CGRect(x: x, y: 3, width: width, height: 30)
          button.bezelStyle = .accessoryBarAction
          button.showsBorderOnlyWhileMouseInside = true
          button.refusesFirstResponder = true
          button.target = picture
          button.action = action
          button.title = ""
          button.toolTip = shortcut.isEmpty ? name : name + "  " + shortcut
          button.setAccessibilityLabel(name)
          if let icon {
            button.image = NSImage(systemSymbolName: icon, accessibilityDescription: name)
            button.imagePosition = .imageOnly
            button.symbolConfiguration = .init(pointSize: 14, weight: .medium)
          } else {
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
          }
          bar.addSubview(button)
          x += width
        }
        func divider() {
          let line = NSBox(frame: CGRect(x: x + 4, y: 10, width: 1, height: 16))
          line.boxType = .separator
          bar.addSubview(line)
          x += 9
        }
        button("缩小", "minus", #selector(Picture.zoomOutPin), "−")
        button("原始大小", nil, #selector(Picture.actualSize))
        button("放大", "plus", #selector(Picture.zoomInPin), "+")
        divider()
        button("标注", "pencil.tip.crop.circle", #selector(Picture.annotate))
        button("裁剪贴图", "crop", #selector(Picture.beginCrop), "X")
        divider()
        button("复制图像", "doc.on.doc", #selector(Picture.copyPicture), "⌘C")
        button("图像另存为…", "square.and.arrow.down", #selector(Picture.saveAs), "⌘S")
        divider()
        button("更多贴图操作", "ellipsis", #selector(Picture.showMore(_:)))
        button("关闭贴图", "xmark", #selector(Picture.dismissPicture), "Esc")

        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                     NSWindow.didChangeScreenNotification] {
          NotificationCenter.default.addObserver(self, selector: #selector(reposition),
                                                 name: name, object: picture)
        }
      }

      @objc func reposition() {
        guard let pin = parent as? Picture, let bounds = pin.screen?.visibleFrame,
              let size = pin.picture?.size else { return }
        let zoom = Int((100 * pin.frame.width / size.width).rounded())
        percent.title = "\(zoom)%"
        percent.setAccessibilityValue("\(zoom)%")
        setFrameOrigin(Picture.toolOrigin(image: pin.frame, visible: bounds))
      }
    }

    static func toolOrigin(image: CGRect, visible: CGRect) -> CGPoint {
      let size = ToolPanel.size
      let area = visible.insetBy(dx: 6, dy: 6)
      let x = min(max(image.midX - size.width / 2, area.minX), area.maxX - size.width)
      let below = image.minY - size.height - 7
      let above = image.maxY + 7
      let y = below >= area.minY ? below : above + size.height <= area.maxY ? above : area.minY
      return CGPoint(x: x.rounded(), y: min(y, area.maxY - size.height).rounded())
    }

    private var tools: ToolPanel?
    private func showTools() {
      // AppKit can defer key status when an accessory app is activated from another app.
      guard isVisible, !ignoresMouseEvents, crop == nil, editor == nil else { return }
      for other in owner?.windows ?? [] where other !== self && other.tools?.isVisible == true {
        other.hideTools()
      }
      let panel = tools ?? ToolPanel(for: self)
      tools = panel
      if panel.parent == nil { addChildWindow(panel, ordered: .above) }
      panel.reposition()
      if !panel.isVisible { panel.orderFront(nil) }
    }
    func hideTools() {
      guard let tools, tools.parent === self else { return }
      removeChildWindow(tools)
      tools.orderOut(nil)
    }
    override func accessibilityChildren() -> [Any]? {
      var children = super.accessibilityChildren() ?? []
      if let tools, tools.isVisible, let bar = tools.contentView { children.append(bar) }
      return children
    }
    override func becomeKey() {
      super.becomeKey()
      showTools()
    }
    override func resignKey() {
      hideTools()
      super.resignKey()
    }
    override func orderOut(_ sender: Any?) {
      dismissHint()
      hideTools()
      super.orderOut(sender)
    }
    @objc private func zoomOutPin() { stepZoom(-0.1) }
    @objc private func zoomInPin() { stepZoom(0.1) }
    @objc private func actualSize() {
      guard let picture else { return }
      thumbnail = nil
      scalePicture(picture.size.width / frame.width)
    }
    @objc private func showMore(_ sender: NSButton) {
      pictureMenu().popUp(positioning: nil, at: CGPoint(x: 0, y: -3), in: sender)
    }

    fileprivate func focusPicture() {
      if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
      makeKeyAndOrderFront(nil)
      makeFirstResponder(contentView)
      showTools()
    }

    private var crop: PinCropView?
    private var previousCrop: (NSImage, CGRect, URL?)?
    @objc func passThrough() {
      ignoresMouseEvents.toggle()
      if ignoresMouseEvents { hideTools(); resignKey() }
    }
    @objc func beginCrop() {
      guard crop == nil, let contentView else { return }
      focusPicture()
      hideTools()
      let view = PinCropView(frame: contentView.bounds)
      view.autoresizingMask = [.width, .height]
      contentView.addSubview(view)
      crop = view
      dragOffset = nil
    }
    private func stopCrop() {
      guard let crop else { return }
      crop.removeFromSuperview()
      self.crop = nil
      showTools()
    }
    private func commitCrop() {
      guard let crop, let picture,
        let cg = picture.cgImage(forProposedRect: nil, context: nil, hints: nil)
      else { return }
      let r = crop.rect
      let b = crop.bounds
      guard !r.isNull, r.width >= 4, r.height >= 4 else {
        NSSound.beep()
        return
      }
      let sx = CGFloat(cg.width) / b.width
      let sy = CGFloat(cg.height) / b.height
      let pixels = CGRect(
        x: r.minX * sx, y: (b.maxY - r.maxY) * sy, width: r.width * sx, height: r.height * sy
      ).integral
      guard let part = cg.cropping(to: pixels) else { return }
      let size = CGSize(
        width: picture.size.width * CGFloat(part.width) / CGFloat(cg.width),
        height: picture.size.height * CGFloat(part.height) / CGFloat(cg.height))
      previousCrop = (picture, frame, sourceURL)
      stopCrop()
      let cropped = NSImage(cgImage: part, size: size)
      let transform = CGAffineTransform(
        a: CGFloat(cg.width) / pixels.width, b: 0, c: 0, d: CGFloat(cg.height) / pixels.height,
        tx: -pixels.minX / pixels.width, ty: (pixels.maxY - CGFloat(cg.height)) / pixels.height)
      CaptureRedactions.of(picture).attach(to: cropped, transform: transform)
      replaceCrop(cropped, r.offsetBy(dx: frame.minX, dy: frame.minY), nil)
    }
    private func replaceCrop(_ image: NSImage, _ rect: CGRect, _ url: URL?) {
      clearTransforms()
      sourceURL = url
      pictureView?.image = image
      original = image
      setFrame(rect, display: true)
    }
    @objc func undoCrop() {
      guard let (image, rect, url) = previousCrop else { return }
      previousCrop = nil
      replaceCrop(image, rect, url)
    }
    override func close() {
      dismissHint()
      hideTools()
      ignoresMouseEvents = false
      crop?.removeFromSuperview()
      crop = nil
      endEditing()
      if owner?.windows.contains(self) == true { owner?.previous[group] = self }
      owner?.windows.removeAll { $0 === self }
      invalidateSearch()
      owner?.manager?.reload()
      super.close()
    }

    func resizeImage(
      on screen: NSScreen, center: CGPoint, factor: CGFloat?,
      anchor: CGPoint = CGPoint(x: 0.5, y: 0.5)
    ) {
      guard let size = picture?.size else { return }
      let bounds = screen.visibleFrame.insetBy(dx: 6, dy: 6)
      let fit = min(bounds.width / size.width, bounds.height / size.height)
      let scale =
        factor.map {
          min(fit, max(32 / max(size.width, size.height), frame.width / size.width * $0))
        }
        ?? min(1, fit * 0.72)
      let w = max(1, round(size.width * scale))
      let h = max(1, round(size.height * scale))
      let rect = CGRect(
        x: min(bounds.maxX - w, max(bounds.minX, center.x - w * anchor.x)),
        y: min(bounds.maxY - h, max(bounds.minY, center.y - h * anchor.y)),
        width: w, height: h)
      setFrame(rect, display: true)
    }

    @discardableResult
    func copyImage(to board: NSPasteboard, ifUnchangedSince generation: Int? = nil) -> Bool {
      guard let picture = displayedImage else { return false }
      let masks = CaptureRedactions.of(picture)
      let object: NSPasteboardWriting
      if masks.isEmpty {
        object = picture
      } else {
        let item = NSPasteboardItem()
        guard let data = picture.tiffRepresentation, item.setData(data, forType: .tiff),
          masks.write(to: item) else { return false }
        object = item
      }
      if let generation, board.changeCount != generation { return false }
      board.clearContents()
      return board.writeObjects([object])
    }

    @objc private func copyPicture() { if !copyImage(to: .general) { NSSound.beep() } }
    private var angle = 0
    private var horizontal = false
    private var vertical = false
    private var lastScale: CGFloat = 1
    private func clearTransforms() {
      angle = 0
      horizontal = false
      vertical = false
      lastScale = 1
      thumbnail = nil
    }
    func toggleOriginalSize() {
      guard let picture else { return }
      let current = frame.width / picture.size.width
      let target: CGFloat
      if abs(frame.width - picture.size.width) < 0.5 {
        target = lastScale
      } else {
        lastScale = current
        target = 1
      }
      if horizontal { transform(3) }
      if vertical { transform(4) }
      thumbnail = nil
      scalePicture(target / current)
    }
    @objc func resetSize() {
      pictureView?.applyEffects(gray: false, invert: false)
      clearTransforms()
      if let original { (contentView as? NSImageView)?.image = original }
      alphaValue = 1
      thumbnail = nil
      if let picture { scalePicture(picture.size.width / frame.width) }
    }
    @objc private func dismissPicture() { close() }

    private var thumbnail: CGRect?
    private func scalePicture(_ factor: CGFloat) {
      if let screen {
        resizeImage(on: screen, center: CGPoint(x: frame.midX, y: frame.midY), factor: factor)
      }
    }
    // A narrow or shallow pin cannot contain even a single line of feedback.
    // Use a click-through child that stays on the same screen as the pin.
    private final class HintPanel: NSPanel {
      override var canBecomeKey: Bool { false }
      override var canBecomeMain: Bool { false }
      let label = NSTextField(labelWithString: "")

      init(for pin: Picture) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "贴图提示"
        level = pin.level
        isReleasedWhenClosed = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        label.font = .systemFont(ofSize: 13, weight: .medium)
        let view = NSView(frame: .zero)
        view.addGlass(radius: 10)
        view.addSubview(label)
        contentView = view
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                     NSWindow.didChangeScreenNotification] {
          NotificationCenter.default.addObserver(self, selector: #selector(reposition),
                                                 name: name, object: pin)
        }
      }

      @objc func reposition() {
        guard let pin = parent as? Picture, let screen = pin.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let size = CGSize(width: ceil(label.fittingSize.width) + 24, height: 32)
        let origin = Picture.hintOrigin(image: pin.frame, visible: visible, size: size)
        setFrame(CGRect(origin: origin, size: size), display: true)
        label.frame = CGRect(x: 12, y: floor((size.height - label.fittingSize.height) / 2),
                             width: size.width - 24, height: ceil(label.fittingSize.height))
      }
    }

    static func hintOrigin(image: CGRect, visible: CGRect, size: CGSize) -> CGPoint {
      let area = visible.insetBy(dx: 6, dy: 6)
      let tools = CGRect(origin: toolOrigin(image: image, visible: visible), size: ToolPanel.size)
      let x = min(max(image.midX - size.width / 2, area.minX), area.maxX - size.width)
      // Prefer the free side, then the space beyond the toolbar at a screen edge.
      for y in [image.maxY + 7, image.minY - size.height - 7,
                tools.maxY + 7, tools.minY - size.height - 7] {
        let r = CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
        if area.contains(r) && !r.intersects(tools) && !r.intersects(image) { return r.origin }
      }
      return CGPoint(x: x.rounded(), y: min(area.maxY - size.height,
        max(area.minY, image.maxY - size.height - 7)).rounded())
    }

    private var hint: HintPanel?
    private var hideHint: Task<Void, Never>?
    private var gestureScale: CGFloat?
    func pinch(_ amount: CGFloat, phase: NSEvent.Phase, at point: CGPoint) {
      guard let picture, amount.isFinite else { return }
      let current = frame.width / picture.size.width
      if phase.contains(.began) || gestureScale == nil { gestureScale = current }
      let target = max(0.1, (gestureScale ?? current) * (1 + amount))
      stepZoom(target - current, at: point)
      gestureScale =
        phase.contains(.ended) || phase.contains(.cancelled)
        ? nil : min(target, (frame.width + 0.5) / picture.size.width)
    }
    func stepZoom(_ delta: CGFloat, at point: CGPoint? = nil) {
      guard let picture, let screen, delta != 0 else { return }
      let current = frame.width / picture.size.width
      let local = point ?? CGPoint(x: frame.width / 2, y: frame.height / 2)
      let anchor = CGPoint(x: local.x / frame.width, y: local.y / frame.height)
      resizeImage(
        on: screen, center: convertPoint(toScreen: local),
        factor: max(0.1, current + delta) / current, anchor: anchor)
      guard tools?.isVisible != true else { tools?.reposition(); return }
      showHint("缩放 \(Int((100*frame.width/picture.size.width).rounded()))%", for: .milliseconds(900))
    }
    private func showHint(_ text: String, for duration: Duration) {
      let panel = hint ?? HintPanel(for: self)
      hint = panel
      panel.label.stringValue = text
      if panel.parent == nil { addChildWindow(panel, ordered: .above) }
      panel.reposition()
      if isVisible && !panel.isVisible { panel.orderFront(nil) }
      hideHint?.cancel()
      hideHint = Task { [weak self] in
        do { try await Task.sleep(for: duration) } catch { return }
        self?.dismissHint()
      }
    }
    private func dismissHint() {
      hideHint?.cancel()
      hideHint = nil
      guard let hint else { return }
      if hint.parent === self { removeChildWindow(hint) }
      hint.orderOut(nil)
      self.hint = nil
    }
    private func transform(_ operation: Int) {
      guard let image = picture, let view = contentView as? NSImageView, let screen else { return }
      if operation < 3 {
        angle = (angle + (operation == 1 ? 270 : 90)) % 360
        swap(&horizontal, &vertical)
      } else if operation == 3 {
        horizontal.toggle()
      } else {
        vertical.toggle()
      }
      let size =
        operation < 3 ? NSSize(width: image.size.height, height: image.size.width) : image.size
      let transformed = NSImage(size: size, flipped: false) { rect in
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let t = NSAffineTransform()
        t.translateX(by: rect.midX, yBy: rect.midY)
        if operation < 3 {
          t.rotate(byDegrees: operation == 1 ? 90 : -90)
        } else {
          t.scaleX(by: operation == 3 ? -1 : 1, yBy: operation == 4 ? -1 : 1)
        }
        t.concat()
        image.draw(
          in: CGRect(
            x: -image.size.width / 2, y: -image.size.height / 2, width: image.size.width,
            height: image.size.height))
        return true
      }
      var geometry = CGAffineTransform(translationX: 0.5, y: 0.5)
      if operation < 3 {
        geometry = geometry.rotated(by: operation == 1 ? .pi / 2 : -.pi / 2)
      } else {
        geometry = geometry.scaledBy(x: operation == 3 ? -1 : 1, y: operation == 4 ? -1 : 1)
      }
      CaptureRedactions.of(image).attach(to: transformed,
        transform: geometry.translatedBy(x: -0.5, y: -0.5))
      view.image = transformed
      resizeImage(
        on: screen, center: CGPoint(x: frame.midX, y: frame.midY),
        factor: size.width / image.size.width)
    }
    @objc private func turnLeft() { transform(1) }
    @objc private func turnRight() { transform(2) }
    @objc private func mirror() { transform(3) }
    @objc private func flip() { transform(4) }
    @objc private func toggleThumbnail() {
      if let thumbnail {
        setFrame(thumbnail, display: true)
        self.thumbnail = nil
      } else {
        thumbnail = frame
        scalePicture(min(0.5, 128 / max(frame.width, frame.height)))
      }
    }
    private(set) var searchID = UUID()
    fileprivate func invalidateSearch() {
      let previous = searchID
      searchID = UUID()
      owner?.invalidatedSearch.send(previous)
    }
    var searchName:String {sourceURL?.lastPathComponent ?? ""}
    var searchGroup:String {group}
    fileprivate var sourceURL: URL?
    fileprivate var editor: EditorPanel?
    fileprivate var group = "Default"
    private var smooth = true
    private func endEditing() {
      if let host = editor?.contentView {
        CaptureOCRView.current(in: host)?.dismiss()
        (host as? CaptureCanvas)?.closeColorPanel()
      }
      editor?.orderOut(nil)
      editor = nil
      owner?.updateAnnotationState()
    }
    @objc func annotate() {
      guard let screen, let picture, editor == nil else { return }
      let area = screen.frame
      let panel = EditorPanel(
        contentRect: area, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
        defer: false)
      panel.backgroundColor = .clear
      panel.isOpaque = false
      panel.hasShadow = false
      panel.level = .floating
      panel.hidesOnDeactivate = false
      panel.acceptsMouseMovedEvents = true
      let canvas = CaptureCanvas(frame: CGRect(origin: .zero, size: area.size))
      panel.contentView = canvas
      canvas.editPin(picture, in: frame.offsetBy(dx: -area.minX, dy: -area.minY))
      canvas.complete = { [weak self, weak canvas] result in
        guard let self, let canvas else { return }
        self.endEditing()
        self.focusPicture()
        guard case .finish(let image, let destination) = result else { return }
        // An untouched editor returns the current transformed image. Keep the
        // original and its transform state paired for reset and session restore.
        if self.picture !== image {
          self.clearTransforms()
          self.pictureView?.image = image
          self.previousCrop = nil
          self.original = image
        }
        switch destination {
        case .copy:
          // The annotated pin stays available even if a newer copy wins.
          guard let generation = canvas.copyGeneration,
            self.copyImage(to: canvas.copyBoard, ifUnchangedSince: generation) else {
            let changed = canvas.copyGeneration != canvas.copyBoard.changeCount
            let reason = changed ? "剪贴板已更新，请重新复制" : "未复制，请重试"
            self.showHint(reason, for: .seconds(2))
            return
          }
        case .save, .quickSave: self.saveAs()
        default: break
        }
      }
      editor = panel
      owner?.updateAnnotationState()
      orderOut(nil)
      panel.makeKeyAndOrderFront(nil)
      panel.makeFirstResponder(canvas)
    }
    @objc private func saveAs() {
      guard let data = displayedImage?.tiffRepresentation,
        let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
      else {
        NSSound.beep()
        return
      }
      let panel = NSSavePanel()
      panel.allowedContentTypes = [.png]
      panel.nameFieldStringValue = "贴图.png"
      guard panel.runModal() == .OK, let url = panel.url else { return }
      do { try png.write(to: url, options: .atomic) } catch { NSApp.presentError(error) }
    }
    @objc private func replaceFile() {
      let panel = NSOpenPanel()
      panel.allowedContentTypes = [.image]
      guard panel.runModal() == .OK, let url = panel.url else { return }
      if !replaceImage(at: url) { NSSound.beep() }
    }
    func replaceImage(at url: URL) -> Bool {
      guard let image = PinnedPictures.fileImage(at: url) else { return false }
      previousCrop = nil
      original = image
      sourceURL = url
      resetSize()
      return true
    }
    @objc private func pastePicture() {
      if owner?.pinClipboard(.general) != true { NSSound.beep() }
    }
    @objc private func reveal() {
      if let sourceURL { NSWorkspace.shared.activateFileViewerSelecting([sourceURL]) }
    }
    @objc private func copyPath() {
      guard let sourceURL else { return }
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(sourceURL.path, forType: .string)
    }
    @objc private func shadowToggle() { hasShadow.toggle() }
    @objc private func smoothing() {
      smooth.toggle()
      (contentView as? PictureView)?.smooth = smooth
      contentView?.needsDisplay = true
    }
    @objc private func preset(_ sender: NSMenuItem) {
      guard let picture, let percent = sender.representedObject as? Double else { return }
      thumbnail = nil
      scalePicture(percent * picture.size.width / frame.width)
    }
    @objc fileprivate func moveGroup(_ item: NSMenuItem) {
      if let name = item.representedObject as? String {
        owner?.move(self, to: name)
      } else {
        owner?.promptGroup(moving: self)
      }
    }
    @objc private func destroyPicture() {
      owner?.windows.removeAll { $0 === self }
      close()
    }
    func pictureMenu() -> NSMenu {
      let menu = NSMenu()
      @discardableResult func add(_ title: String, _ action: Selector?, to parent: NSMenu? = nil)
        -> NSMenuItem
      {
        let item = (parent ?? menu).addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
        return item
      }
      func branch(_ name: String) -> NSMenu {
        let sub = NSMenu()
        add(name, nil).submenu = sub
        return sub
      }
      add("复制图像", #selector(copyPicture))
      add("图像另存为…", #selector(saveAs))
      if sourceURL != nil {
        menu.addItem(.separator())
        add("复制 源文件路径", #selector(copyPath))
      }
      menu.addItem(.separator())
      add("显示工具条", #selector(annotate))
      add("裁剪贴图 (X)", #selector(beginCrop))
      if previousCrop != nil { add("撤销裁剪", #selector(undoCrop)) }
      add("鼠标穿透 (P) · 从菜单栏恢复", #selector(passThrough))
      add("窗口阴影", #selector(shadowToggle)).state = hasShadow ? .on : .off
      menu.addItem(.separator())
      let zoom = branch("缩放")
      for (title, ratio) in [("33.3%", 1.0 / 3), ("50%", 0.5), ("100%", 1.0), ("200%", 2.0)] {
        add(title, #selector(preset(_:)), to: zoom).representedObject = ratio
      }
      zoom.addItem(.separator())
      let size = picture?.size ?? frame.size
      add("\(Int((100*frame.width/size.width).rounded()))%   当前", nil, to: zoom)
      add("平滑处理", #selector(smoothing), to: zoom).state = smooth ? .on : .off
      let process = branch("图像处理")
      add("向左旋转", #selector(turnLeft), to: process)
      add("向右旋转", #selector(turnRight), to: process)
      add("水平翻转", #selector(mirror), to: process)
      add("垂直翻转", #selector(flip), to: process)
      process.addItem(.separator())
      add("灰度显示", #selector(toggleGray), to: process).state = gray ? .on : .off
      add("反色显示", #selector(toggleInvert), to: process).state = inverted ? .on : .off
      menu.addItem(.separator())
      add("粘贴", #selector(pastePicture))
      add("替换为文件…", #selector(replaceFile))
      add("移动到分组", nil).submenu = owner?.groupMenu(moving: self)
      if sourceURL != nil { add("在文件夹中查看", #selector(reveal)) }
      menu.addItem(.separator())
      add("关闭", #selector(dismissPicture))
      add("销毁", #selector(destroyPicture))
      menu.addItem(.separator())
      let info = branch("\(Int(frame.width)) × \(Int(frame.height))")
      for text in [
        "所在组: \(group)", "缩放: \(Int((100*frame.width/size.width).rounded()))%", "旋转: \(angle)°",
        "不透明度: \(Int((alphaValue*100).rounded()))%", "水平镜像: \(horizontal ? "是":"否")",
        "垂直镜像: \(vertical ? "是":"否")", "灰度显示: \(gray ? "是":"否")", "反色显示: \(inverted ? "是":"否")",
      ] {
        add(text, nil, to: info).isEnabled = false
      }
      return menu
    }
    fileprivate func snapshot(in folder: URL) throws -> Snapshot? {
      guard let original, let cg = original.cgImage(forProposedRect: nil, context: nil, hints: nil),
        let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
      else { return nil }
      let id = UUID()
      try png.write(to: folder.appendingPathComponent(id.uuidString + ".png"), options: .atomic)
      let boxes = CaptureRedactions.of(original).savedBoxes
      return Snapshot(
        file: id, size: original.size, frame: frame, group: group, alpha: alphaValue,
        shadow: hasShadow, smooth: smooth, gray: gray, inverted: inverted, horizontal: horizontal,
        vertical: vertical, angle: angle, source: sourceURL, exclusions: boxes.isEmpty ? nil : boxes)
    }
    fileprivate func restore(_ item: Snapshot) {
      group = item.group
      if [90, 180, 270].contains(item.angle) {
        for _ in 0..<(item.angle / 90) { transform(2) }
      }
      if item.horizontal { transform(3) }
      if item.vertical { transform(4) }
      if !item.smooth { smoothing() }
      pictureView?.applyEffects(gray: item.gray, invert: item.inverted)
      hasShadow = item.shadow
      alphaValue = max(0.1, min(1, item.alpha))
      let rect = item.frame
      if NSScreen.screens.contains(where: {
        let hit = $0.visibleFrame.intersection(rect)
        return !hit.isNull && hit.width >= min(24, rect.width) && hit.height >= min(24, rect.height)
      }) {
        setFrame(rect, display: false)
      } else if let screen = NSScreen.main {
        let area = screen.visibleFrame
        let factor = min(1, area.width / rect.width, area.height / rect.height)
        let w = rect.width * factor
        let h = rect.height * factor
        setFrame(
          CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h), display: false)
      }
    }
    private var dragOffset: CGPoint?
    func snappedOrigin(_ proposed: CGRect) -> CGPoint {
      let tolerance: CGFloat = 6
      var dx = tolerance
      var dy = tolerance
      var left: CGFloat?
      var right: CGFloat?
      var bottom: CGFloat?
      var top: CGFloat?
      func align(_ x: CGFloat, _ y: CGFloat) {
        if abs(x) < abs(dx) { dx = x }
        if abs(y) < abs(dy) { dy = y }
      }
      for screen in NSScreen.screens where screen.frame.intersects(proposed) {
        let r = screen.visibleFrame
        align(r.minX - proposed.minX, r.minY - proposed.minY)
        align(r.maxX - proposed.maxX, r.maxY - proposed.maxY)
      }
      for other in owner?.windows ?? []
      where other !== self && other.isVisible && other.group == group {
        let r = other.frame
        if proposed.maxY > r.minY && proposed.minY < r.maxY {
          if r.maxX <= proposed.minX { left = max(left ?? r.maxX, r.maxX) }
          if r.minX >= proposed.maxX { right = min(right ?? r.minX, r.minX) }
        }
        if proposed.maxX > r.minX && proposed.minX < r.maxX {
          if r.maxY <= proposed.minY { bottom = max(bottom ?? r.maxY, r.maxY) }
          if r.minY >= proposed.maxY { top = min(top ?? r.minY, r.minY) }
        }
        guard proposed.insetBy(dx: -tolerance, dy: -tolerance).intersects(r) else { continue }
        align(r.minX - proposed.maxX, r.minY - proposed.maxY)
        align(r.maxX - proposed.minX, r.maxY - proposed.minY)
        align(r.minX - proposed.minX, r.minY - proposed.minY)
        align(r.maxX - proposed.maxX, r.maxY - proposed.maxY)
      }
      // Prefer touching edges. Otherwise center in the gap between the nearest two neighbors.
      if dx == tolerance, let left, let right {
        align(((left + right - proposed.width) / 2).rounded() - proposed.minX, tolerance)
      }
      if dy == tolerance, let bottom, let top {
        align(tolerance, ((bottom + top - proposed.height) / 2).rounded() - proposed.minY)
      }
      return proposed.offsetBy(dx: dx == tolerance ? 0 : dx, dy: dy == tolerance ? 0 : dy).origin
    }
    override func sendEvent(_ event: NSEvent) {
      if let crop {
        switch event.type {
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp: crop.select(event)
        case .rightMouseDown: stopCrop()
        case .keyDown:
          if event.keyCode == 53 { stopCrop() }
          if [36, 76].contains(event.keyCode) { commitCrop() }
        default: break
        }
        return
      }
      if event.type == .keyDown && event.keyCode == 6 && event.modifierFlags.contains(.command)
        && previousCrop != nil
      {
        undoCrop()
        return
      }
      switch event.type {
      case .leftMouseDown:
        if event.clickCount == 2 {
          if event.modifierFlags.contains(.shift) { toggleThumbnail() } else { close() }
          return
        }
        focusPicture()
        dragOffset = event.locationInWindow
      case .leftMouseUp: dragOffset = nil
      case .leftMouseDragged:
        guard let offset = dragOffset else {
          super.sendEvent(event)
          return
        }
        // Global event coordinates remain stable as the panel moves between queued events.
        let p = event.cgEvent?.unflippedLocation ?? convertPoint(toScreen: event.locationInWindow)
        let proposed = CGRect(
          origin: CGPoint(x: p.x - offset.x, y: p.y - offset.y), size: frame.size)
        setFrameOrigin(
          event.modifierFlags.contains(.option) ? proposed.origin : snappedOrigin(proposed))
      case .otherMouseDown where event.buttonNumber == 2: toggleOriginalSize()
      case .magnify:
        pinch(event.magnification, phase: event.phase, at: event.locationInWindow)
      case .scrollWheel:
        let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.008 : 0.1)
        if !event.modifierFlags.intersection([.control, .command]).isEmpty {
          alphaValue = min(1, max(0.1, alphaValue + delta))
          return
        }
        guard delta != 0 else { return }
        let step =
          event.hasPreciseScrollingDeltas ? min(0.1, max(-0.1, delta)) : (delta > 0 ? 0.1 : -0.1)
        stepZoom(step, at: event.locationInWindow)
      case .rightMouseDown:
        focusPicture()
        guard let contentView else { return }
        NSMenu.popUpContextMenu(pictureMenu(), with: event, for: contentView)
      case .keyDown
      where (123...126).contains(event.keyCode)
        && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty:
        // Keyboard positioning bypasses drag snapping, including at screen edges.
        let dx: CGFloat = event.keyCode == 123 ? -1 : event.keyCode == 124 ? 1 : 0
        let dy: CGFloat = event.keyCode == 125 ? -1 : event.keyCode == 126 ? 1 : 0
        let next = frame.offsetBy(dx: dx, dy: dy)
        if NSScreen.screens.contains(where: { $0.frame.intersects(next) }) {
          setFrameOrigin(next.origin)
        }
      case .keyDown where event.keyCode == 1 && event.modifierFlags.contains(.command): saveAs()
      case .keyDown where event.keyCode == 9 && event.modifierFlags.contains(.command):
        pastePicture()
      case .keyDown where event.keyCode == 53: close()
      case .keyDown where event.keyCode == 8 && event.modifierFlags.contains(.command):
        copyPicture()
      case .keyDown:
        // The number pad and some input sources report different characters for the same keys.
        let key: String
        switch event.keyCode {
        case 18, 83: key = "1"
        case 19, 84: key = "2"
        case 20, 85: key = "3"
        case 21, 86: key = "4"
        case 23, 87: key = "5"
        case 22, 88: key = "6"
        case 24, 69, 81: key = "+"
        case 27, 78: key = "-"
        default: key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        }
        switch key {
        case "x"
        where event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty:
          beginCrop()
        case "p"
        where event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty:
          passThrough()
        case "1", "2", "3", "4": if let i = Int(key) { transform(i) }
        case "5", "6":
          guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
          else {
            super.sendEvent(event)
            return
          }
          if !event.isARepeat { if key == "5" { toggleGray() } else { toggleInvert() } }
        case "+", "=", "-":
          if !event.modifierFlags.intersection([.command, .control]).isEmpty {
            alphaValue = min(1, max(0.1, alphaValue + (key == "-" ? -0.1 : 0.1)))
          } else {
            stepZoom(key == "-" ? -0.1 : 0.1)
          }
        case "w" where event.modifierFlags.contains(.command): close()
        default: super.sendEvent(event)
        }
      default: super.sendEvent(event)
      }
    }
  }
}
