import CryptoKit
import Darwin
import Foundation

enum FileTools {
  private struct Failure: LocalizedError {
    let message: String
    init(_ text: String) { message = text }
    var errorDescription: String? { message }
  }

  private static let keys: Set<URLResourceKey> = [
    .isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey,
  ]
  private static func size(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  /// Normalize parent aliases, but never silently follow a symbolic link supplied as a root.
  private static func roots(_ inputs: [URL]) throws -> [URL] {
    guard !inputs.isEmpty, inputs.allSatisfy({ $0.isFileURL }) else {
      throw Failure("请先添加本地文件或文件夹。")
    }
    var seen = Set<String>()
    var files: [URL] = []
    for url in inputs {
      try Task.checkCancellation()
      let info = try url.resourceValues(forKeys: keys)
      guard info.isSymbolicLink != true, info.isDirectory == true || info.isRegularFile == true
      else {
        throw Failure("请移除符号链接或特殊文件「\(url.lastPathComponent)」。")
      }
      let resolved = url.resolvingSymlinksInPath().standardizedFileURL
      if seen.insert(resolved.path).inserted { files.append(resolved) }
    }
    // A drop may include both a directory and one of its children.
    return files.filter { file in
      var parent = file
      while parent.path != "/" {
        parent.deleteLastPathComponent()
        if seen.contains(parent.path) { return false }
      }
      return true
    }
  }

  static func run(
    _ mode: String, inputs: [URL], output: URL,
    progress: @escaping (Double) -> Void
  ) async throws -> String {
    try Task.checkCancellation()
    let fm = FileManager()
    guard output.isFileURL, !fm.fileExists(atPath: output.path) else {
      throw Failure("目标文件已存在或路径无效，请换个文件名。")
    }
    let sources = try roots(inputs)
    if mode == "zip" {
      try await archive(sources, output: output, fm: fm, progress: progress)
      progress(1)
      return "已打包 \(sources.count) 项"
    }
    guard mode == "stats" || mode == "duplicates" else { throw Failure("未知文件操作。") }
    let duplicates = mode == "duplicates"
    var scan = Scan(fm: fm)
    for (index, source) in sources.enumerated() {
      try scan.collect(source)
      progress((duplicates ? 0.25 : 0.9) * Double(index + 1) / Double(sources.count))
    }
    let (summary, lines) = try duplicates ? scan.duplicateReport(progress) : scan.sizeReport()
    let note = scan.skipped > 0 ? " · 跳过 \(scan.skipped) 项" : ""
    let text =
      ([
        duplicates ? "重复文件报告" : "大小统计报告",
        Date().formatted(date: .numeric, time: .shortened),
        summary + note,
        "包含隐藏文件。跳过符号链接、特殊文件及无法读取的项目。",
        "按文件路径和逻辑字节数统计，硬链接及磁盘克隆可能共享空间。",
        "",
        "扫描范围",
      ] + scan.scope + [""] + lines).joined(separator: "\n")
    try Task.checkCancellation()
    try Data((text + "\n").utf8).write(to: output, options: .withoutOverwriting)
    progress(1)
    return summary + note
  }

  private struct FileEntry {
    let url: URL
    let bytes: Int64

    /// Read in bounded chunks, rechecking the opened file before and after hashing.
    func hash() throws -> SHA256.Digest {
      let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
      guard fd >= 0 else { throw Failure("无法读取文件。") }
      let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      defer { try? file.close() }
      var before = stat()
      var after = stat()
      guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
        before.st_size == bytes
      else { throw Failure("文件已改变。") }
      var hasher = SHA256()
      var count: Int64 = 0
      while let data = try autoreleasepool(invoking: { try file.read(upToCount: 1_048_576) }),
        !data.isEmpty
      {
        try Task.checkCancellation()
        hasher.update(data: data)
        count += Int64(data.count)
        if count > bytes { throw Failure("文件已改变。") }
      }
      guard count == bytes, fstat(fd, &after) == 0,
        before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
        before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
      else {
        throw Failure("文件已改变。")
      }
      return hasher.finalize()
    }
  }

  private struct Scan {
    let fm: FileManager
    var files = [FileEntry]()
    var total: Int64 = 0
    var skipped = 0
    var scope = [String]()

    mutating func collect(_ root: URL) throws {
      let start = total
      let count = files.count
      let info = try root.resourceValues(forKeys: FileTools.keys)
      if info.isDirectory == true && info.isSymbolicLink != true {
        var failures = 0
        guard
          let walker = fm.enumerator(
            at: root, includingPropertiesForKeys: Array(FileTools.keys),
            options: [],
            errorHandler: { _, _ in
              failures += 1
              return true
            }
          )
        else { throw Failure("无法打开「\(root.lastPathComponent)」。") }
        for case let url as URL in walker {
          try Task.checkCancellation()
          guard let props = try? url.resourceValues(forKeys: FileTools.keys),
            props.isSymbolicLink != true
          else {
            walker.skipDescendants()
            skipped += 1
            continue
          }
          if props.isDirectory != true { record(url, props) }
        }
        skipped += failures
      } else {
        record(root, info)
      }
      scope.append(
        "\(FileTools.size(total - start))  ·  \(files.count - count) 个文件  ·  \(root.path)")
    }

    mutating func record(_ url: URL, _ props: URLResourceValues) {
      guard props.isRegularFile == true, props.isSymbolicLink != true,
        let bytes = props.fileSize
      else {
        skipped += 1
        return
      }
      total += Int64(bytes)
      files.append(FileEntry(url: url, bytes: Int64(bytes)))
    }

    func sizeReport() -> (String, [String]) {
      let summary = "\(files.count) 个文件 · \(FileTools.size(total))"
      var byType = [String: Int64]()
      for file in files {
        let ext = file.url.pathExtension.lowercased()
        byType[ext.isEmpty ? "无扩展名" : "." + ext, default: 0] += file.bytes
      }
      var lines = ["共 \(total) 字节", "", "按扩展名统计"]
      for (ext, bytes) in byType.sorted(by: { $0.value > $1.value }) {
        lines.append("\(FileTools.size(bytes))  ·  \(ext)")
      }
      lines += ["", "最大的 \(min(files.count, 30)) 个文件"]
      for file in files.sorted(by: { $0.bytes > $1.bytes }).prefix(30) {
        lines.append("\(FileTools.size(file.bytes))  ·  \(file.url.path)")
      }
      return (summary, lines)
    }

    mutating func duplicateReport(_ progress: (Double) -> Void) throws -> (String, [String]) {
      let candidates = Dictionary(grouping: files, by: \.bytes).values.filter { $0.count > 1 }
      let count = candidates.reduce(0) { $0 + $1.count }
      var lines = ["按大小和 SHA-256 内容摘要分组。仅供核对，未删除任何文件。"]
      var groups = 0
      var checked = 0
      for batch in candidates.sorted(by: { $0[0].bytes > $1[0].bytes }) {
        var matches = [SHA256.Digest: [String]]()
        for entry in batch {
          try Task.checkCancellation()
          do {
            let digest = try entry.hash()
            matches[digest, default: []].append(entry.url.path)
          } catch is CancellationError { throw CancellationError() } catch { skipped += 1 }
          checked += 1
          if checked % max(1, count / 200) == 0 {
            progress(0.25 + 0.7 * Double(checked) / Double(count))
          }
        }
        for paths in matches.values where paths.count > 1 {
          groups += 1
          lines += ["", "第 \(groups) 组 · \(paths.count) 个 · 每个 \(FileTools.size(batch[0].bytes))"]
          lines += paths.sorted()
        }
      }
      return (groups == 0 ? "未发现重复文件" : "发现 \(groups) 组重复文件", lines)
    }
  }

  private static func archive(
    _ inputs: [URL], output: URL, fm: FileManager,
    progress: @escaping (Double) -> Void
  ) async throws {
    // Keep both the archive and any staging files outside the directories being archived.
    let candidates = [
      output.deletingLastPathComponent(), fm.temporaryDirectory,
      URL(fileURLWithPath: "/private/tmp"),
    ]
    guard
      let base = candidates.map({ $0.resolvingSymlinksInPath() }).first(where: { dir in
        !inputs.contains { input in
          var relationship: FileManager.URLRelationship = .other
          try? fm.getRelationship(&relationship, ofDirectoryAt: input, toItemAt: dir)
          return relationship != .other
        }
      })
    else { throw Failure("请改选较小的目录，避免把临时压缩包一起打包。") }
    let temp = base.appendingPathComponent(".island-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(
      at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: temp) }
    let zip = temp.appendingPathComponent("result.zip")
    var source = inputs[0]
    var args = ["-c", "-k", "--sequesterRsrc"]
    if inputs.count == 1 {
      args.append("--keepParent")
    } else {
      source = temp.appendingPathComponent("payload", isDirectory: true)
      try fm.createDirectory(at: source, withIntermediateDirectories: false)
      for (i, item) in inputs.enumerated() {
        try Task.checkCancellation()
        var destination = source.appendingPathComponent(item.lastPathComponent)
        var n = 2
        while fm.fileExists(atPath: destination.path) {
          let stem = item.deletingPathExtension().lastPathComponent
          let ext = item.pathExtension.isEmpty ? "" : "." + item.pathExtension
          destination = source.appendingPathComponent("\(stem) (\(n))\(ext)")
          n += 1
        }
        // FileManager uses copy-on-write clones where the volume supports them.
        try fm.copyItem(at: item, to: destination)
        progress(0.35 * Double(i + 1) / Double(inputs.count))
      }
    }
    try Task.checkCancellation()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    process.arguments = args + [source.path, zip.path]
    process.standardError = FileHandle.nullDevice
    try process.run()
    do {
      while process.isRunning { try await Task.sleep(nanoseconds: 100_000_000) }
      try Task.checkCancellation()
    } catch {
      if process.isRunning { process.terminate() }
      process.waitUntilExit()
      throw error
    }
    guard process.terminationStatus == 0 else {
      throw Failure("打包失败，请检查读取权限和可用空间。")
    }
    progress(0.95)
    try Task.checkCancellation()
    // Check exclusivity at publication time, even if a new file appeared while ditto ran.
    if renamex_np(zip.path, output.path, UInt32(RENAME_EXCL)) != 0 {
      guard errno == EXDEV || errno == ENOTSUP else {
        throw Failure("保存失败，请确认目标文件不存在，并检查写入权限。")
      }
      // The system temp folder can be on another volume when output lies inside a source.
      try fm.copyItem(at: zip, to: output)
    }
  }
}
