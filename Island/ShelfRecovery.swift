import Combine
import Foundation

/// Only the explicit shelf is persisted. History, previews, passwords and operation results stay out.
@MainActor
final class ShelfRecovery {
  private let store: Store
  private weak var model: Model?
  private var subscription: AnyCancellable?
  private var pending: Task<Void, Never>?
  private var preserveUnread = false
  private var cleared = false
  private let queue = DispatchQueue(label: "local.kyle.DropIsland.shelf", qos: .utility)

  init(
    directory: URL = URL.applicationSupportDirectory
      .appendingPathComponent("local.kyle.DropIsland/Shelf", isDirectory: true)
  ) {
    store = Store(directory: directory)
  }

  func start(_ model: Model) {
    guard subscription == nil else { return }
    self.model = model
    preserveUnread = false
    cleared = false
    queue.sync { store.saved.removeAll() }
    if model.restoreShelf {
      do {
        if let (state, copies) = try store.load(into: model.scratch) {
          // Launch Services can deliver an open-files event before didFinishLaunching.
          let opened = !model.entries.isEmpty
          let openedSelection = model.selectedID
          model.groupName = state.active ?? "默认"
          var groups = [String: ShelfGroup]()
          for (name, draft) in state.drafts ?? [:] {
            groups[name] = ShelfGroup(draft: draft, editing: state.groupEditing?[name] ?? !draft.isEmpty)
          }
          var current = [URL]()
          for (index, url) in state.files.enumerated() {
            if let owner = state.owners?[index], owner != model.groupName {
              groups[owner, default: ShelfGroup()].entries.append(Entry(url))
            } else { current.append(url) }
          }
          model.parked = groups
          if !current.isEmpty { model.add(current) }
          if !copies.isEmpty {
            var bindings = [UUID: ImageCopy]()
            for entry in model.entries + groups.values.flatMap(\.entries) {
              if let copy = copies[entry.url] { bindings[entry.id] = copy }
            }
            queue.sync { store.saved = bindings }
          }
          if model.draft.isEmpty { model.draft = state.draft }
          if opened {
            if let openedSelection { model.selectedID = openedSelection }
          } else {
            if let url = state.selectedFile, let entry = model.entries.first(where: { $0.url == url }) {
              model.selectedID = entry.id
            }
            model.editing = model.entries.isEmpty ? !model.draft.isEmpty : state.editing
          }
        }
      } catch {
        preserveUnread = true
        model.error = "未能恢复上次暂存，请检查本机存储空间和权限。"
      }
    }
    // Capture the overlap while both groups still reference the file. By the
    // next debounced save the original group may have dropped its last row.
    let entries = model.$entries.handleEvents(receiveOutput: { [weak self, weak model] rows in
      guard let self, let model, model.restoreShelf, !model.parked.isEmpty, !rows.isEmpty else { return }
      // @Published emits before assignment. Reordering the active group must
      // never scan parked groups or touch the filesystem.
      let previous = Set(model.entries.map(\.id))
      let additions = rows.filter { !previous.contains($0.id) }
      guard !additions.isEmpty else { return }
      let scratch = model.scratch.standardizedFileURL.path
      var incoming = [URL: UUID]()
      for entry in additions where entry.url.deletingLastPathComponent().standardizedFileURL.path == scratch {
        incoming[entry.url.standardizedFileURL] = entry.id
      }
      guard !incoming.isEmpty else { return }
      for group in model.parked.values {
        for entry in group.entries {
          guard let target = incoming[entry.url.standardizedFileURL],
            let info = try? store.regularFile(entry.url) else { continue }
          // Observe the new source now, before it can disappear. Compare with
          // the last successful write on the same queue, including pending I/O.
          let version = Version(info)
          queue.async { [store, source = entry.id] in
            guard store.saved[target] == nil, let copy = store.saved[source],
              copy.version == version else { return }
            store.saved[target] = copy
          }
        }
      }
    })
    subscription = Publishers.CombineLatest4(
      model.$restoreShelf, entries, model.$draft, model.$editing
    ).combineLatest(model.$renaming, model.$parked, model.$groupName).dropFirst(preserveUnread ? 1 : 0)
      .sink { [weak self, weak model] values, renaming, parked, _ in
        guard let self else { return }
        let (enabled, entries, draft, _) = values
        pending?.cancel()
        guard !renaming else { return }
        if preserveUnread && enabled && entries.isEmpty && draft.isEmpty { return }
        preserveUnread = false
        if !enabled || (entries.isEmpty && draft.isEmpty && parked.isEmpty) {
          guard !cleared else { return }
          do {
            try queue.sync { try self.store.clear() }
            cleared = true
          } catch {
            model?.error = "暂存恢复副本未能清除，请检查本机存储权限。"
          }
        } else {
          cleared = false
          pending = Task { [weak self, weak model] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self, let model, model.restoreShelf, !model.renaming else { return }
            let state = State(model)
            queue.async { [store, weak model] in
              do { try store.write(state) } catch {
                Task { @MainActor [weak model] in
                  guard let model, model.restoreShelf, model.error.isEmpty else { return }
                  model.error = "暂存未能保存，请检查本机存储空间和权限。"
                }
              }
            }
          }
        }
      }
  }

