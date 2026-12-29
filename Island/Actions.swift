import AppKit
import CoreImage
import UniformTypeIdentifiers

struct IslandError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

enum Kind: String {
  case image = "图片"
  case pdf = "PDF"
  case movie = "视频"
  case folder = "文件夹"
  case text = "文本"
  case archive = "压缩包"
  case other = "文件"

  static func of(_ url: URL, isDirectory: Bool) -> Kind {
    if isDirectory { return .folder }
    let filename = url.lastPathComponent.lowercased()
    if [
      ".zip", ".7z", ".rar", ".tar", ".tgz", ".tar.gz", ".tbz", ".tbz2", ".tar.bz2", ".txz",
      ".tar.xz",
    ].contains(where: filename.hasSuffix) {
      return .archive
    }
    guard let type = UTType(filenameExtension: url.pathExtension) else { return .other }
    if type.conforms(to: .pdf) { return .pdf }
    if type.conforms(to: .image) { return .image }
    if type.conforms(to: .movie) { return .movie }
    if type.conforms(to: .plainText) || ["md", "markdown"].contains(url.pathExtension.lowercased())
    {
      return .text
    }
    return .other
  }
}

final class Entry: Identifiable {
  let id: UUID
  // A repeated import keeps the row selected but invalidates old search hits.
  let searchRevision = UUID()
  let url: URL
  let kind: Kind
  let archiveSource: ArchiveTool.Source?
  private let bytes: Int?
  // Keep the source binding with the shelf item across cleanup, undo and
  // group changes. No pixels, file handles or OCR text are retained here.
  @MainActor var imageReceivedAt = clock_gettime_nsec_np(CLOCK_REALTIME)
  @MainActor var receivedInode: UInt64?
  @MainActor var imageSource: CaptureRedactions.OCRSource.Identity?
  // Loading a custom Finder icon for every item stalls a large drop. Only the
  // visible rows and the capsule need these display values.
  @MainActor private(set) lazy var icon = kind == .image
    ? NSWorkspace.shared.icon(for: .image) : NSWorkspace.shared.icon(forFile: url.path)
  @MainActor private(set) lazy var size = bytes.map {
    ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
  } ?? ""

  convenience init(_ file: URL) { self.init(file, id: UUID()) }

  init(_ file: URL, id: UUID) {
    self.id = id
    url = file
    // Use the same metadata request for the initial identity. The dragged
    // URL may still cache resource values from an earlier use of this path.
    var source = file
    source.removeAllCachedResourceValues()
    let values = try? source.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .fileIdentifierKey])
    kind = .of(file, isDirectory: values?.isDirectory ?? file.hasDirectoryPath)
    archiveSource = kind == .archive ? ArchiveTool.Source(file) : nil
    bytes = values?.fileSize
    receivedInode = values?.fileIdentifier
  }
}

enum Action: String {
  static let qrByteLimit = 2_300
  case jpg, png, clean, pdf, split, render, audio, compress, gif, zip, stats, duplicates, qr, note,
    translate, read, unpack, browse

  var info: (String, String, String) {
    switch self {
    case .jpg: return ("压缩 JPG", "photo", "按每张的大小上限压缩，必要时缩小尺寸，透明处填白")
    case .png: return ("转 PNG", "photo.on.rectangle.angled", "导出为静态 PNG，保留透明区域")
    case .clean: return ("清除元数据", "location.slash", "导出不带原图位置、相机等信息的静态图片副本")
    case .pdf: return ("合成 PDF", "doc.on.doc", "按列表顺序将图片或 PDF 合成一份文档")
    case .split: return ("逐页拆分", "scissors", "每页保存成独立的 PDF")
    case .render: return ("转图片", "rectangle.stack", "逐页导出为 PNG")
    case .audio: return ("提取音频", "waveform", "导出 M4A 音频")
    case .compress: return ("压缩视频", "video", "转换为 720p MP4，文件大小取决于原视频")
    case .gif: return ("制作 GIF", "livephoto", "取开头最多 6 秒，长边不超过 480 像素")
    case .zip: return ("压缩打包", "archivebox", "支持 ZIP、7z、tar.gz，可设置 ZIP 密码")
    case .browse: return ("预览内容", "list.bullet.rectangle", "搜索压缩包，只提取需要的文件")
    case .unpack: return ("全部解压", "tray.and.arrow.down", "每个压缩包解到独立目录，原件保留")
    case .stats: return ("统计大小", "chart.bar", "生成空间使用报告")
    case .duplicates: return ("查找重复", "square.on.square", "按内容比对，生成清单，不删除文件")
    case .qr: return ("生成二维码", "qrcode", "将文字或网址保存成二维码 PNG")
    case .note: return ("保存笔记", "square.and.pencil", "以 UTF-8 保存为 Markdown 文件")
    case .translate: return ("翻译", "character.bubble", "使用 macOS 翻译，可选择语言或拷贝结果")
    case .read: return ("读取文字", "doc.text", "打开一个 UTF-8 文本文件作为草稿，上限 1 MB")
    }
  }

  static func options(for kinds: [Kind]) -> [Action] {
    guard let first = kinds.first else { return [] }
    let singleFile = kinds.count == 1 && first != .folder
    let files: [Action] = singleFile ? [.zip] : [.zip, .stats, .duplicates]
    if kinds.allSatisfy({ $0 == first }) {
      switch first {
      case .archive: return (singleFile ? [.unpack, .browse] : [.unpack]) + files
      case .movie: return [.compress, .audio, .gif] + files
      case .pdf: return (singleFile ? [.split, .render] : [.pdf, .split, .render]) + files
      case .image: return [.jpg, .png, .clean, .pdf, .zip] + (singleFile ? [] : [.duplicates])
      case .text where kinds.count == 1: return [.read] + files
      default: break
      }
    }
    if kinds.allSatisfy({ $0 == .image || $0 == .pdf }) { return [.pdf] + files }
    return files
  }
}

