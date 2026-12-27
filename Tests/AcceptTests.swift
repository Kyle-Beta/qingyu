import AppKit

extension IslandTests {
  static func checkBatchAccept() throws {
    let model = Model()
    let board = NSPasteboard.withUniqueName()
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    model.scratch = root.appendingPathComponent("scratch")
    defer {
      board.releaseGlobally()
      try? fm.removeItem(at: root)
    }
    func paste(_ objects: [NSPasteboardWriting]) -> Bool {
      board.clearContents()
      precondition(board.writeObjects(objects))
      let generation = board.changeCount
      let accepted = model.accept(board)
      precondition(board.changeCount == generation)
      return accepted
    }
    func image(_ data: Data, _ type: NSPasteboard.PasteboardType = .png) -> NSPasteboardItem {
      let item = NSPasteboardItem()
      precondition(item.setData(data, forType: type))
      return item
    }
    func string(_ value: String, _ type: NSPasteboard.PasteboardType = .string) -> NSPasteboardItem {
      let item = NSPasteboardItem()
      precondition(item.setString(value, forType: type))
      return item
    }
    let ctx = CGContext(
      data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let bitmap = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    let png = bitmap.representation(using: .png, properties: [:])!
    let tiff = bitmap.representation(using: .tiff, properties: [:])!
    let a = root.appendingPathComponent("文件 A.txt")
    let b = root.appendingPathComponent("文件 B.txt")
    try Data("A".utf8).write(to: a)
    try Data("B".utf8).write(to: b)
    precondition(paste([a as NSURL, b as NSURL]) && model.files == [a, b])
    let filesGeneration = board.changeCount
    precondition(PasteboardFiles.read(board, matching: [a, b]) == [a, b])
    for wrong in [[a], [b, a], [a, a]] {
      precondition(PasteboardFiles.read(board, matching: wrong) == nil)
    }
    precondition(board.changeCount == filesGeneration)

    let representations = image(png)
    precondition(representations.setData(tiff, forType: .tiff))
    precondition(representations.setString("图片标题", forType: .string))
    precondition(paste([representations, image(tiff, .tiff)]))
    precondition(model.files.count == 4 && model.draft.isEmpty && !model.editing)
    let originalPNG = try Data(contentsOf: model.files[2])
    let originalTIFF = try Data(contentsOf: model.files[3])
    precondition(originalPNG == png && originalTIFF == tiff)
    let link = "https://example.org/test"
    model.draft = "已保存\n"
    precondition(paste([string("甲"), string("乙\n"), string(link, .URL)]))
    precondition(model.editing && model.draft == "已保存\n甲\n乙\n" + link)

    let c = root.appendingPathComponent("文件 C.txt")
    try Data("C".utf8).write(to: c)
    let richFile = string(c.absoluteString, .fileURL)
    precondition(richFile.setData(png, forType: .png))
    precondition(richFile.setString("文件标题", forType: .string))
    let previous = model.files
    precondition(paste([string("丙"), richFile, image(png), string("丁")]))
    precondition(model.files.count == 6 && model.files.dropLast() == (previous + [c])[...])
    precondition(!model.editing && model.draft == "已保存\n甲\n乙\n" + link + "\n丙\n丁")

    let savedIDs = model.entries.map(\.id)
    let selection = model.selectedID
    let savedDraft = model.draft
    let scratchFiles = try fm.contentsOfDirectory(atPath: model.scratch.path).sorted()
    for invalid in [
      image(Data("invalid image".utf8)),
      image(Data([42]), .init("local.kyle.unsupported")),
    ] {
      precondition(!paste([image(png), string("不应写入"), image(tiff, .tiff), invalid]))
      let remaining = try fm.contentsOfDirectory(atPath: model.scratch.path).sorted()
      precondition(remaining == scratchFiles && model.entries.map(\.id) == savedIDs)
      precondition(model.draft == savedDraft && model.selectedID == selection && !model.editing)
      precondition(!model.error.isEmpty && fm.fileExists(atPath: c.path))
    }
    let boxes = [CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25)]
    let masks = try CaptureRedactions.restore(boxes)
    let marked = image(png)
    precondition(masks.write(to: marked))
    precondition(marked.setString(a.absoluteString, forType: .fileURL))
    precondition(paste([image(png), marked, image(tiff, .tiff)]))
    let mixed = Array(model.files.suffix(3))
    for (i, file) in mixed.enumerated() {
      let read = try CaptureRedactions.OCRSource(file, managed: true).masks()
      precondition(read.savedBoxes == (i == 1 ? boxes : []))
    }

    let staging = NSPasteboard.withUniqueName()
    defer { staging.releaseGlobally() }
    for malformed in [false, true] {
      let marked = image(png)
      precondition(marked.setString(a.absoluteString, forType: .fileURL))
      if malformed {
        precondition(marked.setData(Data([42]), forType: CaptureRedactions.pasteboardType))
      } else { precondition(masks.write(to: marked)) }
      precondition(paste([marked]))
      let expected = malformed ? CaptureRedactions.excludeAll.savedBoxes : boxes
      let direct = try CaptureRedactions.OCRSource(model.files.last!, managed: true)
      let directMasks = try direct.masks()
      precondition(directMasks.savedBoxes == expected)
      let input = CommandInput.read(board)!
      let routes = PaletteItem.context(input, smart: false, ai: false).1
      precondition(routes.contains { $0.route == .ocr })
      // Simulate a later clipboard change after the palette captured its input.
      board.clearContents()
      precondition(board.setData(tiff, forType: .tiff))
      precondition(input.stageImage(on: staging) && model.accept(staging))
      let prepared = try CaptureRedactions.OCRSource(model.files.last!, managed: true)
      let commandMasks = try prepared.masks()
      let pixels = CGImageSourceCreateImageAtIndex(try prepared.source(), 0, nil)!
      precondition(commandMasks.savedBoxes == expected && pixels.width == 16)
      precondition(staging.types?.contains(.init("org.nspasteboard.TransientType")) == true)
    }
    let snapshot = Model.PasteSnapshot(board)!
    precondition(board.setData(Data([42]), forType: CaptureRedactions.pasteboardType))
    precondition(!snapshot.unchanged(on: board))
    let orphan = string("No raster")
    precondition(masks.write(to: orphan))
    let count = model.files.count
    precondition(!paste([image(png), orphan]) && model.files.count == count)
    precondition(CommandInput.read(board) == nil)

    // A local image can be advertised as public.url and a bare PNG.
    // Commands and pins must honor the same file masks as direct paste.
    let protected = root.appendingPathComponent("masked\u{200b} name.png")
    try png.write(to: protected)
    try masks.store(on: protected)
    for type in [NSPasteboard.PasteboardType.URL, .fileURL] {
      let both = image(png)
      precondition(both.setString(protected.absoluteString, forType: type))
      precondition(paste([both]) && model.files.contains(protected))
      guard case .files(let files, _) = CommandInput.read(board) else {
        preconditionFailure("A raster preview must not discard file exclusions")
      }
      precondition(files == [protected])
      let pin = PinnedPictures.clipboardImage(board)!
      precondition(CaptureRedactions.of(pin).savedBoxes == boxes)
    }

    let local = image(png)
    precondition(local.setString("file://LOCALHOST" + protected.absoluteString.dropFirst(7), forType: .URL))
    precondition(paste([local]))
    precondition(CaptureRedactions.of(PinnedPictures.clipboardImage(board)!).savedBoxes == boxes)
    let port = image(png)
    precondition(port.setString("file://localhost:123" + protected.absoluteString.dropFirst(7), forType: .URL))
    precondition(!paste([port]) && CommandInput.read(board) == nil && PinnedPictures.clipboardImage(board) == nil)
    let path = String(protected.absoluteString.dropFirst(7))
    let revision = model.entries.map(\.searchRevision)
    for raw in ["file:relative.png", "file://localhost:" + path, "file://user@localhost" + path,
                "file://server" + path, "file://" + path + "?alt", "file://" + path + "#alt",
                "file:///tmp/%00image.png", "file:///tmp/%2fimage.png", "file:////tmp/image.png"] {
      for type in [NSPasteboard.PasteboardType.fileURL, .URL] {
        let item = image(png)
        precondition(item.setString(raw, forType: type))
        precondition(!paste([item]) && CommandInput.read(board) == nil && PinnedPictures.clipboardImage(board) == nil)
      }
      precondition(!paste([a as NSURL, string(raw, .fileURL)]) && CommandInput.read(board) == nil)
      precondition(model.entries.map(\.searchRevision) == revision)
    }
    let literal = root.appendingPathComponent("文件 #?%00%2F.png")
    try png.write(to: literal)
    try masks.store(on: literal)
    precondition(paste([literal as NSURL]))
    guard case .files(let files, _) = CommandInput.read(board) else { preconditionFailure() }
    precondition(files == [literal] && CaptureRedactions.of(PinnedPictures.clipboardImage(board)!).savedBoxes == boxes)
    print("PASS · paste, pin and commands reject ambiguous or reordered file URLs and preserve escaped filenames")
    for prefix in [" file:", "\u{200B}file:", "f\u{200C}ile:", "fi\tle:"] {
      let suspect = image(png)
      precondition(suspect.setString(prefix + protected.absoluteString.dropFirst(5), forType: .URL))
      precondition(!paste([suspect]) && CommandInput.read(board) == nil)
      precondition(PinnedPictures.clipboardImage(board) == nil)
    }

    func protectedItem() -> NSPasteboardItem {
      let item = image(png)
      precondition(masks.write(to: item))
      return item
    }
    precondition(paste([image(png), protectedItem()]))
    precondition(CaptureRedactions.of(PinnedPictures.clipboardImage(board)!).isEmpty)
    precondition(paste([string("标题"), protectedItem()]))
    precondition(CaptureRedactions.of(PinnedPictures.clipboardImage(board)!).savedBoxes == boxes)
    precondition(paste([protectedItem()]))
    let old = Model.PasteSnapshot(board)!
    let generation = board.changeCount
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
    let alternate = NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
    precondition(board.setData(alternate, forType: .png) && board.changeCount == generation)
    precondition(!old.unchanged(on: board))

    let rotated = root.appendingPathComponent("rotated.jpg")
    let jpeg = CGImageDestinationCreateWithURL(rotated as CFURL, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(jpeg, ctx.makeImage()!, [kCGImagePropertyOrientation: 6] as CFDictionary)
    precondition(CGImageDestinationFinalize(jpeg))
    try masks.store(on: rotated)
    precondition(paste([rotated as NSURL]))
    let rotatedPin = PinnedPictures.clipboardImage(board)!
    precondition(CaptureRedactions.of(rotatedPin).savedBoxes == CaptureRedactions.excludeAll.savedBoxes)
    print("PASS · file URL previews, per-item pin masks, rotated pins and in-place raster replacement")
    print("PASS · direct paste and command OCR keep per-image masks, reject marker changes and block corrupt exclusions")
    print("PASS · Finder, multiple images and text, mixed items, alternate representations and rollback")
  }
}
