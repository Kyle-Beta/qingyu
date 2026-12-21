import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

enum MediaTool {
  private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
  }

  static func run(
    _ mode: String, inputs: [URL], directory: URL, limit: Int,
    progress: @escaping (Double) -> Void
  ) async throws -> [URL] {
    try Task.checkCancellation()
    guard !inputs.isEmpty else { throw Failure("请先添加图片或 PDF。") }
    guard limit >= 0 else { throw Failure("图片大小上限不能小于零。") }
    let merged = mode == "pdf" ? PDFDocument() : nil
    var files: [URL] = []

    func save(_ data: Data, _ filename: String) throws {
      try Task.checkCancellation()
      let url = directory.appendingPathComponent(filename)
      do {
        try data.write(to: url, options: .withoutOverwriting)
      } catch {
        throw Failure("无法保存「\(filename)」\n\(error.localizedDescription)")
      }
      files.append(url)
    }

    for (i, url) in inputs.enumerated() {
      try Task.checkCancellation()
      let basename = String(format: "%03d-", i + 1) + stem(url)
      let update: (Double) -> Void = { part in
        progress((Double(i) + part) / Double(inputs.count) * (merged == nil ? 1 : 0.92))
      }
      do {
        try autoreleasepool {
          if mode == "render" || mode == "split"
            || (mode == "pdf" && url.pathExtension.lowercased() == "pdf")
          {
            let doc = try openPDF(url)
            for n in 0..<doc.pageCount {
              try Task.checkCancellation()
              try autoreleasepool {
                guard let page = doc.page(at: n) else { throw Failure("第 \(n + 1) 页读取失败。") }
                let name = basename + String(format: "-%04d", n + 1)
                if mode == "render" {
                  try save(encode(render(page)), name + ".png")
                } else if mode == "split" {
                  guard let data = page.dataRepresentation else { throw Failure("拆分 PDF 失败。") }
                  try save(data, name + ".pdf")
                } else if let merged, let copy = page.copy() as? PDFPage {
                  merged.insert(copy, at: merged.pageCount)
                } else {
                  throw Failure("第 \(n + 1) 页复制失败。")
                }
              }
              update(Double(n + 1) / Double(doc.pageCount))
            }
          } else {
            let source = try Picture(url)
            switch mode {
            case "jpg":
              try save(jpeg(source, limit: limit), basename + ".jpg")
            case "png":
              let image = try source.decode(edge: source.edge, alpha: true)
              try save(encode(image), basename + ".png")
            case "clean":
              let type = CGImageSourceGetType(source.source) as String?
              let isJPEG = type == UTType.jpeg.identifier
              let image = try source.decode(edge: source.edge, alpha: !isJPEG)
              let name = basename + "-净图"
              if isJPEG {
                try save(encode(image, quality: 0.97), name + ".jpg")
              } else if type == UTType.heic.identifier,
                let data = try? encode(image, quality: 0.97, heic: true)
              {
                try save(data, name + ".heic")
              } else {
                try save(encode(image), name + ".png")
              }
            case "pdf":
              let image = try source.decode(edge: min(source.edge, 4096), alpha: false)
              let nsImage = NSImage(cgImage: image, size: .zero)
              guard let merged,
                let page = PDFPage(image: nsImage, options: [.compressionQuality: 0.92])
              else { throw Failure("图片无法转成 PDF 页面。") }
              merged.insert(page, at: merged.pageCount)
            default:
              throw Failure("不支持此操作。")
            }
            update(1)
          }
        }
      } catch let error as Failure {
        throw Failure("「\(url.lastPathComponent)」\n" + error.localizedDescription)
      }
    }
    if let merged {
      try Task.checkCancellation()
      guard merged.pageCount > 0, let data = merged.dataRepresentation() else {
        throw Failure("无法合成 PDF。")
      }
      try save(data, inputs.count == 1 ? stem(inputs[0]) + ".pdf" : "合并文档.pdf")
      progress(1)
    }
    return files
  }

  private static func stem(_ url: URL) -> String {
    var value = String(url.deletingPathExtension().lastPathComponent.prefix(120))
    while value.utf8.count > 160 { value.removeLast() }
    return value.isEmpty ? "文件" : value
  }

  private static func openPDF(_ url: URL) throws -> PDFDocument {
    guard let pdf = PDFDocument(url: url) else { throw Failure("无法打开 PDF。") }
    guard !pdf.isLocked else { throw Failure("请先解锁 PDF。") }
    guard pdf.allowsCopying else { throw Failure("此 PDF 不允许复制。") }
    guard pdf.pageCount > 0 else { throw Failure("PDF 内没有页面。") }
    return pdf
  }

  private static func render(_ page: PDFPage) throws -> CGImage {
    let bounds = page.bounds(for: .cropBox)
    let rotated = page.rotation % 180 != 0
    let w = rotated ? bounds.height : bounds.width
    let h = rotated ? bounds.width : bounds.height
    guard w.isFinite, h.isFinite, w > 0, h > 0 else { throw Failure("页面尺寸无效。") }
    let scale = min(2, 4096 / max(w, h))
    let canvas = try context(
      width: max(1, Int(ceil(w * scale))), height: max(1, Int(ceil(h * scale))), alpha: false)
    canvas.scaleBy(x: scale, y: scale)
    page.draw(with: .cropBox, to: canvas)
    guard let image = canvas.makeImage() else { throw Failure("页面渲染失败。") }
    return image
  }

  private static func context(width: Int, height: Int, alpha: Bool, wide: Bool = false) throws
    -> CGContext
  {
    let format: CGImageAlphaInfo = alpha ? .premultipliedLast : .noneSkipLast
    guard let space = CGColorSpace(name: wide ? CGColorSpace.displayP3 : CGColorSpace.sRGB),
      let canvas = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: 0, space: space, bitmapInfo: format.rawValue)
    else { throw Failure("内存不足，请尝试较小的图片。") }
    if !alpha {
      canvas.setFillColor(CGColor.white)
      canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
    return canvas
  }

  private struct Picture {
    let source: CGImageSource
    let index: Int
    let edge: Int
    let pixels: Double

    init(_ url: URL) throws {
      guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0
      else { throw Failure("无法读取图片。") }
      let i = CGImageSourceGetPrimaryImageIndex(src)
      guard let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any],
        let w = props[kCGImagePropertyPixelWidth] as? Int,
        let h = props[kCGImagePropertyPixelHeight] as? Int,
        w > 0, h > 0
      else { throw Failure("图片尺寸无效。") }
      source = src
      index = i
      edge = max(w, h)
      pixels = Double(w) * Double(h)
    }

    func decode(edge: Int, alpha: Bool) throws -> CGImage {
      try Task.checkCancellation()
      let fraction = Double(edge) / Double(self.edge)
      guard pixels * fraction * fraction <= 80_000_000, edge <= 65535 else {
        throw Failure("图片太大，请先缩小尺寸。")
      }
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: edge,
      ]
      guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
      else {
        throw Failure("图片解码失败。")
      }
      // Rebuild from oriented pixels in a standard profile. Do not forward source EXIF, XMP, GPS or thumbnails.
      let canvas = try context(
        width: image.width, height: image.height, alpha: alpha,
        wide: image.colorSpace?.isWideGamutRGB ?? false)
      canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      guard let result = canvas.makeImage() else { throw Failure("无法处理图片。") }
      return result
    }
  }

  private static func encode(_ image: CGImage, quality: Double? = nil, heic: Bool = false) throws
    -> Data
  {
    try Task.checkCancellation()
    let type = heic ? UTType.heic : (quality == nil ? UTType.png : UTType.jpeg)
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
    else { throw Failure("无法创建图片。") }
    var options: [CFString: Any] = [:]
    if let quality { options[kCGImageDestinationLossyCompressionQuality] = quality }
    CGImageDestinationAddImage(dest, image, options as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw Failure("图片编码失败。") }
    return data as Data
  }

  // Use actual encoded lengths. Shrink only when even moderate JPEG quality exceeds the budget.
  private static func jpeg(_ source: Picture, limit: Int) throws -> Data {
    var edge = source.edge
    if limit > 0 {
      let scale = min(1, sqrt(48_000_000 / source.pixels))
      edge = max(1, Int(min(65500, Double(edge) * scale)))
    }
    while edge > 0 {
      let attempt: (data: Data?, next: Int) = try autoreleasepool {
        let image = try source.decode(edge: edge, alpha: false)
        var low = 0.48
        var high = 0.94
        let top = try encode(image, quality: high)
        if limit == 0 || top.count <= limit { return (top, 0) }
        var best = try encode(image, quality: low)
        if best.count > limit {
          let ratio = min(0.9, sqrt(Double(limit) / Double(best.count)) * 0.95)
          return (nil, Int(Double(edge) * ratio))
        }
        for _ in 0..<6 {
          let mid = (low + high) / 2
          let data = try encode(image, quality: mid)
          if data.count <= limit {
            best = data
            low = mid
          } else {
            high = mid
          }
        }
        return (best, 0)
      }
      if let data = attempt.data { return data }
      edge = attempt.next
    }
    throw Failure("无法压到指定大小，请调高上限。")
  }
}