  /// Keep observing edits if the user needs to cancel quitting and retry the save.
  @discardableResult
  func stop(keepObserving: Bool = false) -> Bool {
    guard model?.renaming != true else { return false }
    pending?.cancel()
    pending = nil
    if let model, !preserveUnread || !model.restoreShelf {
      let state = State(model)
      let enabled = model.restoreShelf
      do {
        try queue.sync {
          if enabled { try store.write(state) } else { try store.clear() }
        }
      } catch {
        model.error = enabled && (!state.files.isEmpty || !state.draft.isEmpty)
          ? "暂存未能完整保存，请检查本机存储空间和权限。"
          : "暂存恢复副本未能清除，请检查本机存储权限。"
        return false
      }
    }
    if !keepObserving {
      subscription = nil
      model = nil
    }
    return true
  }

  private struct State: Codable {
    var files: [URL]
    let draft: String
    let editing: Bool
    var images: [Int: UUID]
    var selectedFile: URL?
    var active: String?
    var owners: [Int:String]?
    var drafts: [String:String]?
    var groupEditing: [String:Bool]?

    @MainActor init(_ model: Model) {
      active = model.groupName
      drafts = model.parked.mapValues(\.draft)
      groupEditing = model.parked.mapValues(\.editing)
      var all = model.entries
      var names = [Int:String]()
      for (name, group) in model.parked {
        for entry in group.entries {
          names[all.count] = name
          all.append(entry)
        }
      }
      owners = names
      files = all.map(\.url)
      draft = model.draft
      editing = model.editing
      selectedFile = model.entries.first { $0.id == model.selectedID }?.url
      images = [:]
      let scratchPath = model.scratch.standardizedFileURL.path
      // Entry IDs are resolved to copy IDs on the serial writer before encoding.
      for (index, entry) in all.enumerated()
      where entry.url.deletingLastPathComponent().standardizedFileURL.path == scratchPath
      {
        images[index] = entry.id
      }
    }

    // Keep image indices aligned with the file list after dropping missing sources.
    mutating func omit(_ missing: Set<Int>) {
      guard !missing.isEmpty else { return }
      var kept = [URL]()
      var names = [Int:String]()
      var copies = [Int: UUID]()
      for (index, file) in files.enumerated() where !missing.contains(index) {
        names[kept.count] = owners?[index]
        if let id = images[index] { copies[kept.count] = id }
        kept.append(file)
      }
      owners = names
      files = kept
      images = copies
      if let selectedFile, !kept.contains(selectedFile) { self.selectedFile = nil }
    }
  }

  private struct Version: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let seconds: time_t
    let nanos: Int
    let changed: time_t
    let changedNanos: Int

