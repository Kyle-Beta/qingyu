import AppKit

@MainActor
func checkExportRegression(in scratch: URL) async throws {
  let context = CGContext(data: nil, width: 640, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  context.setFillColor(CGColor(gray: 1, alpha: 1))
  context.fill(CGRect(x: 0, y: 0, width: 640, height: 320))
  let frame = CGRect(x: 0, y: 0, width: 320, height: 160)
  let snapshot = SnipCapture.Snapshot(frame: frame, image: context.makeImage()!, windows: [])
  let document = snapshot.document(frame)!
  document.append(.init(tool: .rectangle, points: [.init(x: 20, y: 20), .init(x: 100, y: 100)],
                        color: .red))
  let pixels = document.renderedImage()!
  let size = document.logicalSize
  let copy = await ScreenshotMarkup.encode(pixels, size: size, forCopy: true)!
  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  precondition(ScreenshotMarkup.write(png: copy.png, tiff: copy.tiff, to: board))
  for type in [NSPasteboard.PasteboardType.png, .tiff] {
    let bitmap = NSBitmapImageRep(data: board.data(forType: type)!)!
    precondition(bitmap.pixelsWide == 640 && bitmap.pixelsHigh == 320)
    precondition(abs(bitmap.size.width - 320) < 1 && abs(bitmap.size.height - 160) < 1)
    let pixel = bitmap.colorAt(x: 20, y: 259)!.usingColorSpace(.deviceRGB)!
    precondition(pixel.redComponent > 0.9 && pixel.greenComponent < 0.2)
  }
  let output = await ScreenshotMarkup.encode(pixels, size: size, forCopy: false)!
  precondition(output.png == copy.png && output.tiff == nil)

  let folder = scratch.appendingPathComponent("capture-output-\(UUID())", isDirectory: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  let quick = folder.appendingPathComponent("quick.png")
  let shelf = folder.appendingPathComponent("shelf/shot.png")
  try await IslandCapture.write(output.png, to: quick, action: .quickSave)
  do {
    try await IslandCapture.write(Data(), to: quick, action: .quickSave)
    fatalError("Quick Save overwrote a file")
  } catch CocoaError.fileWriteFileExists {}
  precondition((try? Data(contentsOf: quick)) == output.png)
  try await IslandCapture.write(output.png, to: shelf, action: .shelf)
  precondition((try? Data(contentsOf: shelf)) == output.png)
  let attributes = try FileManager.default.attributesOfItem(atPath: shelf.deletingLastPathComponent().path)
  precondition(attributes[.posixPermissions] as? Int == 0o700)
  let plain = await ScreenshotMarkup.encode(document.source, size: size, forCopy: false)!
  precondition(plain.png != output.png)
  try await IslandCapture.write(plain.png, to: quick, action: .save)
  precondition((try? Data(contentsOf: quick)) == plain.png)

  let cancelled = Task { @MainActor in
    let result = await ScreenshotMarkup.encode(pixels, size: size, forCopy: true)
    precondition(result == nil)
    try await IslandCapture.write(output.png, to: quick, action: .save)
  }
  cancelled.cancel()
  do { try await cancelled.value; fatalError("Cancelled save succeeded") }
  catch is CancellationError {}
  precondition((try? Data(contentsOf: quick)) == plain.png)
  let current = board.changeCount
  board.clearContents()
  precondition(board.setString("later copy", forType: .string))
  let model = Model()
  precondition(!IslandCapture.copy(png: copy.png, tiff: copy.tiff, generation: current,
                                  to: board, model: model))
  precondition(board.string(forType: .string) == "later copy" && model.error.contains("剪贴板已更新"))
  precondition(IslandCapture.copy(png: copy.png, tiff: copy.tiff, generation: board.changeCount,
                                 to: board, model: model))
  precondition(board.data(forType: .png) == copy.png)

  // A narrow mosaic leaves most of a line legible. Verify the saved geometry
  // follows a shelf file through the same copy + rename used by recovery.
  let cardSize = CGSize(width: 800, height: 320)
  let card = NSImage(size: cardSize, flipped: false) { rect in
    NSColor.white.setFill()
    rect.fill()
    for (line, y) in [("Public notice", 230), ("Hidden balance", 34)] {
      (line as NSString).draw(at: CGPoint(x: 110, y: y),
        withAttributes: [.font: NSFont.systemFont(ofSize: 38, weight: .bold), .foregroundColor: NSColor.black])
    }
    NSColor.gray.setFill()
    CGRect(x: 150, y: 20, width: 3, height: 70).fill()
    return true
  }
  let bitmap = card.cgImage(forProposedRect: nil, context: nil, hints: nil)!
  let cardBytes = await ScreenshotMarkup.encode(bitmap, size: cardSize, forCopy: false)!.png
  let masks = CaptureRedactions(paths: [
    CGPath(rect: CGRect(x: 250, y: 140, width: 3, height: 70), transform: nil)
  ], in: CGRect(x: 100, y: 120, width: 800, height: 320))
  let managed = folder.appendingPathComponent("shelf/marked.png")
  let backup = folder.appendingPathComponent("backup.clip")
  let renamed = folder.appendingPathComponent("shelf/renamed.png")
  try await IslandCapture.write(cardBytes, to: managed, action: .shelf, redactions: masks)
  try FileManager.default.copyItem(at: managed, to: backup)
  try FileManager.default.moveItem(at: backup, to: renamed)
  let checked = try await IslandCapture.recognize(renamed, managed: true).lowercased()
  precondition(checked.contains("public") && !checked.contains("balance"), checked)
  let throughFile = try await IslandCapture.recognize(renamed).lowercased()
  precondition(throughFile.contains("public") && !throughFile.contains("balance"))
  let exported = folder.appendingPathComponent("export.png")
  try await IslandCapture.write(cardBytes, to: exported, action: .save, redactions: masks)
  let external = try await IslandCapture.recognize(exported).lowercased()
  precondition(external.contains("balance"))
  let exportedMasks = try CaptureRedactions.load(from: exported)
  precondition(exportedMasks.isEmpty)
  let pages = folder.appendingPathComponent("multi.tiff")
  let tiff = CGImageDestinationCreateWithURL(pages as CFURL, "public.tiff" as CFString, 2, nil)!
  CGImageDestinationAddImage(tiff, bitmap, nil)
  CGImageDestinationAddImage(tiff, pixels, nil)
  precondition(CGImageDestinationFinalize(tiff))
  try masks.store(on: pages)
  do {
    _ = try await IslandCapture.recognize(pages, managed: true)
    fatalError("The marked page in a multi-frame file is ambiguous")
  } catch CocoaError.fileReadCorruptFile {}
  print("PASS · marked multi-page TIFF never OCRs an ambiguous page")
  let malformed = Data("invalid".utf8)
  let rc = malformed.withUnsafeBytes {
    setxattr(renamed.path, "local.kyle.DropIsland.ocrExclusions.v1", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
  }
  precondition(rc == 0)
  do {
    _ = try await IslandCapture.recognize(renamed, managed: true)
    fatalError("Damaged masks must not fall back to unfiltered OCR")
  } catch CocoaError.fileReadCorruptFile {}
  print("PASS · shelf OCR honors exclusions after recovery and rename, normal PNG contains no mask data")
  print("PASS · Retina PNG and TIFF, private clipboard, protected Quick Save, atomic saves and cancellation")
}
