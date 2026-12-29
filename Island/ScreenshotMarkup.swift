import AppKit

@MainActor
enum ScreenshotMarkup {
  // Encode immutable pixels off the main actor, retaining Retina dimensions.
  nonisolated static func encode(_ pixels: CGImage, size: CGSize, forCopy: Bool) async
    -> (png: Data, tiff: Data?)?
  {
    guard !Task.isCancelled else { return nil }
    let bitmap = NSBitmapImageRep(cgImage: pixels)
    bitmap.size = size
    guard let png = bitmap.representation(using: .png, properties: [:]), !Task.isCancelled
    else { return nil }
    return (png, forCopy ? bitmap.representation(using: .tiff, properties: [:]) : nil)
  }

  static func write(png: Data, tiff: Data?, to board: NSPasteboard,
                    ifUnchangedSince generation: Int? = nil, redactions: CaptureRedactions = .empty) -> Bool {
    let item = NSPasteboardItem()
    guard item.setData(png, forType: .png) else { return false }
    if let tiff { item.setData(tiff, forType: .tiff) }
    guard redactions.write(to: item) else { return false }
    // PNG/TIFF encoding can outlive a subsequent copy in another app.
    if let generation, board.changeCount != generation { return false }
    board.clearContents()
    return board.writeObjects([item])
  }
}