    init(_ info: stat) {
      device = info.st_dev
      inode = info.st_ino
      size = info.st_size
      seconds = info.st_mtimespec.tv_sec
      nanos = info.st_mtimespec.tv_nsec
      changed = info.st_ctimespec.tv_sec
      changedNanos = info.st_ctimespec.tv_nsec
    }
  }

  private struct ImageCopy {
    let id: UUID
    let version: Version
  }

  // All access to saved is confined to the serial shelf queue.
  private final class Store: @unchecked Sendable {
    let directory: URL
    var saved: [UUID: ImageCopy] = [:]
    init(directory: URL) { self.directory = directory }
    private var manifest: URL { directory.appendingPathComponent("shelf.json") }
    private var mirror: URL { directory.appendingPathComponent("shelf-mirror.json") }
    private var fm: FileManager { .default }

    private func prepare() throws {
      var folder = directory
      try fm.createDirectory(
        at: folder, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
      else { throw CocoaError(.fileWriteNoPermission) }
      try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
      var attributes = URLResourceValues()
      attributes.isExcludedFromBackup = true
      try folder.setResourceValues(attributes)
    }

    private func image(_ id: UUID) -> URL {
      directory.appendingPathComponent(id.uuidString + ".clip")
    }

    // Use fresh metadata. URL resource values may be cached from when the row was added.
    func regularFile(_ file: URL) throws -> stat? {
      var info = stat()
      guard lstat(file.path, &info) == 0 else {
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      guard info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadNoPermission) }
      return info
    }

    private func saveImage(_ source: URL, version: Version, as target: URL, previous: Version?) throws {
      let copy = try regularFile(target)
      if let copy, version == previous, version.size == copy.st_size,
        version.seconds == copy.st_mtimespec.tv_sec, version.nanos == copy.st_mtimespec.tv_nsec {
        return
      }
      // An image edited in place must replace the old bytes only after a complete copy.
      let staged = image(UUID())
      try fm.copyItem(at: source, to: staged)
      defer { try? fm.removeItem(at: staged) }
      guard let latest = try regularFile(source), Version(latest) == version,
        try regularFile(staged)?.st_size == version.size
      else { throw CocoaError(.fileReadUnknown) }
      guard rename(staged.path, target.path) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    }

    func load(into scratch: URL) throws -> (State, [URL: ImageCopy])? {
      guard fm.fileExists(atPath: manifest.path) || fm.fileExists(atPath: mirror.path) else { return nil }
      try prepare()
      func decode(_ file: URL) throws -> State {
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
      }
      var state: State
      do { state = try decode(manifest) }
      catch { state = try decode(mirror) }
      var restored = [URL]()
      var names = [Int:String]()
      var copies = [URL: ImageCopy]()
      var destinations = [UUID: URL]()
      for (index, url) in state.files.enumerated() {
        guard url.isFileURL else { continue }
        if let id = state.images[index] {
          if let target = destinations[id] {
            names[restored.count] = state.owners?[index]
            restored.append(target)
            continue
          }
          let name = url.lastPathComponent
          let source = image(id)
          guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
            try regularFile(source) != nil
          else { continue }
          if copies.isEmpty {
            try fm.createDirectory(
              at: scratch, withIntermediateDirectories: true,
              attributes: [.posixPermissions: 0o700])
          }
          var target = scratch.appendingPathComponent(name)
          if fm.fileExists(atPath: target.path) {
            target = scratch.appendingPathComponent(UUID().uuidString)
            if !url.pathExtension.isEmpty { target.appendPathExtension(url.pathExtension) }
          }
          try fm.copyItem(at: source, to: target)
          destinations[id] = target
          guard let info = try regularFile(target) else { throw CocoaError(.fileReadUnknown) }
          copies[target] = ImageCopy(id: id, version: Version(info))
          if state.selectedFile == url { state.selectedFile = target }
          names[restored.count] = state.owners?[index]
          restored.append(target)
        } else if fm.fileExists(atPath: url.path) {
          names[restored.count] = state.owners?[index]
          restored.append(url)
        }
      }
      state.owners = names
      state.files = restored
      state.images = [:]
      return (state, copies)
    }

    func write(_ snapshot: State) throws {
      var state = snapshot
      guard !state.files.isEmpty || !state.draft.isEmpty || state.drafts?.isEmpty == false else {
        try clear()
        return
      }
      try prepare()
      var missing = Set<Int>()
      var previous = [URL: ImageCopy]()
      for (index, row) in snapshot.images {
        if let copy = saved[row] { previous[state.files[index].standardizedFileURL] = copy }
      }
      var shared = [URL: ImageCopy]()
      var next = [UUID: ImageCopy]()
      for (index, row) in snapshot.images {
        let url = state.files[index].standardizedFileURL
        let copy: ImageCopy
        if let current = shared[url] {
          copy = current
        } else if let info = try regularFile(url) {
          let prior = previous[url]
          copy = ImageCopy(id: prior?.id ?? row, version: Version(info))
          try saveImage(url, version: copy.version, as: image(copy.id), previous: prior?.version)
          shared[url] = copy
        } else if let prior = saved[row], try regularFile(image(prior.id)) != nil {
          // A missing source can only use a backup this row previously owned.
          copy = prior
        } else {
          missing.insert(index)
          continue
        }
        next[row] = copy
        state.images[index] = copy.id
      }
      state.omit(missing)
      if state.files.isEmpty && state.draft.isEmpty && state.drafts?.isEmpty != false {
        try clear()
        return
      }
      let data = try JSONEncoder().encode(state)
      // The mirror may be the only readable copy. Keep it until the new primary commits.
      try data.write(to: manifest, options: .atomic)
      saved = next
      do {
        try data.write(to: mirror, options: .atomic)
      } catch {
        // A stale mirror must not bring back removed items on the next recovery.
        try removeFile(mirror)
        throw error
      }
      try prune(keeping: Set(state.images.values))
    }

    private func removeFile(_ url: URL) throws {
      guard fm.fileExists(atPath: url.path) else { return }
      guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
      else { throw CocoaError(.fileWriteNoPermission) }
      try fm.removeItem(at: url)
    }

    // Never use a path from the manifest as a deletion target.
    private func prune(keeping ids: Set<UUID>) throws {
      for name in try fm.contentsOfDirectory(atPath: directory.path) {
        guard name.hasSuffix(".clip"), let id = UUID(uuidString: String(name.dropLast(5))),
          !ids.contains(id)
        else { continue }
        try removeFile(image(id))
      }
    }

    func clear() throws {
      saved.removeAll()
      guard fm.fileExists(atPath: directory.path) else { return }
      guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
      else { throw CocoaError(.fileWriteNoPermission) }
      try removeFile(mirror)
      try removeFile(manifest)
      try prune(keeping: [])
    }
  }
}
