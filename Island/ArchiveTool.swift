import Darwin
import Foundation
import xlocale

enum ArchiveTool {
  // Compare against the opened descriptor on both passes, before giving a
  // reader the password that was entered for a particular shelf archive.
  struct Source: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    private let size: off_t
    private let seconds: time_t
    private let nanos: Int

    init?(_ url: URL) {
      var info = stat()
      guard url.isFileURL, lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
      self.init(info)
    }

    fileprivate init(_ info: stat) {
      device = info.st_dev
      inode = info.st_ino
      size = info.st_size
      seconds = info.st_mtimespec.tv_sec
      nanos = info.st_mtimespec.tv_nsec
    }
  }

  struct SourceChanged: LocalizedError {
    var errorDescription: String? { "压缩包已变化或不可用，请重新添加文件并输入密码。" }
  }

  struct Member: Identifiable, Sendable, Equatable {
    let id: Int
    let path: String
    let size: Int64
    let isDirectory: Bool
  }

  private struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
  }

  // macOS ships libarchive but no Swift module. Bind only its public reader APIs.
  // Never use archive_read_extract: paths and file creation stay under our control.
  private struct API {
    typealias P = OpaquePointer
    typealias Operation = @convention(c) (P) -> Int32
    typealias Name = @convention(c) (P) -> UnsafePointer<CChar>?
    let new: @convention(c) () -> P?
    let release: Operation
    let support: [Operation]
    let openFD: @convention(c) (P, Int32, Int) -> Int32
    let addPassword: @convention(c) (P, UnsafePointer<CChar>) -> Int32
    let next: @convention(c) (P, UnsafeMutablePointer<P?>) -> Int32
    let skip: Operation
    let read: @convention(c) (P, UnsafeMutableRawPointer, Int) -> Int
    let error: Name
    let pathname: Name
    let symlink: Name
    let hardlink: Name
    let filetype: @convention(c) (P) -> mode_t
    let size: @convention(c) (P) -> Int64
    let encrypted: Operation

    init() throws {
      let problem = Failure("系统解压组件不可用。")
      guard let handle = dlopen("/usr/lib/libarchive.2.dylib", RTLD_LOCAL | RTLD_LAZY) else {
        throw problem
      }
      func bind<T>(_ name: String) throws -> T {
        guard let p = dlsym(handle, "archive_" + name) else { throw problem }
        return unsafeBitCast(p, to: T.self)
      }
      new = try bind("read_new")
      release = try bind("read_free")
      support = try [
        "format_zip", "format_7zip", "format_tar", "format_rar", "format_rar5",
        "filter_gzip", "filter_bzip2", "filter_xz",
      ].map { try bind("read_support_" + $0) }
      openFD = try bind("read_open_fd")
      addPassword = try bind("read_add_passphrase")
      next = try bind("read_next_header")
      skip = try bind("read_data_skip")
      read = try bind("read_data")
      error = try bind("error_string")
      pathname = try bind("entry_pathname_utf8")
      symlink = try bind("entry_symlink")
      hardlink = try bind("entry_hardlink")
      filetype = try bind("entry_filetype")
      size = try bind("entry_size")
      encrypted = try bind("entry_is_encrypted")
    }

    func failure(_ reader: P) -> Failure {
      let info = error(reader).map { String(cString: $0).lowercased() } ?? ""
      if ["encrypted", "encryption", "passphrase", "password", "decrypt"].contains(
        where: info.contains)
      {
        return Failure("请检查密码。部分加密格式（如加密 7z、RAR）系统暂不支持。")
      }
      if info.contains("charset") || info.contains("convert") {
        return Failure("文件名编码无法识别，请换用 UTF-8 压缩包。")
      }
      return Failure("解压失败，压缩包可能已损坏或格式不受支持。")
    }
  }

  private static let library = Result { try API() }
  private static let limitFailure = Failure("压缩包超出限制。最多 2 万项、展开后 16 GiB，大包膨胀率不超过 250 倍。")
  private static let unsafeName = Failure("压缩包含有不安全的路径、链接或特殊文件，已停止操作。")
  private static let changed = Failure("压缩包有变化，请重新预览。")

  // The writer uses the same bounds to warn about an otherwise valid archive
  // that this application cannot preview or extract.
  static let maxEntries = 20_000
  static func expansionBudget(compressed: Int64) -> Int64 {
    let maximum: Int64 = 16 << 30
    return min(maximum, max(256 << 20, min(maximum, compressed) * 250))
  }

  static func list(_ input: URL, password: String?, source: Source? = nil) async throws -> [Member] {
    try scan(input, password: password, source: source)
  }

  // No suspension while the reader is active. This preserves the calling thread's locale.
  private static func scan(
    _ input: URL, password: String?, source: Source?,
    visit: ((Member, API, API.P, Bool) throws -> Void)? = nil
  ) throws -> [Member] {
    try Task.checkCancellation()
    guard input.isFileURL else { throw Failure("请选择本地压缩包。") }
    let fd = open(input.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw Failure("无法打开压缩包，请检查读取权限。") }
    defer { close(fd) }
    var attributes = stat()
    guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG else {
      throw unsafeName
    }
    if let source, source != Source(attributes) { throw SourceChanged() }
    let budget = expansionBudget(compressed: attributes.st_size)
    guard let locale = newlocale(LC_CTYPE_MASK, "UTF-8", nil) else {
      throw Failure("无法读取 UTF-8 文件名。")
    }
    let old = uselocale(locale)
    defer {
      uselocale(old)
      freelocale(locale)
    }
    let api = try library.get()
    guard let reader = api.new() else { throw Failure("无法创建解压任务。") }
    defer { _ = api.release(reader) }
    for enable in api.support {
      guard enable(reader) == 0 else { throw api.failure(reader) }
    }
    if let password, !password.isEmpty {
      guard !password.utf8.contains(0), api.addPassword(reader, password) == 0 else {
        throw Failure("无法使用这个密码。")
      }
    }
    guard api.openFD(reader, fd, 64 * 1024) == 0 else { throw api.failure(reader) }

    var result = [Member]()
    var total: Int64 = 0
    var count = 0
    var seen = Set<String>()
    while true {
      try Task.checkCancellation()
      var raw: API.P?
      let status = api.next(reader, &raw)
      if status == 1 { break }  // ARCHIVE_EOF
      guard status == 0, let entry = raw else { throw api.failure(reader) }
      count += 1
      let bytes = api.size(entry)
      guard count <= maxEntries, bytes >= 0, bytes <= budget - total else { throw limitFailure }
      total += bytes
      let kind = api.filetype(entry)
      let isDirectory = kind == S_IFDIR
      guard kind == S_IFREG || isDirectory, api.symlink(entry) == nil,
        api.hardlink(entry) == nil, !isDirectory || bytes == 0,
        let name = api.pathname(entry), let rawName = String(validatingUTF8: name)
      else { throw unsafeName }
      let path = try checkedPath(rawName)
      if !path.isEmpty {
        guard seen.insert(path.lowercased()).inserted else {
          throw Failure("压缩包有重名路径，为避免覆盖已停止。")
        }
        let member = Member(id: result.count, path: path, size: bytes, isDirectory: isDirectory)
        result.append(member)
        try visit?(member, api, reader, api.encrypted(entry) != 0)
      } else if !isDirectory {
        throw unsafeName
      }
      guard api.skip(reader) >= 0 else { throw api.failure(reader) }
    }
    return result
  }

  static func checkedPath(_ name: String) throws -> String {
    let path = name.replacingOccurrences(of: "\\", with: "/")
    guard path.utf8.count <= 1000, path.utf8.first != 47, !path.utf8.contains(58),
      path.rangeOfCharacter(from: .controlCharacters) == nil
    else { throw unsafeName }
    let parts = components(path).filter { $0 != "." }
    guard parts.count <= 64, !parts.contains(where: { $0 == ".." || $0.utf8.count > 255 }) else {
      throw unsafeName
    }
    return parts.joined(separator: "/")
  }

  // POSIX resolves separators bytewise, even when a combining Unicode mark follows "/".
  private static func components(_ path: String) -> [String] {
    path.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
  }

  static func extract(
    _ input: URL, into directory: URL, selected: Set<Int>?, password: String?,
    expected: [Member]? = nil, source: Source? = nil,
    progress: @escaping (Double) -> Void
  ) async throws -> Int {
    let index = try scan(input, password: password, source: source)
    if let expected, expected != index { throw changed }
    guard !index.isEmpty else { throw Failure("压缩包里没有文件。") }
    if let selected {
      guard !selected.isEmpty else { throw Failure("请选择要提取的文件。") }
      guard selected.allSatisfy(index.indices.contains) else { throw changed }
    }
    let selectedDirs = Set(
      index.filter { $0.isDirectory && selected?.contains($0.id) == true }.map(\.path))
    let wanted = Set(
      index.compactMap { member -> Int? in
        guard let selected, !selected.contains(member.id) else { return member.id }
        guard !selectedDirs.isEmpty else { return nil }
        var path = components(member.path)
        while path.count > 1 {
          path.removeLast()
          if selectedDirs.contains(path.joined(separator: "/")) { return member.id }
        }
        return nil
      })
    let bytes = wanted.reduce(Int64(0)) { $0 + index[$1].size }
    guard directory.isFileURL,
      try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty
    else {
      throw Failure("解压需要一个空文件夹。")
    }
    let root = open(directory.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
    guard root >= 0 else { throw Failure("无法打开目标目录。") }
    defer { close(root) }
    var fs = statfs()
    if fstatfs(root, &fs) == 0, bytes > 0, UInt64(bytes) / UInt64(max(1, fs.f_bsize)) >= fs.f_bavail
    {
      throw Failure("磁盘可用空间不足。")
    }
    let hidden = ".extract-" + UUID().uuidString
    guard mkdirat(root, hidden, 0o700) == 0 else { throw Failure("无法创建解压目录。") }
    defer { try? FileManager.default.removeItem(at: directory.appendingPathComponent(hidden)) }
    let stage = openat(root, hidden, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
    guard stage >= 0 else { throw unsafeName }
    defer { close(stage) }
    let quarantine = quarantineData(input)
    var top = Set<String>()
    var folders = 0
    var done: Int64 = 0
    var reported = 0.0
    var files = 0
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: 256 << 10, alignment: 16)
    defer { buffer.deallocate() }
    progress(0.05)
    let second = try scan(input, password: password, source: source) { member, api, reader, encrypted in
      guard index.indices.contains(member.id), index[member.id] == member else { throw changed }
      guard wanted.contains(member.id) else { return }
      let parts = components(member.path)
      top.insert(parts[0])
      var parent = dup(stage)
      guard parent >= 0 else { throw Failure("无法打开目标目录。") }
      defer { close(parent) }
      for name in parts.prefix(member.isDirectory ? parts.count : parts.count - 1) {
        if mkdirat(parent, name, 0o700) == 0 {
          folders += 1
          guard folders <= 20_000 else { throw limitFailure }
        } else if errno != EEXIST {
          throw Failure("无法创建子目录。")
        }
        let next = openat(parent, name, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard next >= 0 else { throw unsafeName }
        close(parent)
        parent = next
      }
      guard !member.isDirectory else { return }
      if encrypted && (password?.isEmpty ?? true) { throw Failure("请输入解压密码。") }
      let file = openat(
        parent, parts[parts.count - 1], O_WRONLY | O_EXCL | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
      guard file >= 0 else { throw Failure("目标文件重名或不可写，已停止解压。") }
      defer { close(file) }
      if let quarantine {
        try quarantine.withUnsafeBytes { data in
          guard fsetxattr(file, "com.apple.quarantine", data.baseAddress, data.count, 0, 0) == 0
          else { throw Failure("无法保留下载文件的隔离标记。") }
        }
      }
      var remaining = member.size
      while true {
        try Task.checkCancellation()
        let got = api.read(reader, buffer, 256 << 10)
        if got == 0 { break }
        if got < 0 {
          if encrypted { throw Failure("密码错误、压缩包损坏或加密方式不受支持。") }
          throw api.failure(reader)
        }
        guard got <= remaining else { throw limitFailure }
        var offset = 0
        while offset < got {
          let n = write(file, buffer.advanced(by: offset), got - offset)
          if n == -1, errno == EINTR { continue }
          guard n > 0 else { throw Failure("写入失败，请检查磁盘可用空间。") }
          offset += n
        }
        remaining -= Int64(got)
        done += Int64(got)
        let fraction = Double(done) / Double(max(1, bytes))
        if fraction - reported >= 0.005 {
          reported = fraction
          progress(0.05 + 0.92 * fraction)
        }
      }
      guard remaining == 0 else { throw Failure("压缩包不完整。") }
      files += 1
    }
    try Task.checkCancellation()
    guard second == index else { throw changed }
    var published = [String]()
    for name in top {
      guard renameatx_np(stage, name, root, name, UInt32(RENAME_EXCL)) == 0 else {
        for item in published { _ = renameatx_np(root, item, stage, item, UInt32(RENAME_EXCL)) }
        throw Failure("无法保存结果，目标位置可能出现了同名文件。")
      }
      published.append(name)
    }
    progress(1)
    return files
  }

  private static func quarantineData(_ url: URL) -> Data? {
    var bytes = [UInt8](repeating: 0, count: 4096)
    let n = getxattr(url.path, "com.apple.quarantine", &bytes, bytes.count, 0, XATTR_NOFOLLOW)
    return n > 0 ? Data(bytes.prefix(n)) : nil
  }
}
