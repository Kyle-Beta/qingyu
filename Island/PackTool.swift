import Darwin
import Foundation

enum PackTool {
  struct Output {
    let count: Int
    let size: Int64
    let exceedsPreviewLimit: Bool
  }

  private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }

  private struct Item {
    let path: String
    let name: String
    let info: stat
    var directory: Bool { info.st_mode & S_IFMT == S_IFDIR }
    var bytes: Int64 { directory ? 0 : info.st_size }

    func validate(_ fd: Int32) throws {
      var live = stat()
      guard fstat(fd, &live) == 0, live.st_dev == info.st_dev, live.st_ino == info.st_ino,
        live.st_mode & S_IFMT == info.st_mode & S_IFMT,
        live.st_size == info.st_size,
        live.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
        live.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec
      else { throw Failure("「\(name)」已改变，请重新压缩。") }
    }

    func children() throws -> [String] {
      let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
      guard fd >= 0 else { throw Failure("无法读取目录「\(name)」。") }
      guard let stream = fdopendir(fd) else {
        close(fd)
        throw Failure("无法打开目录「\(name)」。")
      }
      defer { closedir(stream) }
      try validate(fd)
      var names: [String] = []
      while true {
        try Task.checkCancellation()
        errno = 0
        guard let entry = readdir(stream) else {
          guard errno == 0 else { throw Failure("无法列出「\(name)」中的文件。") }
          break
        }
        let value = withUnsafeBytes(of: &entry.pointee.d_name) {
          String(validating: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        guard let value else { throw Failure("「\(name)」中有无法识别的文件名。") }
        if value != "." && value != ".." { names.append(value) }
      }
      try validate(fd)
      return names.sorted()
    }
  }

  private static func ignored(_ name: String) -> Bool {
    [
      ".DS_Store", "__MACOSX", ".Spotlight-V100", ".Trashes", ".fseventsd", "Thumbs.db",
      "desktop.ini",
    ].contains(name)
      || name.hasPrefix("._")
  }

  private static func rootName(_ original: String, directory: Bool, used: inout Set<String>)
    -> String
  {
    let ext = directory ? "" : (original as NSString).pathExtension
    let suffix = ext.isEmpty ? "" : "." + ext
    let stem = String(original.dropLast(suffix.count))
    var name = original
    var count = 1
    while !used.insert(name.lowercased()).inserted {
      count += 1
      name = "\(stem) (\(count))\(suffix)"
    }
    return name
  }

  // Foundation can shorten /private/var back to /var. Keep the true path for O_NOFOLLOW_ANY.
  private static func parentFolder(_ file: URL) throws -> URL {
    guard let resolved = realpath(file.deletingLastPathComponent().path, nil) else {
      throw Failure("无法读取「\(file.lastPathComponent)」所在的文件夹。")
    }
    defer { free(resolved) }
    return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
  }

  // Freeze the manifest before opening a staging file, including when the output is under a source.
  private static func scan(_ inputs: [URL], excludingJunk: Bool) throws -> [Item] {
    var paths = Set<String>()
    var roots: [URL] = []
    for url in inputs {
      guard url.isFileURL, url.path != "/", !url.lastPathComponent.isEmpty else {
        throw Failure("请添加本地文件或文件夹。")
      }
      let source = try parentFolder(url)
        .appendingPathComponent(url.lastPathComponent, isDirectory: false)
      if paths.insert(source.path).inserted { roots.append(source) }
    }
    var result: [Item] = []
    var used = Set<String>()
    for root in roots {
      var parent = root.deletingLastPathComponent()
      while parent.path != "/" && !paths.contains(parent.path) { parent.deleteLastPathComponent() }
      if paths.contains(parent.path) { continue }
      var stack = [(root.path, "", root.lastPathComponent)]
      while let (path, prefix, component) = stack.popLast() {
        try Task.checkCancellation()
        if excludingJunk && ignored(component) { continue }
        var info = stat()
        guard lstat(path, &info) == 0 else { throw Failure("无法读取「\(component)」。") }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR else {
          throw Failure("不支持符号链接或特殊文件「\(prefix + component)」，请移除后重试。")
        }
        let name =
          prefix.isEmpty
          ? rootName(component, directory: kind == S_IFDIR, used: &used) : prefix + component
        // Check the final path including any generated suffix and directory slash.
        let storedPath = kind == S_IFDIR ? name + "/" : name
        guard !component.isEmpty, !component.utf8.contains(92),
          (try? ArchiveTool.checkedPath(storedPath)) == name
        else { throw Failure("请先重命名不兼容的项目「\(component)」。") }
        let item = Item(path: path, name: name, info: info)
        result.append(item)
        if item.directory {
          for child in try item.children().reversed() {
            stack.append((path + "/" + child, name + "/", child))
          }
        }
      }
    }
    guard !result.isEmpty else { throw Failure("没有可压缩的文件，请检查选择和过滤设置。") }
    return result
  }

  static func pack(
    _ inputs: [URL], output: URL, format: String, level: Int,
    password: String?, excludeJunk: Bool, progress: @escaping (Double) -> Void
  ) async throws -> Output {
    try Task.checkCancellation()
    guard ["zip", "7z", "tar.gz"].contains(format), [1, 5, 9].contains(level)
    else { throw Failure("不支持此格式或压缩等级。") }
    if let password {
      guard format == "zip" else { throw Failure("仅 ZIP 支持加密。") }
      guard !password.isEmpty, !password.utf8.contains(0) else { throw Failure("请填写有效密码。") }
    }
    var existing = stat()
    guard output.isFileURL, lstat(output.path, &existing) == -1, errno == ENOENT else {
      throw Failure("目标文件已存在或路径无效，请更换名称。")
    }
    let items = try scan(inputs, excludingJunk: excludeJunk)
    if password != nil && !items.contains(where: { $0.bytes > 0 }) {
      throw Failure("只有目录或空文件，无法加密。")
    }
    let folder = try parentFolder(output)
    let parent = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard parent >= 0 else { throw Failure("无法打开导出文件夹。") }
    defer { close(parent) }
    let staged = ".island-\(UUID().uuidString).part"
    let fd = openat(parent, staged, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw Failure("无法写入导出文件夹。") }
    var published = false
    defer {
      close(fd)
      if !published { unlinkat(parent, staged, 0) }
    }

    // Use only a thread-local UTF-8 locale during synchronous libarchive calls.
    guard let locale = newlocale(LC_CTYPE_MASK, "UTF-8", nil) else { throw Failure("无法设置文件名编码。") }
    let previous = uselocale(locale)
    defer {
      uselocale(previous)
      freelocale(locale)
    }
    let api = try Library()
    guard let archive = api.create() else { throw Failure("无法分配压缩器。") }
    defer { _ = api.free(archive) }
    func check(_ result: Int32) throws {
      guard result == 0 else {
        let reason = api.error(archive).map { String(cString: $0) } ?? "请检查文件与剩余磁盘空间。"
        throw Failure("压缩失败，\(reason)")
      }
    }
    switch format {
    case "zip":
      try check(api.zip(archive))
      try check(
        api.options(
          archive, "zip:compression=deflate,zip:compression-level=\(level),zip:hdrcharset=UTF-8"))
      if let password {
        guard api.options(archive, "zip:encryption=aes256") == 0,
          api.passphrase(archive, password) == 0
        else { throw Failure("本机不支持 ZIP AES-256 加密，已停止。") }
      }
    case "7z":
      try check(api.sevenZip(archive))
      try check(api.options(archive, "7zip:compression=lzma2,7zip:compression-level=\(level)"))
    default:
      try check(api.tar(archive))
      try check(api.gzip(archive))
      try check(api.options(archive, "gzip:compression-level=\(level),pax:hdrcharset=UTF-8"))
    }
    try check(api.openFD(archive, fd))
    var completed = false
    defer { if !completed { _ = api.fail(archive) } }
    let total = items.reduce(0.0) { $0 + Double(max(1, $1.bytes)) }
    var done = 0.0
    var last = -1.0
    var count = 0
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: 256 * 1024, alignment: 16)
    defer { buffer.deallocate() }
    func advance(_ n: Int) {
      done += Double(n)
      let value = 0.95 * done / total
      if value - last > 0.002 {
        progress(value)
        last = value
      }
    }
    for item in items {
      try Task.checkCancellation()
      guard let entry = api.entry() else { throw Failure("无法添加「\(item.name)」。") }
      defer { api.freeEntry(entry) }
      api.path(entry, item.name)
      api.mode(entry, UInt16(item.info.st_mode) & 0o170777)
      api.size(entry, item.bytes)
      api.mtime(entry, item.info.st_mtimespec.tv_sec, item.info.st_mtimespec.tv_nsec)
      try check(api.header(archive, entry))
      if !item.directory {
        let file = open(item.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { throw Failure("无法打开「\(item.name)」。") }
        defer { close(file) }
        try item.validate(file)
        var remaining = item.bytes
        while remaining > 0 {
          try Task.checkCancellation()
          let n = read(file, buffer, Int(min(remaining, 256 * 1024)))
          if n < 0 && errno == EINTR { continue }
          guard n > 0 else { throw Failure("无法完整读取「\(item.name)」。") }
          guard api.write(archive, buffer, n) == n else { throw Failure("写入失败，请检查磁盘空间。") }
          remaining -= Int64(n)
          advance(n)
        }
        try item.validate(file)
        count += 1
      }
      try check(api.finish(archive))
      if item.bytes == 0 { advance(1) }
    }
    try Task.checkCancellation()
    try check(api.close(archive))
    completed = true
    var written = stat()
    guard fsync(fd) == 0, fstat(fd, &written) == 0 else {
      throw Failure("压缩包未完整写入，请检查磁盘空间。")
    }
    var remaining = ArchiveTool.expansionBudget(compressed: written.st_size)
    let limited = items.count > ArchiveTool.maxEntries || items.contains { item in
      remaining -= item.bytes
      return remaining < 0
    }
    try Task.checkCancellation()
    guard renameatx_np(parent, staged, parent, output.lastPathComponent, UInt32(RENAME_EXCL)) == 0
    else { throw Failure("无法保存压缩包，请检查文件名是否已存在。") }
    published = true
    progress(1)
    return Output(count: count, size: written.st_size, exceedsPreviewLimit: limited)
  }

  // The macOS SDK exports this system library but does not ship the C headers.
  private final class Library {
    typealias Handle = OpaquePointer
    typealias New = @convention(c) () -> Handle?
    typealias Call = @convention(c) (Handle) -> Int32
    typealias StringCall = @convention(c) (Handle, UnsafePointer<CChar>) -> Int32
    private let library: UnsafeMutableRawPointer
    let create, entry: New
    let zip, sevenZip, tar, gzip, finish, close, free, fail: Call
    let options, passphrase: StringCall
    let error: @convention(c) (Handle) -> UnsafePointer<CChar>?
    let openFD: @convention(c) (Handle, Int32) -> Int32
    let freeEntry: @convention(c) (Handle) -> Void
    let path: @convention(c) (Handle, UnsafePointer<CChar>) -> Void
    let mode: @convention(c) (Handle, UInt16) -> Void
    let size: @convention(c) (Handle, Int64) -> Void
    let mtime: @convention(c) (Handle, Int, Int) -> Void
    let header: @convention(c) (Handle, Handle) -> Int32
    let write: @convention(c) (Handle, UnsafeRawPointer, Int) -> Int

    init() throws {
      guard let lib = dlopen("/usr/lib/libarchive.2.dylib", RTLD_NOW | RTLD_LOCAL) else {
        throw Failure("本机无法加载系统压缩库。")
      }
      var loaded = false
      defer { if !loaded { dlclose(lib) } }
      func load<T>(_ symbol: String) throws -> T {
        guard let pointer = dlsym(lib, "archive_" + symbol) else { throw Failure("本机缺少所需的压缩功能。") }
        return unsafeBitCast(pointer, to: T.self)
      }
      library = lib
      create = try load("write_new")
      entry = try load("entry_new")
      zip = try load("write_set_format_zip")
      sevenZip = try load("write_set_format_7zip")
      tar = try load("write_set_format_pax_restricted")
      gzip = try load("write_add_filter_gzip")
      finish = try load("write_finish_entry")
      close = try load("write_close")
      free = try load("write_free")
      fail = try load("write_fail")
      options = try load("write_set_options")
      passphrase = try load("write_set_passphrase")
      error = try load("error_string")
      openFD = try load("write_open_fd")
      freeEntry = try load("entry_free")
      path = try load("entry_set_pathname_utf8")
      mode = try load("entry_set_mode")
      size = try load("entry_set_size")
      mtime = try load("entry_set_mtime")
      header = try load("write_header")
      write = try load("write_data")
      loaded = true
    }
    deinit { dlclose(library) }
  }
}
