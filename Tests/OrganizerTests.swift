import Foundation

@main @MainActor
enum OrganizerTests {
  static func main() async throws {
    let fm = FileManager.default
    let suite = "OrganizerTests.\(UUID())"
    let settings = UserDefaults(suiteName: suite)!
    let root = fm.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
    let folder = root.appendingPathComponent("待整理", isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer {
      settings.removePersistentDomain(forName: suite)
      try? fm.removeItem(at: root)
    }
    func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    func exists(_ name: String) -> Bool { fm.fileExists(atPath: file(name).path) }
    func create(_ name: String) throws {
      try Data([1]).write(to: file(name), options: .withoutOverwriting)
    }
    let rules = [FolderRule(extensions: "pdf", destination: "文件")]
    let organizer = Organizer(defaults: settings)
    precondition(!organizer.canRun)
    organizer.choose(folder)
    organizer.setRules(rules)
    organizer.setRules([FolderRule(extensions: "pdf", destination: "..")])
    precondition(organizer.rules == rules && organizer.canRun)
    try create("原有.pdf")
    try create("保留.pdf")
    try create("无关.txt")
    await organizer.scan()
    let names = organizer.preview?.moves.map(\.name) ?? []
    precondition(Set(names) == ["原有.pdf", "保留.pdf"] && !exists("文件"))
    organizer.setRules([])
    precondition(organizer.locked && organizer.rules == rules)
    await organizer.confirm([])
    precondition(organizer.preview != nil && !exists("文件"))
    await organizer.confirm(["原有.pdf"])
    precondition(organizer.preview == nil && exists("文件/原有.pdf") && exists("保留.pdf"))
    await organizer.undo()
    precondition(organizer.last == nil && exists("原有.pdf") && !exists("文件/原有.pdf"))

    // Simulate a shelf drop between moves and during undo. Use a directory
    // alias so the live update must also refresh the protected inode set.
    let alias = root.appendingPathComponent("引用")
    try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
    for name in ["1.pdf", "2.pdf", "3.pdf"] { try create(name) }
    organizer.protectedPaths = {
      exists("文件/1.pdf") ? [alias.appendingPathComponent("3.pdf").path] : []
    }
    await organizer.scan()
    await organizer.confirm(["1.pdf", "2.pdf", "3.pdf"])
    precondition(exists("文件/1.pdf") && exists("文件/2.pdf") && exists("3.pdf"))
    organizer.protectedPaths = {
      exists("1.pdf") ? [alias.appendingPathComponent("文件/2.pdf").path] : []
    }
    await organizer.undo()
    precondition(exists("1.pdf") && exists("文件/2.pdf") && organizer.last?.moves.count == 1)
    organizer.protectedPaths = { [] }
    await organizer.undo()
    precondition(exists("2.pdf") && organizer.last == nil)
    print("PASS · organizer refreshes live references before moving or undoing each file")

    // An external process can retarget the same shelf link between moves.
    // No model change (or change to the protected path string) is required.
    let reference = root.appendingPathComponent("当前文档")
    func pointTo(_ name: String) {
      try? fm.removeItem(at: reference)
      try! fm.createSymbolicLink(at: reference, withDestinationURL: file(name))
    }
    pointTo("1.pdf")
    organizer.protectedPaths = {
      if exists("文件/2.pdf") { pointTo("3.pdf") }
      return [reference.path]
    }
    await organizer.scan()
    await organizer.confirm(["1.pdf", "2.pdf", "3.pdf"])
    precondition(exists("1.pdf") && exists("文件/2.pdf") && exists("3.pdf"))
    precondition(fm.fileExists(atPath: reference.path))
    organizer.protectedPaths = { [] }
    await organizer.undo()
    await organizer.scan()
    await organizer.confirm(["1.pdf", "2.pdf", "3.pdf"])
    pointTo("文件/1.pdf")
    organizer.protectedPaths = {
      if exists("2.pdf") { pointTo("文件/3.pdf") }
      return [reference.path]
    }
    await organizer.undo()
    precondition(exists("文件/1.pdf") && exists("2.pdf") && exists("文件/3.pdf"))
    precondition(fm.fileExists(atPath: reference.path) && organizer.last?.moves.count == 2)
    organizer.protectedPaths = { [] }
    await organizer.undo()
    precondition(organizer.last == nil)
    print("PASS · retargeting a protected link during a batch protects the new target on move and undo")

    // Old preferences may have enabled the watcher. Keep its folder and rules,
    // but require an explicit preview and selection for every batch.
    struct LegacyConfiguration: Encodable {
      let folder: URL?
      let rules: [FolderRule]
      let enabled = true
    }
    let key = "folderOrganizer.v1"
    let legacy = LegacyConfiguration(folder: organizer.folder, rules: rules)
    settings.set(try JSONEncoder().encode(legacy), forKey: key)
    let restored = Organizer(defaults: settings)
    precondition(restored.folder == organizer.folder && restored.rules == rules)
    precondition(!restored.locked && restored.status.isEmpty && restored.preview == nil)
    restored.setRules(rules)
    let saved = try JSONSerialization.jsonObject(with: settings.data(forKey: key)!) as! [String: Any]
    precondition(saved["enabled"] == nil && Organizer(defaults: settings).rules == rules)
    var notices = [Bool]()
    restored.notify = { _, error in notices.append(error) }
    try create("暂存.pdf")
    try create("下载.pdf.crdownload")
    try create("新增.pdf")
    try create("变更.pdf")
    try Data().write(to: file("空白.pdf"))
    await restored.confirm(["新增.pdf"])
    precondition(exists("新增.pdf") && notices.isEmpty)
    await restored.scan()
    let preview = Set(restored.preview!.moves.map(\.name))
    precondition(preview.contains("新增.pdf") && !preview.contains("空白.pdf"))
    precondition(!preview.contains("下载.pdf.crdownload") && !preview.contains("无关.txt"))
    restored.preview = nil
    await restored.confirm(["新增.pdf"])
    precondition(exists("新增.pdf") && notices.isEmpty)
    await restored.scan()
    try create("预览后新增.pdf")
    try Data([1, 2]).write(to: file("变更.pdf"))
    restored.protectedPaths = { [file("暂存.pdf").standardizedFileURL.path] }
    await restored.confirm(["暂存.pdf", "预览后新增.pdf", "变更.pdf", "新增.pdf"])
    precondition(exists("暂存.pdf") && exists("预览后新增.pdf") && exists("变更.pdf"))
    precondition(exists("文件/新增.pdf") && notices == [false])
    await restored.undo()
    precondition(exists("新增.pdf") && restored.last == nil)
    print("PASS · legacy rules stay manual, skipped and unconfirmed files remain in place")

    // A new shelf task interrupts the batch. Only confirmed, successful moves can be undone.
    for name in ["101.pdf", "102.pdf", "103.pdf"] { try create(name) }
    restored.processing = { exists("文件/101.pdf") }
    await restored.scan()
    await restored.confirm(["101.pdf", "102.pdf", "103.pdf"])
    restored.processing = { false }
    precondition(exists("文件/101.pdf") && exists("102.pdf") && exists("103.pdf"))
    precondition(restored.last?.moves.map(\.name) == ["101.pdf"])
    await restored.undo()
    precondition(exists("101.pdf") && restored.last == nil)
    await restored.scan()
    let movedFolder = root.appendingPathComponent("移动后")
    try fm.moveItem(at: folder, to: movedFolder)
    await restored.confirm(["101.pdf"])
    precondition(fm.fileExists(atPath: movedFolder.appendingPathComponent("101.pdf").path))
    precondition(restored.last == nil)
    print("Organizer tests passed")
  }
}
