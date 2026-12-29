import AppKit

@main @MainActor
struct ScreenshotMarkupTests {
  static func main() async {
    let bounds = CGRect(x: 0, y: 0, width: 640, height: 320)
    let context = CGContext(data: nil, width: 640, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(bounds)
    let size = CGSize(width: 320, height: 160)
    let pixels = context.makeImage()!
    let encoded = await ScreenshotMarkup.encode(pixels, size: size, forCopy: true)!
    let rendered = encoded.png
    for data in [rendered, encoded.tiff!] {
      let rep = NSBitmapImageRep(data: data)!
      precondition(rep.pixelsWide == 640 && rep.pixelsHigh == 320)
      precondition(abs(rep.size.width - size.width) < 1 && abs(rep.size.height - size.height) < 1)
    }
    let saved = await ScreenshotMarkup.encode(pixels, size: size, forCopy: false)!
    precondition(saved.png == rendered && saved.tiff == nil)
    print("PASS · Retina dimensions preserved for clipboard and PNG file exports")
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    precondition(ScreenshotMarkup.write(png: rendered, tiff: encoded.tiff, to: board))
    precondition(board.data(forType: .png) == rendered)
    let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    precondition(!board.types!.contains(transient) && !board.types!.contains(CaptureRedactions.pasteboardType))
    let generation = board.changeCount
    let masks = CaptureRedactions(paths: [
      CGPath(rect: CGRect(x: 400, y: 180, width: 210, height: 110), transform: nil)
    ], in: bounds)
    precondition(ScreenshotMarkup.write(png: rendered, tiff: encoded.tiff, to: board,
      ifUnchangedSince: generation, redactions: masks))
    let item = board.pasteboardItems!.first!
    precondition(item.types.contains(transient) && item.types.contains(CaptureRedactions.pasteboardType))
    precondition(item.data(forType: .png) == rendered && item.data(forType: .tiff) != nil)
    let restored = CaptureRedactions.read(from: item)
    precondition(restored.savedBoxes == masks.savedBoxes)
    precondition(restored.overlaps(CGRect(x: 0.74, y: 0.72, width: 0.1, height: 0.05)))
    precondition(!restored.overlaps(CGRect(x: 0.02, y: 0.03, width: 0.2, height: 0.1)))
    let updated = board.changeCount
    precondition(!ScreenshotMarkup.write(png: Data(), tiff: nil, to: board,
      ifUnchangedSince: generation, redactions: .excludeAll))
    precondition(board.changeCount == updated && board.data(forType: .png) == rendered)
    print("PASS · clipboard images retain OCR exclusions and stale exports preserve newer content")
  }
}
