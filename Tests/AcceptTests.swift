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
    print("PASS · Finder, multiple images and text, mixed items, alternate representations and rollback")
  }
}
