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
    var id: String { parts.joined(separator: "/") }
    var name: String { parts.last ?? "" }
    var size: Int64 { identity.size }
    func url(in root: URL) -> URL {
      parts.reduce(root) { $0.appendingPathComponent($1) }
    }
  }

  /// Allocated bytes of eligible files (st_blocks × 512), not a promise of
  /// reclaimable APFS space. Ancestor and descendant totals overlap.
  struct Folder: Identifiable, Hashable, Sendable {
    let parts: [String]
    let allocatedBytes: Int64
    let fileCount: Int
    let partial: Bool
    var id: String { parts.joined(separator: "/") }
    var name: String { parts.last ?? "" }
    func url(in root: URL) -> URL {
      parts.reduce(root) { $0.appendingPathComponent($1) }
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

  struct Scan: Sendable {
    let root: URL
    let rootIdentity: Identity
    let files: [File]
    let folders: [Folder]
    let directFolders: [Folder]
    let allocatedBytes: Int64
    let folderResultsLimited: Bool
    let directFolderResultsLimited: Bool
    let fileResultsLimited: Bool
    let traversalPartial: Bool
    let inspected: Int
    let truncated: Bool

    /// The scan keeps the largest entries at the lowest supported threshold.
    /// Raising the threshold only filters the retained results, without I/O.
    func filtered(minimumBytes: Int64, directOnly: Bool) -> Scan {
      let source = directOnly ? directFolders : folders
      let capped = directOnly ? directFolderResultsLimited : folderResultsLimited
      let folderLimit = capped && (source.last?.allocatedBytes ?? Int64.max) >= minimumBytes
      let fileLimit = fileResultsLimited && (files.last?.size ?? Int64.max) >= minimumBytes
      return Scan(root: root, rootIdentity: rootIdentity,
                  files: files.filter { $0.size >= minimumBytes },
                  folders: source.filter { $0.allocatedBytes >= minimumBytes },
                  directFolders: directFolders.filter { $0.allocatedBytes >= minimumBytes },
                  allocatedBytes: allocatedBytes, folderResultsLimited: folderLimit,
                  directFolderResultsLimited: directFolderResultsLimited && (directFolders.last?.allocatedBytes ?? Int64.max) >= minimumBytes,
                  fileResultsLimited: fileLimit, traversalPartial: traversalPartial,
                  inspected: inspected, truncated: traversalPartial || fileLimit)
    }
  }

  struct Outcome: Sendable {
    let moved: Int
    let failed: Int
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
    var files: [File] = []
    var folders: [Folder] = []
    var foldersLimited = false
    var directFolders: [Folder] = []
    var directFoldersLimited = false
    var filesLimited = false
    var lastProgress = ContinuousClock.now
    progress?(0)
    func addFolder(_ folder: Folder, to list: inout [Folder], limited: inout Bool) {
      if list.count < maxResults { list.append(folder) }
      else {
        limited = true
        if let smallest = list.indices.min(by: {
          list[$0].allocatedBytes != list[$1].allocatedBytes
            ? list[$0].allocatedBytes < list[$1].allocatedBytes
            : list[$0].id > list[$1].id
        }), list[smallest].allocatedBytes < folder.allocatedBytes
          || (list[smallest].allocatedBytes == folder.allocatedBytes && list[smallest].id > folder.id) {
          list[smallest] = folder
        }
      }
    }
    var inspected = 0
    var limited = false
    func walk(_ directory: Int32, _ parts: [String]) throws -> FolderTotal {
      var total = FolderTotal()
      guard parts.count < 32 else { limited = true; return FolderTotal(partial: true) }
      let copy = dup(directory)
      guard copy >= 0 else { limited = true; return FolderTotal(partial: true) }
      guard let stream = fdopendir(copy) else { close(copy); limited = true; return FolderTotal(partial: true) }
      defer { closedir(stream) }
      while true {
        try Task.checkCancellation()
        guard inspected < maxEntries, ContinuousClock.now < deadline else { limited = true; total.partial = true; return total }
        errno = 0
        guard let entry = readdir(stream) else {
          if errno != 0 { limited = true; total.partial = true }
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
          limited = true; total.partial = true; continue
        }
        guard visible(name, info), info.st_dev == rootStat.st_dev else { continue }
        let childParts = parts + [name]
        let kind = info.st_mode & S_IFMT
        if kind == S_IFDIR {
          let childURL = childParts.reduce(canonical) { $0.appendingPathComponent($1) }
          guard ordinaryDirectory(childURL) else { continue }
          let child = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          guard child >= 0 else { limited = true; total.partial = true; continue }
          defer { close(child) }
          var childStat = stat()
          guard fstat(child, &childStat) == 0, sameDirectory(childStat, Identity(info)) else {
            limited = true; total.partial = true; continue
          }
          let subtree = try walk(child, childParts)
          total.add(subtree)
          if subtree.bytes >= minimumBytes {
            let folder = Folder(parts: childParts, allocatedBytes: subtree.bytes,
                                fileCount: subtree.files, partial: subtree.partial)
            addFolder(folder, to: &folders, limited: &foldersLimited)
            if childParts.count == 1 {
              addFolder(folder, to: &directFolders, limited: &directFoldersLimited)
            }
          }
        } else if kind == S_IFREG, info.st_nlink == 1 {
          let (allocated, overflow) = max(Int64(0), Int64(info.st_blocks)).multipliedReportingOverflow(by: 512)
          total.add(FolderTotal(bytes: overflow ? Int64.max : allocated, files: 1))
          guard info.st_size >= minimumBytes else { continue }
          let file = File(parts: childParts, identity: Identity(info))
          if files.count < maxResults { files.append(file) }
          else {
            filesLimited = true
            if let smallest = files.indices.min(by: {
              files[$0].size != files[$1].size ? files[$0].size < files[$1].size : files[$0].id > files[$1].id
            }), files[smallest].size < file.size
              || (files[smallest].size == file.size && files[smallest].id > file.id) { files[smallest] = file }
          }
        }
      }
    }
    let total = try walk(fd, [])
    progress?(inspected)
    return Scan(root: canonical, rootIdentity: Identity(rootStat),
                files: files.sorted { $0.size != $1.size ? $0.size > $1.size : $0.id < $1.id },
                folders: folders.sorted {
                  $0.allocatedBytes != $1.allocatedBytes ? $0.allocatedBytes > $1.allocatedBytes : $0.id < $1.id
                },
                directFolders: directFolders.sorted {
                  $0.allocatedBytes != $1.allocatedBytes ? $0.allocatedBytes > $1.allocatedBytes : $0.id < $1.id
                },
                allocatedBytes: total.bytes, folderResultsLimited: foldersLimited,
                directFolderResultsLimited: directFoldersLimited, fileResultsLimited: filesLimited,
                traversalPartial: total.partial, inspected: inspected, truncated: limited || filesLimited)
  }

  /// Reopen root and each parent without following links, then compare the
  /// original file identity immediately before the system Trash operation.
  static func moveToTrash(_ scan: Scan, selected: Set<String>,
                          home: URL = FileManager.default.homeDirectoryForCurrentUser,
                          move: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) })
    -> Outcome {
    var moved = 0, failed = 0
    for file in scan.files where selected.contains(file.id) {
      if Task.isCancelled { failed += 1; continue }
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
        else { throw Failure.unsafeFolder }
        try move(url)
        moved += 1
      } catch { failed += 1 }
    }
    return Outcome(moved: moved, failed: failed)
  }
}
