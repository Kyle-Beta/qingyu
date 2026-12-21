import CoreText
import Foundation
import PDFKit
import UniformTypeIdentifiers

@main struct MediaTests {
  static func picture(_ file: URL, _ type: UTType) throws {
    let width = 640
    let height = 460
    let canvas = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let pixels = canvas.data!.assumingMemoryBound(to: UInt8.self)
    var seed: UInt32 = 0
    for i in stride(from: 0, to: width * height * 4, by: 4) {
      seed = seed &* 1_664_525 &+ 1_013_904_223
      pixels[i] = UInt8(truncatingIfNeeded: seed >> 24)
      pixels[i + 1] = UInt8(truncatingIfNeeded: seed >> 16)
      pixels[i + 2] = UInt8(truncatingIfNeeded: seed >> 8)
      pixels[i + 3] = 255
    }
    if type == .png { canvas.clear(CGRect(x: 0, y: 0, width: 40, height: 40)) }
    let dest = CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, 1, nil)!
    let gps: [CFString: Any] = [
      kCGImagePropertyGPSLatitude: 30.3, kCGImagePropertyGPSLatitudeRef: "N",
      kCGImagePropertyGPSLongitude: 54.2, kCGImagePropertyGPSLongitudeRef: "E",
    ]
    let props: [CFString: Any] = [
      kCGImagePropertyOrientation: type == .jpeg ? 6 : 1,
      kCGImagePropertyGPSDictionary: gps,
      kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "PrivateAuthor"],
      kCGImageDestinationLossyCompressionQuality: 0.98,
    ]
    CGImageDestinationAddImage(dest, canvas.makeImage()!, props as CFDictionary)
    precondition(CGImageDestinationFinalize(dest))
  }

  static func properties(_ file: URL) -> [CFString: Any] {
    let src = CGImageSourceCreateWithURL(file as CFURL, nil)!
    return CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as! [CFString: Any]
  }

  static func pdf(_ file: URL) {
    var box = CGRect(x: 0, y: 0, width: 240, height: 180)
    let ctx = CGContext(file as CFURL, mediaBox: &box, nil)!
    for title in ["FIRST", "NEXT"] {
      ctx.beginPDFPage(nil)
      ctx.setFillColor(red: 0.3, green: 0.45, blue: 0.6, alpha: 1)
      ctx.fill(box)
      ctx.textPosition = CGPoint(x: 30, y: 30)
      let line = CTLineCreateWithAttributedString(NSAttributedString(string: title))
      CTLineDraw(line, ctx)
      ctx.endPDFPage()
    }
    ctx.closePDF()
  }

  static func pixel(_ url: URL, x: Int, y: Int) -> [UInt8] {
    let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
    let image = CGImageSourceCreateImageAtIndex(src, 0, nil)!
    var bytes = [UInt8](repeating: 0, count: 4)
    bytes.withUnsafeMutableBytes { ptr in
      let context = CGContext(
        data: ptr.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      context.draw(image, in: CGRect(x: -x, y: -y, width: image.width, height: image.height))
    }
    return bytes
  }

  static func main() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("IslandMedia-" + UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: dir) }
    func run(_ mode: String, _ inputs: [URL], _ limit: Int = 0) async throws -> [URL] {
      let folder = dir.appendingPathComponent(mode)
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
      var progress = 0.0
      let results = try await MediaTool.run(mode, inputs: inputs, directory: folder, limit: limit) {
        value in
        precondition(value >= progress && value <= 1)
        progress = value
      }
      precondition(progress == 1)
      return results
    }
    let jpg = dir.appendingPathComponent("photo.jpg")
    let png = dir.appendingPathComponent("透明.png")
    try picture(jpg, .jpeg)
    try picture(png, .png)
    var samples = [jpg, png]
    // VideoToolbox cannot encode the HEIC fixture in some restricted sandboxes.
    if !CommandLine.arguments.contains("--skip-heic") {
      let heic = dir.appendingPathComponent("image.heic")
      try picture(heic, .heic)
      samples.append(heic)
    }
    let original = try Data(contentsOf: jpg)
    precondition(properties(jpg)[kCGImagePropertyGPSDictionary] != nil)
    let compressed = try await run("jpg", [jpg, png], 22_000)
    for file in compressed {
      let data = try Data(contentsOf: file)
      precondition(data.count <= 22_000 && data.count > 0)
    }
    let c = properties(compressed[0])
    precondition((c[kCGImagePropertyPixelWidth] as! Int) < c[kCGImagePropertyPixelHeight] as! Int)
    let converted = try await run("png", samples)
    precondition(properties(converted[0])[kCGImagePropertyPixelWidth] as! Int == 460)
    precondition(properties(converted[0])[kCGImagePropertyPixelHeight] as! Int == 640)
    precondition(pixel(converted[1], x: 4, y: 4)[3] == 0)
    let clean = try await run("clean", samples)
    for file in clean {
      let props = properties(file)
      precondition(props[kCGImagePropertyGPSDictionary] == nil)
      precondition(!String(describing: props).contains("PrivateAuthor"))
      print("Clean", file.lastPathComponent)
    }
    precondition(clean[0].pathExtension == "jpg" && clean[1].pathExtension == "png")
    precondition(pixel(clean[1], x: 4, y: 4)[3] == 0)
    let unchanged = try Data(contentsOf: jpg)
    precondition(unchanged == original)
    let before = try Data(contentsOf: compressed[0])
    do {
      _ = try await run("jpg", [jpg], 0)
      fatalError("overwritten")
    } catch {}
    let after = try Data(contentsOf: compressed[0])
    precondition(before == after)
    print("Image conversion, size, orientation, alpha, privacy and collisions OK")

    let source = dir.appendingPathComponent("vector.pdf")
    pdf(source)
    let doc = PDFDocument(url: source)!
    doc.page(at: 1)!.rotation = 90
    doc.page(at: 1)!.setBounds(CGRect(x: 20, y: 20, width: 190, height: 110), for: .cropBox)
    let rotated = dir.appendingPathComponent("rotated.pdf")
    precondition(doc.write(to: rotated))
    let output = try await run("pdf", [jpg, rotated, png, source])
    let merged = PDFDocument(url: output[0])!
    precondition(merged.pageCount == 6)
    precondition(merged.page(at: 1)?.string?.contains("FIRST") == true)
    precondition(merged.page(at: 2)?.string?.contains("NEXT") == true)
    precondition(merged.page(at: 4)?.string?.contains("FIRST") == true)
    let pages = try await run("split", output)
    precondition(pages.count == 6)
    for page in pages { precondition(PDFDocument(url: page)?.pageCount == 1) }
    let images = try await run("render", output)
    precondition(images.count == 6)
    let rot = properties(images[2])
    precondition(rot[kCGImagePropertyPixelWidth] as! Int == 220)
    precondition(rot[kCGImagePropertyPixelHeight] as! Int == 380)
    for (x, y) in [(5, 5), (210, 370), (5, 370), (210, 5)] {
      let rgb = pixel(images[2], x: x, y: y)
      precondition(rgb[0] < rgb[1] && rgb[1] < rgb[2])
    }
    print("PDF order, text, split, crop, rotation and rendering OK")
    let bad = dir.appendingPathComponent("bad.png")
    try Data("not an image".utf8).write(to: bad)
    do {
      _ = try await run("clean", [bad])
      fatalError("invalid input accepted")
    } catch {}
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await run("jpg", [bad])
    }
    do {
      _ = try await task.value
      fatalError("cancellation ignored")
    } catch is CancellationError {}
    print("Invalid input and cancellation OK")
  }
}