struct Outcome {
  let files: [URL]
  let summary: String
}

enum Worker {
  static func qrCode(_ text: String) throws -> Data {
    guard !text.isEmpty, text.utf8.count <= Action.qrByteLimit,
      let code = CIFilter(
        name: "CIQRCodeGenerator",
        parameters: [
          "inputMessage": Data(text.utf8), "inputCorrectionLevel": "M",
        ])?.outputImage
    else { throw IslandError("二维码需要 1 到 \(Action.qrByteLimit) 字节的文字。") }
    let border = code.extent.insetBy(dx: -4, dy: -4)
    let factor = max(4, (960 / border.width).rounded(.down))
    let image = code.composited(over: CIImage(color: .white)).cropped(to: border)
      .samplingNearest().transformed(by: CGAffineTransform(scaleX: factor, y: factor))
    let context = CIContext(options: [.useSoftwareRenderer: true])
    guard
      let bytes = context.pngRepresentation(
        of: image, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
    else { throw IslandError("无法生成二维码。") }
    return bytes
  }

  static func process(
    _ action: Action, urls: [URL], text: String, limit: Int, root: URL,
    settings: ArchiveSettings = ArchiveSettings(),
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> Outcome {
    let manager = FileManager.default
    if action == .zip { return try await settings.pack(urls, root: root, progress: progress) }
    let stamp = DateFormatter()
    stamp.dateFormat = "yyyyMMdd-HHmmss"
    let name = action.info.0 + "-" + stamp.string(from: Date()) + "-" + UUID().uuidString.prefix(5)
    let destination = root.appendingPathComponent(name, isDirectory: true)
    let directory = root.appendingPathComponent(".dropping-" + UUID().uuidString, isDirectory: true)
    try manager.createDirectory(at: root, withIntermediateDirectories: true)
    try manager.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    var finished = false
    defer {
      // This directory was created exclusively for this run.
      if !finished { try? manager.removeItem(at: directory) }
    }
    var files: [URL] = []
    var summary = ""
    switch action {
    case .qr, .note:
      let url = directory.appendingPathComponent(action == .qr ? "二维码.png" : "笔记.md")
      let data = action == .qr ? try qrCode(text) : Data(text.utf8)
      try data.write(to: url, options: .withoutOverwriting)
      files = [url]
    case .audio, .compress, .gif:
      let ext = action == .audio ? "m4a" : action == .gif ? "gif" : "mp4"
      for (index, input) in urls.enumerated() {
        try Task.checkCancellation()
        let prefix = String(format: "%03d-", index + 1)
        let output = directory.appendingPathComponent(
          prefix + input.deletingPathExtension().lastPathComponent.prefix(40) + "." + ext)
        try await VideoTool.run(action.rawValue, input: input, output: output) { fraction in
          progress((Double(index) + fraction) / Double(urls.count))
        }
        files.append(output)
      }
    case .unpack:
      var count = 0
      for (i, archive) in urls.enumerated() {
        try Task.checkCancellation()
        let sub = directory.appendingPathComponent(
          String(format: "%02d-", i + 1) + ArchiveSettings.basename(archive), isDirectory: true)
        try manager.createDirectory(at: sub, withIntermediateDirectories: false)
        count += try await ArchiveTool.extract(
          archive, into: sub, selected: settings.selected.isEmpty ? nil : settings.selected,
          password: settings.secret, expected: settings.index, source: settings.passwordSources[archive]
        ) { fraction in progress((Double(i) + fraction) / Double(urls.count)) }
        let contents = try manager.contentsOfDirectory(at: sub, includingPropertiesForKeys: nil)
        if urls.count == 1 && contents.count == 1, let only = contents.first,
          !only.lastPathComponent.hasPrefix(".")
        {
          let target = directory.appendingPathComponent(only.lastPathComponent)
          if !manager.fileExists(atPath: target.path) {
            try manager.moveItem(at: only, to: target)
            try manager.removeItem(at: sub)
            files.append(target)
            continue
          }
        }
        files.append(sub)
      }
      summary = "已解压 \(urls.count) 个包 · \(count) 个文件"
    case .stats, .duplicates:
      let url = directory.appendingPathComponent(action.info.0 + ".txt")
      summary = try await FileTools.run(
        action.rawValue, inputs: urls, output: url, progress: progress)
      files = [url]
    case .jpg, .png, .clean, .pdf, .split, .render:
      files = try await MediaTool.run(
        action.rawValue, inputs: urls, directory: directory, limit: limit, progress: progress)
    default: throw IslandError("请选择操作。")
    }
    try Task.checkCancellation()
    guard !files.isEmpty else { throw IslandError("没有可导出的文件。") }
    if summary.isEmpty {
      let bytes = files.reduce(Int64(0)) { acc, file in
        acc + Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
      }
      summary =
        "\(files.count) 个文件  ·  "
        + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
    try Task.checkCancellation()
    try manager.moveItem(at: directory, to: destination)
    finished = true
    return Outcome(
      files: files.map { destination.appendingPathComponent($0.lastPathComponent) },
      summary: summary)
  }
}
