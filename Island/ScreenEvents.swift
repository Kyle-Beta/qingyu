import AppKit
import Combine

/// Spotlight reports only newly created system screenshot files. No folder scan or key interception.
@MainActor
final class ScreenEvents: NSObject {
  private var query: NSMetadataQuery?
  private var since = Date()
  private var seen = Set<URL>()
  private(set) var pending: [URL] = []
  private var directory = URL.desktopDirectory
  private weak var desktop: Desktop?
  private var subscriptions = Set<AnyCancellable>()
  private var spaceChange: Task<Void, Never>?

  static func accepts(_ file: URL, created: Date, since: Date, folder: URL) -> Bool {
    file.isFileURL && created >= since && !file.lastPathComponent.hasPrefix(".")
      && ["png", "jpg", "jpeg", "heic", "tiff", "tif", "gif"].contains(
        file.pathExtension.lowercased())
      && file.deletingLastPathComponent().standardizedFileURL.path
        == folder.standardizedFileURL.path
  }

  func start(_ owner: Desktop) {
    desktop = owner
    let center = NSWorkspace.shared.notificationCenter
    for name in [
      NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification,
      NSWorkspace.screensDidWakeNotification,
    ] {
      center.publisher(for: name).receive(on: RunLoop.main).sink { [weak self] _ in
        self?.rescan(activation: name == NSWorkspace.didActivateApplicationNotification)
      }.store(in: &subscriptions)
    }
    owner.model.$avoidFullScreen.receive(on: RunLoop.main).sink { [weak self] _ in
      self?.rescan()
    }.store(in: &subscriptions)
    owner.model.$systemScreenshots.sink { [weak self] enabled in self?.configure(enabled) }
      .store(in: &subscriptions)
    owner.model.objectWillChange
      .filter { [weak self] _ in self?.pending.isEmpty == false }
      .debounce(for: .milliseconds(160), scheduler: RunLoop.main)
      .sink { [weak self] _ in self?.drain() }.store(in: &subscriptions)
  }

  func stop() {
    subscriptions.removeAll()
    spaceChange?.cancel()
    configure(false)
  }

  private func configure(_ enabled: Bool) {
    query?.stop()
    NotificationCenter.default.removeObserver(self)
    query = nil
    seen.removeAll()
    pending.removeAll()
    guard enabled else { return }
    let location =
      UserDefaults.standard.persistentDomain(forName: "com.apple.screencapture")?["location"]
      as? String
    directory =
      location.map {
        URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true)
      } ?? .desktopDirectory
    since = Date()
    let q = NSMetadataQuery()
    q.searchScopes = [directory.path]
    q.predicate = NSPredicate(
      format: "kMDItemIsScreenCapture == 1 AND kMDItemFSCreationDate >= %@", since as NSDate)
    q.notificationBatchingInterval = 0.35
    for name in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
      NotificationCenter.default.addObserver(
        self, selector: #selector(updated(_:)), name: name, object: q)
    }
    query = q
    if !q.start() { desktop?.model.error = "系统截图监听未能启动，请检查截图位置和 Spotlight。" }
  }

  @objc private func updated(_ note: Notification) {
    guard let query else { return }
    query.disableUpdates()
    defer { query.enableUpdates() }
    let items =
      note.userInfo?[NSMetadataQueryUpdateAddedItemsKey] as? [NSMetadataItem]
      ?? query.results.compactMap { $0 as? NSMetadataItem }
    for item in items {
      guard let path = item.value(forAttribute: "kMDItemPath") as? String,
        let date = item.value(forAttribute: "kMDItemFSCreationDate") as? Date
      else { continue }
      let url = URL(fileURLWithPath: path)
      guard Self.accepts(url, created: date, since: since, folder: directory),
        seen.insert(url).inserted
      else { continue }
      pending.append(url)
    }
    drain()
  }

  func drain() {
    guard !pending.isEmpty, let desktop else { return }
    let model = desktop.model
    guard !model.busy, !model.sharing, !model.isChoosing, !model.translating,
      model.archiveScreen == nil, model.outcome == nil,
      !(desktop.panel.isVisible && (model.editing || model.showingLive || model.fileSearch != nil))
    else { return }
    let batch = pending
    pending.removeAll()
    let files = batch.filter { url in
      guard
        let v = try? url.resourceValues(forKeys: [
          .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        ]),
        v.isRegularFile == true, v.isSymbolicLink != true, (v.fileSize ?? 0) > 0
      else { return false }
      return !model.files.contains(url)
    }
    guard let last = files.last else { return }
    if files.count > 1 { model.add(Array(files.dropLast())) }
    model.capture.receive(last, model: model, systemFile: true)
    desktop.showIncomingBadge()
  }

  private func rescan(activation: Bool = false) {
    spaceChange?.cancel()
    spaceChange = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(230)) } catch { return }
      guard let desktop = self?.desktop else { return }
      if desktop.panel.isVisible && !desktop.model.pinned && !desktop.temporary,
        !(activation && desktop.protectsDrop()),
        let screen = desktop.panel.screen, desktop.obscured(screen)
      {
        desktop.hide()
      } else {
        desktop.refreshBadge()
      }
    }
  }

  static func fills(_ frame: CGRect, screen: CGRect) -> Bool {
    abs(frame.minX - screen.minX) <= 2 && abs(frame.minY - screen.minY) <= 2
      && abs(frame.width - screen.width) <= 3 && abs(frame.height - screen.height) <= 3
  }
}

extension Desktop {
  func obscured(_ screen: NSScreen) -> Bool {
    #if INTEGRATION
    if let fullScreenFixture { return model.avoidFullScreen && screen === fullScreenFixture }
    #endif
    guard model.avoidFullScreen, let front = NSWorkspace.shared.frontmostApplication,
      front != NSRunningApplication.current,
      let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32,
      let windows = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]]
    else { return false }
    let display = CGDisplayBounds(id)
    return windows.contains { window in
      guard window[kCGWindowOwnerPID as String] as? Int32 == front.processIdentifier,
        window[kCGWindowLayer as String] as? Int == 0,
        let bounds = window[kCGWindowBounds as String] as? NSDictionary,
        let frame = CGRect(dictionaryRepresentation: bounds)
      else { return false }
      return ScreenEvents.fills(frame, screen: display)
    }
  }

  func showIncomingBadge() {
    if !panel.isVisible {
      recentShelf = false
      revealBriefly()
      refreshBadge()
    }
  }
}
