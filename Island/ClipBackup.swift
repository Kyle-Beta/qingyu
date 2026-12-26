import Combine
import CryptoKit
import Foundation
import Security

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
  private let provider: (Bool) throws -> SymmetricKey
  private var cachedKey: SymmetricKey?
  private var indexURL: URL { directory.appendingPathComponent("history.islet") }
  private let fm = FileManager.default

  init(directory: URL = URL.applicationSupportDirectory
    .appendingPathComponent("local.kyle.DropIsland/Clipboard", isDirectory: true),
    key: ((Bool) throws -> SymmetricKey)? = nil) {
    self.directory = directory
    provider = key ?? ClipKey.key
  }

  private func key(create: Bool) throws -> SymmetricKey {
    if let cachedKey { return cachedKey }
    let value = try provider(create)
    cachedKey = value
    return value
  }

  private func url(_ position: ClipPosition) -> URL {
    directory.appendingPathComponent(position.revision.uuidString + ".clip")
  }

  private func write<T: Encodable>(_ value: T, to file: URL) throws {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let data = try encoder.encode(value)
    let sealed = try AES.GCM.seal(data, using: key(create: true),
                                  authenticating: Data(file.lastPathComponent.utf8))
    guard let bytes = sealed.combined else { throw CocoaError(.fileWriteUnknown) }
    try bytes.write(to: file, options: .atomic)
  }

  private func read<T: Decodable>(_ type: T.Type, from file: URL) throws -> T {
    let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
    guard info.isRegularFile == true, info.isSymbolicLink != true,
          let size = info.fileSize, size <= 100 * 1_048_576 else { throw CocoaError(.fileReadCorruptFile) }
    let sealed = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
    let bytes = try AES.GCM.open(sealed, using: key(create: false),
                                 authenticating: Data(file.lastPathComponent.utf8))
    return try PropertyListDecoder().decode(type, from: bytes)
  }

  func load(lifetime: Int, now: Date = Date()) throws -> ([(ClipPosition, ClipRecord)], [ClipGroup]) {
    do { _ = try fm.attributesOfItem(atPath: indexURL.path) }
    catch CocoaError.fileReadNoSuchFile { return ([], []) }
    let index = try read(Index.self, from: indexURL)
    guard index.version == 1, index.positions.count <= 500,
      Set(index.positions.map(\.id)).count == index.positions.count,
      Set(index.groups.map(\.id)).count == index.groups.count else { throw CocoaError(.fileReadCorruptFile) }
    var records = [(ClipPosition, ClipRecord)]()
    var remaining = 96 * 1_048_576
    for position in index.positions {
      if !position.pinned && lifetime > 0 && now.timeIntervalSince(position.date) >= Double(lifetime) {
        continue
      }
      let record = try read(ClipRecord.self, from: url(position))
      guard (0...remaining).contains(record.byteCount) else { throw CocoaError(.fileReadCorruptFile) }
      remaining -= record.byteCount
      // Older backups may contain a sensitive address only in HTML or RTF.
      if case .text(let value, let url, let formats) = record.payload,
        ClipPayload.containsAPIKey(value, url: url, formats: formats) { continue }
      records.append((position, record))
    }
    let active = Set(records.map { $0.0.id })
    var groups = index.groups
    for i in groups.indices { groups[i].members.formIntersection(active) }
    return (records, groups)
  }

  func save(_ index: Index, records: [ClipRecord]) throws {
    guard !records.isEmpty || !index.groups.isEmpty else { try clear(); return }
    try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                           attributes: [.posixPermissions: 0o700])
    var keep = Set<String>()
    for (position, record) in zip(index.positions, records) {
      let file = url(position)
      keep.insert(file.lastPathComponent)
      if !fm.fileExists(atPath: file.path) { try write(record, to: file) }
    }
    try write(index, to: indexURL)
    try prune(keeping: keep)
  }

  private func prune(keeping names: Set<String>) throws {
    for file in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      where file.pathExtension == "clip" && !names.contains(file.lastPathComponent)
        && UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
      try fm.removeItem(at: file)
    }
  }

  func clear() throws {
    guard fm.fileExists(atPath: directory.path) else { return }
    if fm.fileExists(atPath: indexURL.path) { try fm.removeItem(at: indexURL) }
    try prune(keeping: [])
    cachedKey = nil
  }
}

@MainActor
final class ClipBackup {
  private let store: ClipStore
  private let queue = DispatchQueue(label: "local.kyle.DropIsland.clipboard.backup", qos: .utility)
  private weak var state: ClipState?
  private var observers = Set<AnyCancellable>()
  private var pending: Task<Void, Never>?
  private var enabled = false
  private var unread = false
  private var generation = 0
  private final class Restore {
    // Written on queue and read on the main actor only after the job completes.
    var result: Result<([ClipItem], [ClipGroup]), Error>!
    var removed: [ClipItem] = []
  }
  private var restoring: Restore?
  var isRestoring: Bool { restoring != nil }
  var report: (String) -> Void = { _ in }

  init(store: ClipStore = ClipStore()) { self.store = store }

  func start(_ state: ClipState, enabled: Bool) {
    self.state = state
    self.enabled = enabled
    if enabled {
      let session = Restore()
      restoring = session
      let lifetime = state.lifetime()
      state.history.willRemove = { [weak session] item in session?.removed.append(item) }
      let read = DispatchWorkItem { [weak self, store] in
        session.result = Result {
          let (records, groups) = try store.load(lifetime: lifetime)
          // Classification can also be expensive for a large batch.
          return (records.map { $0.1.item(at: $0.0) }, groups)
        }
        Task { @MainActor in self?.finishRestore(session) }
      }
      queue.async(execute: read)
    }
    state.didClearHistory = { [weak self] in self?.erase() }
    state.history.$items.map { $0.map(ClipPosition.init) }.removeDuplicates()
      .combineLatest(state.$groups.removeDuplicates())
      .sink { [weak self] _ in self?.schedule() }
      .store(in: &observers)
    if !enabled { erase() }
  }

  private func finishRestore(_ session: Restore) {
    guard restoring === session, let state else { return }
    state.history.willRemove = nil
    restoring = nil
    do {
      let (items, groups) = try session.result.get()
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
    guard enabled != value else { return }
    enabled = value
    if value { schedule() } else { erase() }
  }

  private func erase() {
    restoring = nil
    state?.history.willRemove = nil
    pending?.cancel()
    generation += 1
    do {
      try queue.sync { try store.clear() }
      unread = false
      report("")
    } catch {
      report("无法清除剪贴板备份，请检查文件权限。")
    }
  }

  private func schedule() {
    guard enabled, !unread, restoring == nil else { return }
    pending?.cancel()
    pending = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
      self?.save(wait: false)
    }
  }

  @discardableResult
  private func save(wait: Bool) -> Bool {
    guard let state, enabled, !unread else { return !unread }
    generation += 1
    let token = generation
    let items = state.history.items
    let index = ClipStore.Index(items: items, groups: state.groups)
    let records = items.map(ClipRecord.init)
    let write = { [store] in
      do { try store.save(index, records: records); return "" }
      catch { return "无法保存剪贴板历史，请检查钥匙串和可用空间。" }
    }
    if wait {
      let error = queue.sync(execute: write)
      report(error)
      return error.isEmpty
    }
    queue.async { [weak self] in
      let error = write()
      Task { @MainActor in
        guard let self, self.generation == token else { return }
        self.report(error)
      }
    }
    return true
  }

  func flush() -> Bool {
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
