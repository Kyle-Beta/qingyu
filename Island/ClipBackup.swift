import Combine
import CryptoKit
import Foundation
import Security
import Synchronization

// Only authenticated, encrypted files are written. The key is never stored in
// preferences or beside the backup. Do not create a replacement key on read.
private enum ClipKey {
  static func key(create: Bool) throws -> SymmetricKey {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "local.kyle.DropIsland.clipboard",
      kSecAttrAccount as String: "history-v1",
      kSecAttrSynchronizable as String: false
    ]
    var read = query
    read[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(read as CFDictionary, &result)
    if status == errSecSuccess, let data = result as? Data, data.count == 32 {
      return SymmetricKey(data: data)
    }
    guard create && status == errSecItemNotFound else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    let key = SymmetricKey(size: .bits256)
    var insert = query
    insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    insert[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
    let added = SecItemAdd(insert as CFDictionary, nil)
    guard added == errSecSuccess else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(added))
    }
    return key
  }
}

// Accessed on the backup's serial queue. The index is the commit point:
// publish it after new payloads are durable and before deleting obsolete ones.
final class ClipStore {
  struct Index: Codable, Equatable {
    let version: Int
    let positions: [ClipPosition]
    let groups: [ClipGroup]

    init(items: [ClipItem], groups: [ClipGroup]) {
      version = 1
      positions = items.map(ClipPosition.init)
      self.groups = groups
    }
  }

  private let directory: URL
  private let provider: @Sendable (Bool) throws -> SymmetricKey
  private var cachedKey: SymmetricKey?
  private let indexName = "history.islet"
  private let fm = FileManager()

  init(directory: URL = URL.applicationSupportDirectory
    .appendingPathComponent("local.kyle.DropIsland/Clipboard", isDirectory: true),
    key: (@Sendable (Bool) throws -> SymmetricKey)? = nil) {
    self.directory = directory
    provider = key ?? { try ClipKey.key(create: $0) }
  }

  private func key(create: Bool) throws -> SymmetricKey {
    if let cachedKey { return cachedKey }
    let value = try provider(create)
    cachedKey = value
    return value
  }

  private func filename(_ position: ClipPosition) -> String {
    position.revision.uuidString + ".clip"
  }

  // Pin the managed folders once per transaction. System and home directory
  // paths may use aliases, but neither of the app's folders may redirect us.
  private func openDirectory(create: Bool = false) throws -> Int32? {
    let parent = directory.deletingLastPathComponent()
    let name = directory.lastPathComponent
    guard directory.isFileURL, !name.isEmpty, name != ".", name != "..", !name.contains("/"),
      !directory.path.contains("\0") else { throw CocoaError(.fileReadInvalidFileName) }
    let managed = parent.lastPathComponent == "local.kyle.DropIsland"
    let base = managed ? parent.deletingLastPathComponent() : parent
    // Leave the existing Application Support directory's permissions alone.
    let flags = O_RDONLY | O_CLOEXEC | O_DIRECTORY
    var folder = open(base.path, flags)
    if folder < 0 && create && errno == ENOENT {
      try fm.createDirectory(at: base, withIntermediateDirectories: true,
                             attributes: [.posixPermissions: 0o700])
      folder = open(base.path, flags)
    }
    // Only actual absence means there is nothing to restore or clear.
    if folder < 0 && !create && errno == ENOENT { return nil }
    guard folder >= 0 else { throw CocoaError(.fileReadUnknown) }
    for part in managed ? [parent.lastPathComponent, name] : [name] {
      let container = folder
      defer { close(container) }
      if create, mkdirat(container, part, 0o700) != 0, errno != EEXIST { throw CocoaError(.fileWriteUnknown) }
      folder = openat(container, part, flags | O_NOFOLLOW)
      if folder < 0 && !create && errno == ENOENT { return nil }
      guard folder >= 0 else { throw CocoaError(.fileReadUnknown) }
    }
    return folder
  }

  private func verify(_ folder: Int32) throws {
    guard let live = try openDirectory() else { throw CocoaError(.fileReadUnknown) }
    defer { close(live) }
    var original = stat(), current = stat()
    guard fstat(folder, &original) == 0, fstat(live, &current) == 0,
      original.st_dev == current.st_dev, original.st_ino == current.st_ino
    else { throw CocoaError(.fileReadUnknown) }
  }

