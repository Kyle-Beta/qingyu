import Foundation

struct FolderRule: Codable, Identifiable, Equatable {
  var id = UUID()
  var extensions = ""
  var keyword = ""
  var destination = ""

  static let examples = [
    FolderRule(extensions: "jpg, jpeg, png, heic, gif, webp", destination: "图片"),
    FolderRule(extensions: "pdf, doc, docx, xls, xlsx, ppt, pptx", destination: "文档"),
    FolderRule(extensions: "zip, 7z, rar, tar, gz", destination: "压缩包"),
  ]

  var suffixes: [String] {
    extensions.lowercased().split { $0 == "," || $0 == "，" || $0.isWhitespace }
      .map { String($0.drop(while: { $0 == "." })) }
  }

  var valid: Bool {
    let parts = suffixes
    return (!parts.isEmpty || !keyword.isEmpty)
      && (extensions.isEmpty || !parts.isEmpty)
      && parts.allSatisfy { !$0.isEmpty && !$0.contains("/") }
      && !destination.isEmpty && destination.utf8.count <= 255
      && !destination.hasPrefix(".") && !destination.contains("/") && !destination.contains(":")
      && destination.rangeOfCharacter(from: .controlCharacters) == nil
  }

  func matches(_ name: String) -> Bool {
    guard keyword.isEmpty || name.localizedCaseInsensitiveContains(keyword) else { return false }
    return extensions.isEmpty || suffixes.contains { name.lowercased().hasSuffix("." + $0) }
  }
}

/// All filesystem operations are relative to the selected directory or one direct child.
final class SortFolder: @unchecked Sendable {
  private struct FileID: Hashable {
    let device: dev_t
    let inode: ino_t
  }

  struct Stamp: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let seconds: Int
    let nanos: Int

