import Darwin
import Foundation

/// A bounded, read-only walk of a directory explicitly chosen by the user.
/// Directory descriptors prevent following symlinks during recursion.
enum LargeFileCleanup {
  struct Identity: Hashable, Sendable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modified: timespecValue
    let changed: timespecValue
    init(_ s: stat) {
      device = s.st_dev; inode = s.st_ino; size = s.st_size
      modified = .init(s.st_mtimespec); changed = .init(s.st_ctimespec)
    }
  }

  struct timespecValue: Hashable, Sendable {
    let seconds: Int
    let nanos: Int
    init(_ t: timespec) { seconds = t.tv_sec; nanos = t.tv_nsec }
  }

  struct File: Identifiable, Hashable, Sendable {
    let parts: [String]
    let identity: Identity
    let id: String
    init(parts: [String], identity: Identity) {
      self.parts = parts
      self.identity = identity
      id = parts.joined(separator: "/")
    }
    var name: String { parts.last ?? "" }
    var size: Int64 { identity.size }
    func url(in root: URL) -> URL {
      root.appending(path: id, directoryHint: .notDirectory)
    }
  }

  /// Allocated bytes of eligible files (st_blocks × 512), not a promise of
  /// reclaimable APFS space. Ancestor and descendant totals overlap.
  struct Folder: Identifiable, Hashable, Sendable {
    let parts: [String]
    let allocatedBytes: Int64
    let fileCount: Int
    let partial: Bool
    let id: String
    init(parts: [String], allocatedBytes: Int64, fileCount: Int, partial: Bool) {
      self.parts = parts
      self.allocatedBytes = allocatedBytes
      self.fileCount = fileCount
      self.partial = partial
      id = parts.joined(separator: "/")
    }
    var name: String { parts.last ?? "" }
    func url(in root: URL) -> URL {
      root.appending(path: id, directoryHint: .isDirectory)
    }
  }

  private struct FolderTotal {
    var bytes: Int64 = 0
    var files = 0
    var partial = false
    mutating func add(_ value: FolderTotal) {
      let (sum, overflow) = bytes.addingReportingOverflow(value.bytes)
      bytes = overflow ? Int64.max : sum
      files += value.files
      partial = partial || value.partial
    }
  }

  /// Keep the worst retained result at the root. A smaller candidate can be
  /// discarded in constant time, and replacing the root costs O(log limit).
  private struct Largest<Entry: Identifiable> where Entry.ID == String {
    let limit: Int
    let bytes: (Entry) -> Int64
    private var heap: [Entry] = []
    private(set) var largestOmitted: Int64?

    init(limit: Int, bytes: @escaping (Entry) -> Int64) {
      self.limit = max(0, limit)
      self.bytes = bytes
    }

    private func before(_ a: Entry, _ b: Entry) -> Bool {
      let left = bytes(a), right = bytes(b)
      return left != right ? left > right : a.id < b.id
    }

    var sorted: [Entry] { heap.sorted(by: before) }

    mutating func insert(_ entry: Entry) {
      if heap.count < limit {
        heap.append(entry)
        var child = heap.count - 1
        while child > 0 {
          let parent = (child - 1) / 2
          guard before(heap[parent], heap[child]) else { break }
          heap.swapAt(parent, child)
          child = parent
        }
        return
      }
      guard let worst = heap.first, before(entry, worst) else {
        largestOmitted = max(largestOmitted ?? 0, bytes(entry))
        return
      }
      largestOmitted = max(largestOmitted ?? 0, bytes(worst))
      heap[0] = entry
      var parent = 0
      while parent * 2 + 1 < heap.count {
        var child = parent * 2 + 1
        if child + 1 < heap.count, before(heap[child], heap[child + 1]) { child += 1 }
        guard before(heap[parent], heap[child]) else { break }
        heap.swapAt(parent, child)
        parent = child
      }
    }
  }

  struct Scan: Sendable {
    let root: URL
    let rootIdentity: Identity
    let files: [File]
    let folders: [Folder]
    let directFolders: [Folder]
    let allocatedBytes: Int64
    fileprivate let omittedFolder: Int64?
    fileprivate let omittedDirectFolder: Int64?
    fileprivate let omittedFile: Int64?
    let traversalPartial: Bool
    let inspected: Int
    var folderResultsLimited: Bool { omittedFolder != nil }
    var directFolderResultsLimited: Bool { omittedDirectFolder != nil }
    var fileResultsLimited: Bool { omittedFile != nil }
    var truncated: Bool { traversalPartial || fileResultsLimited }

    /// Use the filtered scan for the selection, confirmation and Trash operation.
    func selection(_ requested: Set<String>) -> (ids: Set<String>, bytes: Int64) {
      guard !requested.isEmpty else { return ([], 0) }
      var ids = Set<String>()
      var bytes: Int64 = 0
      for file in files where requested.contains(file.id) {
        ids.insert(file.id)
        let (sum, overflow) = bytes.addingReportingOverflow(file.size)
        bytes = overflow ? Int64.max : sum
      }
      return (ids, bytes)
    }

    /// Warnings must describe the filtered results. The last retained size
    /// can be much larger than every discarded entry.
    func filtered(minimumBytes: Int64, directOnly: Bool) -> Scan {
      func relevant(_ size: Int64?) -> Int64? {
        guard let size, size >= minimumBytes else { return nil }
        return size
      }
      func visible<T>(_ entries: [T], bytes: (T) -> Int64) -> [T] {
        guard let last = entries.last, bytes(last) < minimumBytes else { return entries }
        return Array(entries.prefix { bytes($0) >= minimumBytes })
      }
      let direct = visible(directFolders, bytes: \.allocatedBytes)
      return Scan(root: root, rootIdentity: rootIdentity,
                  files: visible(files, bytes: \.size),
                  folders: directOnly ? direct : visible(folders, bytes: \.allocatedBytes),
                  directFolders: direct, allocatedBytes: allocatedBytes,
                  omittedFolder: relevant(directOnly ? omittedDirectFolder : omittedFolder),
                  omittedDirectFolder: relevant(omittedDirectFolder), omittedFile: relevant(omittedFile),
                  traversalPartial: traversalPartial, inspected: inspected)
    }
  }

  struct SkippedFile: Identifiable, Sendable {
    let id: String
    let reason: String
    // Only offer Finder for paths that passed the identity checks.
    var revealURL: URL?
  }

  struct Outcome: Sendable {
    var moved = 0
    var skipped: [SkippedFile] = []
    var failed: Int { skipped.count }
  }

  enum Failure: LocalizedError {
    case unsafeFolder, unreadable
    var errorDescription: String? {
      switch self {
      case .unsafeFolder: "请选择个人目录或本地外接盘中的普通文件夹，不支持系统目录、隐藏目录、应用包或网络磁盘。"
      case .unreadable: "无法读取所选文件夹，请检查访问权限。"
      }
    }
  }

  private static let excluded = Set(["library", "applications", "system", "trash", "caches"])
  private static let packages = Set(["app", "bundle", "framework", "pkg", "plugin", "kext",
                                    "xcodeproj", "xcworkspace", "photoslibrary", "photolibrary",
                                    "imovielibrary", "logicx", "rtfd", "playground", "appex",
                                    "qlgenerator", "mdimporter", "systemextension", "xcassets"])
  private static func visible(_ name: String, _ s: stat) -> Bool {
    !name.hasPrefix(".") && (s.st_flags & UInt32(UF_HIDDEN)) == 0
  }
  private static func ordinaryDirectory(_ url: URL) -> Bool {
    !excluded.contains(url.lastPathComponent.lowercased())
      && !packages.contains(url.pathExtension.lowercased())
      && (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == false
  }
  private static func sameDirectory(_ s: stat, _ identity: Identity) -> Bool {
    s.st_dev == identity.device && s.st_ino == identity.inode
  }

  private static func rootDescriptor(_ root: URL, home: URL) throws -> (Int32, stat) {
    // Canonicalize only the user-selected root; never resolve any child symlink.
    let homePath = home.standardizedFileURL.resolvingSymlinksInPath().path
    let path = root.path
    let parts: [String]
    if path == homePath { parts = [] }
    else if path.hasPrefix(homePath + "/") {
      parts = String(path.dropFirst(homePath.count + 1)).split(separator: "/").map(String.init)
    } else if path.hasPrefix("/Volumes/") {
      let suffix = String(path.dropFirst("/Volumes/".count)).split(separator: "/").map(String.init)
      guard suffix.count >= 2 else { throw Failure.unsafeFolder }
      parts = suffix
    } else { throw Failure.unsafeFolder }
    guard parts.allSatisfy({ !$0.hasPrefix(".") && !excluded.contains($0.lowercased())
        && !packages.contains(URL(fileURLWithPath: $0).pathExtension.lowercased()) }),
      root.isFileURL, path == root.standardizedFileURL.resolvingSymlinksInPath().path,
      ordinaryDirectory(root)
      else { throw Failure.unsafeFolder }
    let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw Failure.unreadable }
    var info = stat()
    var filesystem = statfs()
    guard fstat(fd, &info) == 0,
          fstatfs(fd, &filesystem) == 0, (filesystem.f_flags & UInt32(MNT_LOCAL)) != 0,
          visible(root.lastPathComponent, info) else {
      close(fd); throw Failure.unsafeFolder
    }
    return (fd, info)
  }

  static func scan(_ root: URL, minimumBytes: Int64, maxEntries: Int = 50_000,
                   maxResults: Int = 200, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                   progress: ((Int) -> Void)? = nil) throws -> Scan {
    var selectedRoot = stat()
    guard root.isFileURL, lstat(root.path, &selectedRoot) == 0,
          (selectedRoot.st_mode & S_IFMT) == S_IFDIR else { throw Failure.unsafeFolder }
    let canonical = root.standardizedFileURL.resolvingSymlinksInPath()
    let (fd, rootStat) = try rootDescriptor(canonical, home: home)
    defer { close(fd) }
    guard sameDirectory(rootStat, Identity(selectedRoot)) else { throw Failure.unsafeFolder }
    let deadline = ContinuousClock.now + .seconds(15)
    var files = Largest<File>(limit: maxResults, bytes: \.size)
    var folders = Largest<Folder>(limit: maxResults, bytes: \.allocatedBytes)
    var directFolders = Largest<Folder>(limit: maxResults, bytes: \.allocatedBytes)
    var lastProgress = ContinuousClock.now
    progress?(0)
    var inspected = 0
    func walk(_ directory: Int32, _ directoryURL: URL, _ parts: [String]) throws -> FolderTotal {
      var total = FolderTotal()
      guard parts.count < 32 else { return FolderTotal(partial: true) }
      let copy = dup(directory)
      guard copy >= 0 else { return FolderTotal(partial: true) }
      guard let stream = fdopendir(copy) else { close(copy); return FolderTotal(partial: true) }
      defer { closedir(stream) }
      while true {
        try Task.checkCancellation()
        guard inspected < maxEntries, ContinuousClock.now < deadline else { total.partial = true; return total }
        errno = 0
        guard let entry = readdir(stream) else {
          if errno != 0 { total.partial = true }
          return total
        }
        let name = withUnsafePointer(to: &entry.pointee.d_name) {
          $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
            String(validatingUTF8: $0)
          }
        }
        guard let name, name != ".", name != ".." else { continue }
        inspected += 1
        if progress != nil, ContinuousClock.now - lastProgress >= .milliseconds(200) {
          progress?(inspected)
          lastProgress = ContinuousClock.now
        }
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
          total.partial = true; continue
        }
        guard visible(name, info), info.st_dev == rootStat.st_dev else { continue }
        let kind = info.st_mode & S_IFMT
        if kind == S_IFDIR {
          let childURL = directoryURL.appending(component: name, directoryHint: .isDirectory)
          guard ordinaryDirectory(childURL) else { continue }
          let child = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          guard child >= 0 else { total.partial = true; continue }
          defer { close(child) }
          var childStat = stat()
          guard fstat(child, &childStat) == 0, sameDirectory(childStat, Identity(info)) else {
            total.partial = true; continue
          }
          let childParts = parts + [name]
          let subtree = try walk(child, childURL, childParts)
          total.add(subtree)
          if subtree.bytes >= minimumBytes {
            let folder = Folder(parts: childParts, allocatedBytes: subtree.bytes,
                                fileCount: subtree.files, partial: subtree.partial)
            folders.insert(folder)
            if parts.isEmpty { directFolders.insert(folder) }
          }
        } else if kind == S_IFREG, info.st_nlink == 1 {
          let (allocated, overflow) = max(Int64(0), Int64(info.st_blocks)).multipliedReportingOverflow(by: 512)
          total.add(FolderTotal(bytes: overflow ? Int64.max : allocated, files: 1))
          guard info.st_size >= minimumBytes else { continue }
          files.insert(File(parts: parts + [name], identity: Identity(info)))
        }
      }
    }
    let total = try walk(fd, canonical, [])
    progress?(inspected)
    return Scan(root: canonical, rootIdentity: Identity(rootStat),
                files: files.sorted, folders: folders.sorted, directFolders: directFolders.sorted,
                allocatedBytes: total.bytes, omittedFolder: folders.largestOmitted,
                omittedDirectFolder: directFolders.largestOmitted, omittedFile: files.largestOmitted,
                traversalPartial: total.partial, inspected: inspected)
  }

  /// Reopen root and each parent without following links, then compare the
  /// original file identity immediately before the system Trash operation.
  static func moveToTrash(_ scan: Scan, selected: Set<String>,
                          home: URL = FileManager.default.homeDirectoryForCurrentUser,
                          move: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) })
    -> Outcome {
    var result = Outcome()
    for file in scan.files where selected.contains(file.id) {
      if Task.isCancelled {
        result.skipped.append(.init(id: file.id, reason: "操作已取消"))
        continue
      }
      do {
        let (rootFD, info) = try rootDescriptor(scan.root, home: home)
        defer { close(rootFD) }
        guard sameDirectory(info, scan.rootIdentity),
              file.parts.allSatisfy({ !$0.hasPrefix(".") && !$0.contains("/") && !$0.isEmpty }),
              let name = file.parts.last else { throw Failure.unsafeFolder }
        var descriptors: [Int32] = []
        defer { descriptors.forEach { close($0) } }
        var fd = rootFD
        var parentURL = scan.root
        for part in file.parts.dropLast() {
          let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          guard next >= 0 else { throw Failure.unsafeFolder }
          descriptors.append(next)
          fd = next
          parentURL.appendPathComponent(part)
          var parentStat = stat()
          guard fstat(fd, &parentStat) == 0, parentStat.st_dev == info.st_dev,
                visible(part, parentStat), ordinaryDirectory(parentURL)
          else { throw Failure.unsafeFolder }
        }
        var current = stat(), byPath = stat()
        let url = file.url(in: scan.root)
        guard fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              (current.st_mode & S_IFMT) == S_IFREG, current.st_nlink == 1,
              visible(name, current), Identity(current) == file.identity,
              url.standardizedFileURL.resolvingSymlinksInPath().path == url.path,
              lstat(url.path, &byPath) == 0, Identity(byPath) == file.identity
        else {
          result.skipped.append(.init(id: file.id, reason: "文件已变更或无法核实，请重新分析"))
          continue
        }
        do {
          try move(url)
          result.moved += 1
        } catch {
          result.skipped.append(.init(id: file.id, reason: error.localizedDescription, revealURL: url))
        }
      } catch {
        result.skipped.append(.init(id: file.id, reason: "所在文件夹已变更或无法访问，请检查路径和权限"))
      }
    }
    return result
  }
}