  private func exists(_ file: String, in folder: Int32, skippingOthers: Bool = false) throws -> Bool {
    var info = stat()
    if fstatat(folder, file, &info, AT_SYMLINK_NOFOLLOW) != 0 {
      if errno == ENOENT { return false }
      throw CocoaError(.fileReadUnknown)
    }
    if info.st_mode & S_IFMT == S_IFREG {
      // A linked payload may still contain a copy of the history. Do not
      // silently report a successful clear while it remains in this folder.
      guard info.st_nlink == 1 else { throw CocoaError(.fileReadCorruptFile) }
      return true
    }
    if skippingOthers { return false }
    throw CocoaError(.fileReadCorruptFile)
  }

  private func write<T: Encodable>(_ value: T, to file: String, in folder: Int32) throws {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let data = try encoder.encode(value)
    let sealed = try AES.GCM.seal(data, using: key(create: true), authenticating: Data(file.utf8))
    guard let bytes = sealed.combined else { throw CocoaError(.fileWriteUnknown) }
    // An interrupted write is an unreferenced encrypted record. Use the
    // same naming scheme so the next prune or explicit clear also removes it.
    let staged = UUID().uuidString + ".clip"
    let fd = openat(folder, staged, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    do {
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      try handle.write(contentsOf: bytes)
      try handle.close()
      // Waiting on the key can outlive the directory, including when the
      // first encrypted file is a new payload and not the index.
      try verify(folder)
      _ = try exists(file, in: folder)
      guard renameat(folder, staged, folder, file) == 0 else { throw CocoaError(.fileWriteUnknown) }
    } catch {
      unlinkat(folder, staged, 0)
      throw error
    }
  }

  private func read<T: Decodable>(_ type: T.Type, from file: String, in folder: Int32) throws -> T {
    let fd = openat(folder, file, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
      (1...100 * 1_048_576).contains(info.st_size),
      var data = try handle.read(upToCount: Int(info.st_size)) else { throw CocoaError(.fileReadCorruptFile) }
    while data.count < info.st_size {
      guard let more = try handle.read(upToCount: Int(info.st_size) - data.count), !more.isEmpty
      else { throw CocoaError(.fileReadCorruptFile) }
      data.append(more)
    }
    let sealed = try AES.GCM.SealedBox(combined: data)
    let bytes = try AES.GCM.open(sealed, using: key(create: false), authenticating: Data(file.utf8))
    return try PropertyListDecoder().decode(type, from: bytes)
  }

  func load(lifetime: Int, now: Date = Date()) throws -> ([(ClipPosition, ClipRecord)], [ClipGroup]) {
    guard let folder = try openDirectory() else { return ([], []) }
    defer { close(folder) }
    guard try exists(indexName, in: folder) else {
      try verify(folder)
      return ([], [])
    }
    let index = try read(Index.self, from: indexName, in: folder)
    guard index.version == 1, index.positions.count <= 500,
      Set(index.positions.map(\.id)).count == index.positions.count,
      Set(index.groups.map(\.id)).count == index.groups.count else { throw CocoaError(.fileReadCorruptFile) }
    var records = [(ClipPosition, ClipRecord)]()
    var remaining = 96 * 1_048_576
    for position in index.positions {
      if !position.pinned && lifetime > 0 && now.timeIntervalSince(position.date) >= Double(lifetime) {
        continue
      }
      let record = try read(ClipRecord.self, from: filename(position), in: folder)
      guard (0...remaining).contains(record.byteCount) else { throw CocoaError(.fileReadCorruptFile) }
      remaining -= record.byteCount
      // Older backups may contain a sensitive address only in HTML or RTF.
      if let screened = record.screened(at: position) { records.append(screened) }
    }
    let active = Set(records.map { $0.0.id })
    var groups = index.groups
    for i in groups.indices { groups[i].members.formIntersection(active) }
    try verify(folder)
    return (records, groups)
  }

  func save(_ index: Index, records: [ClipRecord]) throws {
    guard !records.isEmpty || !index.groups.isEmpty else { try clear(); return }
    guard let folder = try openDirectory(create: true) else { throw CocoaError(.fileWriteUnknown) }
    defer { close(folder) }
    _ = try exists(indexName, in: folder)
    var keep = Set<String>()
    for (position, record) in zip(index.positions, records) {
      let file = filename(position)
      keep.insert(file)
      if try !exists(file, in: folder) { try write(record, to: file, in: folder) }
    }
    try write(index, to: indexName, in: folder)
    try prune(folder, keeping: keep)
  }

  private func prune(_ folder: Int32, keeping names: Set<String>) throws {
    // Enumerate only names. Never resolve them through the path for removal:
    // unlinkat stays in the pinned directory and cannot delete a folder.
    try verify(folder)
    let files = try fm.contentsOfDirectory(atPath: directory.path)
    try verify(folder)
    for file in files where file.hasSuffix(".clip") && !names.contains(file)
      && UUID(uuidString: String(file.dropLast(5))) != nil {
      guard try exists(file, in: folder, skippingOthers: true) else { continue }
      if unlinkat(folder, file, 0) != 0 && errno != ENOENT {
        throw CocoaError(.fileWriteUnknown)
      }
    }
    try verify(folder)
  }

  func clear() throws {
    defer { cachedKey = nil }
    guard let folder = try openDirectory() else { return }
    defer { close(folder) }
    if try exists(indexName, in: folder), unlinkat(folder, indexName, 0) != 0,
      errno != ENOENT { throw CocoaError(.fileWriteUnknown) }
    try prune(folder, keeping: [])
    if try exists(indexName, in: folder) { throw CocoaError(.fileWriteUnknown) }
  }
}

@MainActor
final class ClipBackup {
  static let eraseFailure = "无法删除剪贴板备份，旧加密文件可能仍在本机。请检查备份目录、文件链接和权限后重试。"
  // Only the live clipboard supplies its own defaults. No path, key or
  // clipboard data is saved here, just an outstanding explicit clear.
  private static let clearKey = "pendingClipboardHistoryClear"
  private let clearDefaults: UserDefaults?
  private let store: Mutex<ClipStore>
  private let queue = DispatchQueue(label: "local.kyle.DropIsland.clipboard.backup", qos: .utility)
  private weak var state: ClipState?
  private var observers = Set<AnyCancellable>()
  private var pending: Task<Void, Never>?
  private var enabled = false
  private var unread = false
  private var pendingErase = false
  private var generation = 0
  @MainActor private final class Restore {
    // The reader transfers its snapshot once. Deletions stay on the main actor.
    nonisolated let result = Mutex<Result<([ClipItem], [ClipGroup]), Error>?>(nil)
    var removed: [ClipItem] = []
  }
  private var restoring: Restore?
  var isRestoring: Bool { restoring != nil }
  private(set) var lastSavedAt: Date?
  var report: (String) -> Void = { _ in }

  init(store: sending ClipStore = ClipStore(), clearDefaults: UserDefaults? = nil) {
    self.store = Mutex(store)
    self.clearDefaults = clearDefaults
  }

  func start(_ state: ClipState, enabled: Bool) {
    self.state = state
    self.enabled = enabled
    // An unread backup is preserved unless the user explicitly cleared it.
    // Finish that request before any restore can reopen the old index.
    if clearDefaults?.bool(forKey: Self.clearKey) == true { pendingErase = true }
    if enabled && !pendingErase {
      let session = Restore()
      restoring = session
      let lifetime = state.lifetime()
      state.history.willRemove = { [weak session] item in session?.removed.append(item) }
      queue.async { [self] in
        let value = Result {
          let (records, groups) = try store.withLock { try $0.load(lifetime: lifetime) }
          // Classification can also be expensive for a large batch.
          return (records.map { $0.1.item(at: $0.0) }, groups)
        }
        session.result.withLock { $0 = value }
        Task { @MainActor [weak self] in self?.finishRestore(session) }
      }
    }
    state.didClearHistory = { [weak self] in self?.erase(explicitClear: true) }
    state.history.$items.map { $0.map(ClipPosition.init) }.removeDuplicates()
      .combineLatest(state.$groups.removeDuplicates())
      .sink { [weak self] _ in self?.schedule() }
      .store(in: &observers)
    if !enabled || pendingErase {
      if erase() && enabled { schedule() }
    }
  }

  private func finishRestore(_ session: Restore) {
    guard restoring === session, let state else { return }
    state.history.willRemove = nil
    restoring = nil
    do {
      let (items, groups) = try session.result.withLock { result in
        guard let saved = result else { throw CocoaError(.fileReadUnknown) }
        result = nil
        return try saved.get()
      }
      let ids = state.history.restoreBackup(items, removed: session.removed, lifetime: state.lifetime())
      func remap(_ mapping: [UUID: UUID]) -> [ClipGroup] {
        groups.map { original in
          var group = original
          group.members = Set(group.members.compactMap { mapping[$0] })
          return group
        }
      }
      if !session.removed.isEmpty {
        let pins = Set(items.lazy.filter(\.pinned).compactMap { ids.deleted[$0.id] })
        state.mergeUndoMetadata(pins: pins, groups: remap(ids.deleted), saved: items)
      }
      state.groups.append(contentsOf: remap(ids.active))
      schedule()
    } catch {
      unread = true
      report("无法读取剪贴板备份，已保留原文件。请检查钥匙串和文件权限后重启。")
    }
  }

  func setEnabled(_ value: Bool) {
    guard state != nil, enabled != value || pendingErase else { return }
    if value && pendingErase && !erase() { return }
    enabled = value
    if value { schedule() } else { erase() }
  }

  @discardableResult
  private func erase(explicitClear: Bool = false) -> Bool {
    // The disabled setting already prevents a restore. With backup enabled,
    // remember an explicit clear before waiting for any old read or write.
    // A restart must finish the clear even if that wait was interrupted.
    if enabled && explicitClear {
      pendingErase = true
      clearDefaults?.set(true, forKey: Self.clearKey)
    }
    restoring = nil
    state?.history.willRemove = nil
    pending?.cancel()
    generation += 1
    do {
      try queue.sync { try store.withLock { try $0.clear() } }
      unread = false
      if pendingErase { clearDefaults?.removeObject(forKey: Self.clearKey) }
      pendingErase = false
      lastSavedAt = nil
      report("")
      return true
    } catch {
      pendingErase = true
      report(Self.eraseFailure)
      return false
    }
  }

  private func schedule() {
    guard enabled, !unread, !pendingErase, restoring == nil else { return }
    pending?.cancel()
    pending = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
      self?.save(wait: false)
    }
  }

  private func reportSave(_ error: String, hasContents: Bool) {
    // A successful empty save deletes the index. It must not be displayed
    // as a newly created backup when the user reopens settings.
    if error.isEmpty { lastSavedAt = hasContents ? Date() : nil }
    report(error)
  }

  @discardableResult
  private func save(wait: Bool) -> Bool {
    guard let state, enabled, !unread else { return !unread }
    generation += 1
    let token = generation
    let items = state.history.items
    let index = ClipStore.Index(items: items, groups: state.groups)
    let hasContents = !index.positions.isEmpty || !index.groups.isEmpty
    let records = items.map(ClipRecord.init)
    let write: @Sendable () -> String = { [self] in
      do {
        try store.withLock { try $0.save(index, records: records) }
        return ""
      } catch { return "无法保存剪贴板历史，请检查钥匙串和可用空间。" }
    }
    if wait {
      let error = queue.sync(execute: write)
      reportSave(error, hasContents: hasContents)
      return error.isEmpty
    }
    queue.async { [weak self] in
      let error = write()
      Task { @MainActor in
        guard let self, self.generation == token else { return }
        self.reportSave(error, hasContents: hasContents)
      }
    }
    return true
  }

  func flush() -> Bool {
    // Finish a requested erase before saving anything copied afterwards.
    if pendingErase && !erase() { return false }
    // A manual flush, sleep or quit can precede the main-actor completion.
    // Join the serial reader here so an empty snapshot never replaces its index.
    if let restoring {
      queue.sync {}
      finishRestore(restoring)
    }
    pending?.cancel()
    return save(wait: true)
  }

  func stop() {
    observers.removeAll()
    state?.didClearHistory = {}
    _ = flush()
    state = nil
  }
}