    init?(_ directory: Int32, _ name: String) {
      var info = stat()
      guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
        info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
        info.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0
      else { return nil }
      device = info.st_dev
      inode = info.st_ino
      size = info.st_size
      seconds = info.st_mtimespec.tv_sec
      nanos = info.st_mtimespec.tv_nsec
    }
  }

  struct Move: Identifiable, Equatable {
    let name: String
    let destination: String
    let stamp: Stamp
    var id: String { name }
    var target: String { destination + "/" + name }
    fileprivate init(_ name: String, _ rule: FolderRule, _ stamp: Stamp) {
      self.name = name
      destination = rule.destination
      self.stamp = stamp
    }
  }

  let url: URL
  private let fd: Int32
  private static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
  private static let temporary: Set<String> = [
    "part", "partial", "download", "crdownload", "tmp", "temp", "filepart", "icloud", "opdownload",
  ]

  init(_ url: URL) throws {
    let values = try url.resourceValues(forKeys: [.volumeIsLocalKey, .isPackageKey])
    guard values.volumeIsLocal == true, values.isPackage != true else {
      throw Failure("请选择本机的普通文件夹")
    }
    let handle = open(url.path, Self.flags)
    guard handle >= 0 else { throw Failure("无法打开文件夹，请检查访问权限") }
    self.url = url
    fd = handle
  }

  struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }

  deinit { close(fd) }

  private var current: Bool {
    var a = stat()
    var b = stat()
    return fstat(fd, &a) == 0 && lstat(url.path, &b) == 0
      && a.st_dev == b.st_dev && a.st_ino == b.st_ino
  }

  func names() throws -> Set<String> {
    guard current else { throw Failure("文件夹已移动或更换，请重新选择") }
    return Set(try FileManager.default.contentsOfDirectory(atPath: url.path))
  }

  func plan(_ names: Set<String>, rules: [FolderRule]) -> [Move] {
    let valid = rules.filter(\.valid)
    return names.compactMap { name -> Move? in
      guard !name.hasPrefix("."), !name.hasPrefix("~"), !name.contains("/"),
        !Self.temporary.contains((name as NSString).pathExtension.lowercased()),
        let rule = valid.first(where: { $0.matches(name) }),
        let stamp = Stamp(fd, name)
      else { return nil }
      return Move(name, rule, stamp)
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  // Scoped to a single serial batch. For small sets two fresh stat checks
  // are cheaper than building an index. For large sets group entries by
  // directory, including the destinations of links, not just their inodes.
  final class Protection {
    let paths: Set<String>
    private var held = Set<FileID>()
    private var watched = [String: Directory]()
    private var scan: [String] = []

    // Keep a single nonblocking event queue only during the batch. Watching
    // the protected entries avoids relisting a folder after each sibling move.
    private final class Changes {
      private let queue = kqueue()
      private var handles = [Int32]()
      private var names = [UInt: String]()
      // A nil base denotes absolute directory paths. In this mode
      // changes to the directory's children must invalidate the cache too.
      init?(_ base: String?, _ entries: [String: FileID]) {
        var limit = rlimit()
        guard queue >= 0, getrlimit(RLIMIT_NOFILE, &limit) == 0,
              entries.count <= min(base == nil ? 4096 : 1024, limit.rlim_cur / 4) else { return nil }
        var changes: [kevent] = []
        var mask = UInt32(NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE | NOTE_LINK)
        if base == nil { mask |= UInt32(NOTE_WRITE | NOTE_ATTRIB) }
        for (name, id) in entries {
          let path = base.map { $0 + "/" + name } ?? name
          let fd = open(path, O_EVTONLY | O_SYMLINK | O_CLOEXEC)
          guard fd >= 0 else { return nil }
          handles.append(fd)
          var info = stat()
          guard fstat(fd, &info) == 0, info.st_dev == id.device, info.st_ino == id.inode else { return nil }
          if base == nil {
            guard info.st_mode & S_IFMT == S_IFDIR else { return nil }
            names[UInt(fd)] = path
          }
          changes.append(kevent(ident: UInt(fd), filter: Int16(EVFILT_VNODE),
                                flags: UInt16(EV_ADD | EV_CLEAR),
                                fflags: mask,
                                data: 0, udata: nil))
        }
        guard kevent(queue, changes, Int32(changes.count), nil, 0, nil) == 0 else { return nil }
      }
      func unchanged() -> Bool {
        var event = kevent()
        var timeout = timespec()
        return kevent(queue, nil, 0, &event, 1, &timeout) == 0
      }
      // Drain only the affected directories. A structural change, queue
      // error or unbounded stream of writes requires a fresh snapshot.
      func changedDirectories() -> Set<String>? {
        var result = Set<String>()
        var timeout = timespec()
        var event = kevent()
        for _ in 0..<256 {
          let count = kevent(queue, nil, 0, &event, 1, &timeout)
          if count == 0 { return result }
          guard count == 1, event.flags & UInt16(EV_ERROR | EV_EOF) == 0,
            event.fflags & UInt32(NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE) == 0,
            let path = names[event.ident] else { return nil }
          result.insert(path)
        }
        return nil
      }
      deinit {
        if queue >= 0 { close(queue) }
        for fd in handles { close(fd) }
      }
    }

    // A vnode watch follows an object across renames. Cover intermediate
    // directories until only a few shared roots require fresh stat checks.
    private struct DirectoryWatch {
      let events: Changes
      let roots: [String: FileID]

      init?(_ folders: [String: Directory]) {
        guard (32...4096).contains(folders.count) else { return nil }
        var monitored = folders.mapValues(\.identity)
        var level = Array(folders.keys)
        while true {
          var parents = [String: FileID]()
          for path in level {
            let name = (path as NSString).lastPathComponent
            guard path.hasPrefix("/"), name != ".", name != ".." else { return nil }
            let parent = (path as NSString).deletingLastPathComponent
            if monitored[parent] == nil && parents[parent] == nil {
              guard let dir = Directory(parent) else { return nil }
              parents[parent] = dir.identity
            }
          }
          if parents.count <= 8 {
            roots = parents
            break
          }
          guard monitored.count + parents.count <= 4096 else { return nil }
          monitored.merge(parents) { current, _ in current }
          level = Array(parents.keys)
        }
        guard let queue = Changes(nil, monitored) else { return nil }
        // Close the gap between opening an ancestor and registering its watch.
        for (path, id) in monitored where folders[path] == nil {
          guard Directory(path)?.identity == id else { return nil }
        }
        events = queue
      }

      func changed() -> Set<String>? {
        guard roots.allSatisfy({ Directory($0.key)?.identity == $0.value }) else { return nil }
        return events.changedDirectories()
      }
    }

    private var directoryWatch: DirectoryWatch?
    private var triedDirectoryWatch = false
    private var canWatch = true

    private struct Directory {
      private var events: Changes?
      private var changedOnce = false
      let identity: FileID
      var changed: timespec
      var entries = [String: ino_t]()
      var missing = Set<String>()

      init?(_ path: String) {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        identity = FileID(device: info.st_dev, inode: info.st_ino)
        changed = info.st_ctimespec
      }

      // Moving a sibling also touches the directory. On a busy folder a
      // single listing avoids a separate filesystem lookup for every path.
      mutating func current(_ path: String, canWatch: inout Bool, force: Bool = false) -> Bool {
        guard let now = Directory(path), now.identity == identity else { return false }
        if let events { return events.unchanged() }
        if !force, changed.tv_sec == now.changed.tv_sec, changed.tv_nsec == now.changed.tv_nsec { return true }
        if changedOnce && canWatch && missing.isEmpty && entries.count >= 32 {
          // Only watch one frequently changing directory. A failure or low
          // descriptor limit falls back to the same bounded directory check.
          canWatch = false
          events = Changes(path, entries.mapValues { FileID(device: identity.device, inode: $0) })
        }
        // Check again after registration so no replacement can fall into
        // the gap between reading the directory and starting observation.
        guard events == nil ? matchesEntries(path) : lookup(path) else { return false }
        changedOnce = true
        changed = now.changed
        return true
      }

      private func lookup(_ path: String) -> Bool {
        var info = stat()
        for (name, expected) in entries {
          if lstat(path + "/" + name, &info) == 0 {
            if info.st_ino != expected { return false }
          } else if expected != 0 || errno != ENOENT { return false }
        }
        return true
      }

      private func matchesEntries(_ path: String) -> Bool {
        guard entries.count >= 32, let dir = opendir(path) else { return lookup(path) }
        defer { closedir(dir) }
        var found = 0
        var visited = 0
        errno = 0
        while let entry = readdir(dir) {
          visited += 1
          // Avoid walking a very large directory for a handful of references.
          if visited > 8 * entries.count + 256 { return lookup(path) }
          let name = withUnsafePointer(to: &entry.pointee.d_name) {
            String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
          }
          if let expected = entries[name] {
            guard entry.pointee.d_ino == expected else { return false }
            found += 1
          } else if !missing.isEmpty && missing.contains(name.lowercased()) {
            // A newly created name can differ in case on the default APFS
            // volume. Let the filesystem decide whether it resolves.
            return lookup(path)
          }
          errno = 0
        }
        return errno == 0 && found == entries.count - missing.count
      }
    }

    init(_ paths: Set<String>) {
      self.paths = paths
      if paths.count < 32 { scan = Array(paths) }
      else { rebuild() }
    }

    private func rebuild() {
      directoryWatch = nil
      triedDirectoryWatch = false
      held.removeAll(keepingCapacity: true)
      watched.removeAll(keepingCapacity: true)
      canWatch = true
      scan.removeAll(keepingCapacity: true)
      var pending = Array(paths)
      var seen = Set<String>()
      while let path = pending.popLast() {
        guard seen.insert(path).inserted else { continue }
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        if watched[parent] == nil { watched[parent] = Directory(parent) }
        guard watched[parent] != nil else { scan.append(path); continue }
        var info = stat()
        if lstat(path, &info) != 0 {
          if errno == ENOENT {
            watched[parent]?.entries[name] = 0
            watched[parent]?.missing.insert(name.lowercased())
          } else { scan.append(path) }
          continue
        }
        watched[parent]?.entries[name] = info.st_ino
        if info.st_mode & S_IFMT == S_IFLNK {
          // Keep '..' relative to the kernel-resolved parent, including
          // linked directories. Bound unusual chains and fall back to stat.
          if seen.count <= paths.count * 4,
             let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
            pending.append(target.hasPrefix("/") ? target : parent + "/" + target)
          } else { scan.append(path) }
        } else {
          held.insert(FileID(device: info.st_dev, inode: info.st_ino))
        }
      }
    }

    func contains(_ stamp: Stamp, at path: String) -> Bool {
      paths.contains(path) || referencesTarget(stamp)
    }

    fileprivate func referencesTarget(_ stamp: Stamp) -> Bool {
      if let directoryWatch {
        // Check changed entries even on volumes with coarse timestamps.
        // Intermediate ancestors only need structural event monitoring.
        if let changed = directoryWatch.changed() {
          for path in changed where watched[path] != nil {
            if watched[path]?.current(path, canWatch: &canWatch, force: true) != true {
              rebuild()
              break
            }
          }
        } else { rebuild() }
      } else if !watched.isEmpty {
        if !triedDirectoryWatch && watched.count >= 32 {
          triedDirectoryWatch = true
          directoryWatch = DirectoryWatch(watched)
          if directoryWatch != nil { canWatch = false }
        }
        // Validate the original snapshots after registering the queue too.
        for parent in Array(watched.keys) {
          if watched[parent]?.current(parent, canWatch: &canWatch, force: directoryWatch != nil) != true {
            rebuild()
            break
          }
        }
      }
      if held.contains(FileID(device: stamp.device, inode: stamp.inode)) { return true }
      return scan.contains { path in
        var info = stat()
        return stat(path, &info) == 0 && info.st_dev == stamp.device && info.st_ino == stamp.inode
      }
    }
  }

  func apply(_ moves: [Move], undo: Bool, protected: Set<String>) -> [Move] {
    let protection = Protection(protected)
    return moves.filter { apply($0, undo: undo, protection: protection) }
  }

  /// Revalidate the preview and refuse to replace an existing item, including on undo.
  func apply(_ move: Move, undo: Bool, protection: Protection) -> Bool {
    let path = url.appendingPathComponent(undo ? move.target : move.name).standardizedFileURL.path
    guard !protection.contains(move.stamp, at: path), current, move.stamp.size > 0 else { return false }
    let child = move.destination
    if !undo, Stamp(fd, move.name) != move.stamp { return false }
    if !undo, mkdirat(fd, child, 0o755) != 0, errno != EEXIST { return false }
    let subdir = openat(fd, child, Self.flags)
    guard subdir >= 0 else { return false }
    defer { close(subdir) }
    let subURL = url.appendingPathComponent(child, isDirectory: true)
    guard let values = try? subURL.resourceValues(forKeys: [.isPackageKey, .isHiddenKey]),
      values.isPackage != true, values.isHidden != true
    else { return false }
    let from = undo ? subdir : fd
    let to = undo ? fd : subdir
    return !protection.referencesTarget(move.stamp) && Stamp(from, move.name) == move.stamp
      && renameatx_np(from, move.name, to, move.name, UInt32(RENAME_EXCL)) == 0
  }
}
