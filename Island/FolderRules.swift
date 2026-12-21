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
  let fd: Int32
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

  /// Revalidate the preview and refuse to replace an existing item, including on undo.
  func apply(_ moves: [Move], undo: Bool, protected: Set<String>) -> [Move] {
    moves.filter { move in
      let path = url.appendingPathComponent(undo ? move.target : move.name).standardizedFileURL.path
      guard !protected.contains(path), current, move.stamp.size > 0 else { return false }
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
      return Stamp(from, move.name) == move.stamp
        && renameatx_np(from, move.name, to, move.name, UInt32(RENAME_EXCL)) == 0
    }
  }
}
