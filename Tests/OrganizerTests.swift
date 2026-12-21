import Foundation

@main @MainActor
enum OrganizerTests {
  private static func waitFor(_ reason: String, _ ready: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !ready() {
      precondition(ContinuousClock.now < deadline, "等待超时 · " + reason)
      try await Task.sleep(for: .milliseconds(20))
    }
  }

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
    let organizer = Organizer(defaults: settings, settle: .milliseconds(200))
    defer { organizer.stop() }
    precondition(!organizer.enabled && !organizer.canRun)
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
    organizer.start()
    precondition(organizer.locked && !organizer.enabled)
    await organizer.confirm(["原有.pdf"])
    precondition(organizer.preview == nil && exists("文件/原有.pdf") && exists("保留.pdf"))
    await organizer.undo()
    precondition(organizer.last == nil && exists("原有.pdf") && !exists("文件/原有.pdf"))

    var notices = [Bool]()
    organizer.notify = { _, error in notices.append(error) }
    organizer.protectedPaths = { [file("暂存.pdf").standardizedFileURL.path] }
    organizer.start()
    try await waitFor("监听启动") { organizer.status.hasPrefix("监听中") }
    let restored = Organizer(defaults: settings, settle: .milliseconds(120))
    precondition(restored.folder == organizer.folder && restored.rules == rules && restored.enabled)
    organizer.setRules([])
    precondition(organizer.rules == rules)
    await organizer.scan()
    precondition(organizer.preview == nil)
    try create("暂存.pdf")
    try create("下载.pdf.crdownload")
    try create("新增.pdf")
    // Keep changing size for longer than two sampling intervals.
    let writer = try FileHandle(forWritingTo: file("新增.pdf"))
    try writer.seekToEnd()
    for _ in 0..<12 {
      try await Task.sleep(for: .milliseconds(40))
      precondition(exists("新增.pdf") && !exists("文件/新增.pdf"))
      try writer.write(contentsOf: Data([2]))
    }
    try writer.close()
    try await waitFor("稳定后自动移动") {
      !organizer.working && organizer.last?.moves.first?.name == "新增.pdf"
    }
    let bytes = try Data(contentsOf: file("文件/新增.pdf"))
    precondition(bytes.count == 13 && !exists("新增.pdf") && notices.contains(false))
    precondition(exists("暂存.pdf") && exists("下载.pdf.crdownload") && exists("无关.txt"))
    precondition(exists("原有.pdf") && exists("保留.pdf"))
    await organizer.undo()
    precondition(exists("文件/新增.pdf"), "监听中不应撤销")
    organizer.stop()
    await organizer.undo()
    precondition(exists("新增.pdf") && organizer.last == nil)
    try create("暂停期间.pdf")
    try await Task.sleep(for: .milliseconds(450))
    precondition(exists("暂停期间.pdf") && exists("新增.pdf") && !organizer.enabled)
    precondition(!Organizer(defaults: settings).enabled)

    // Simulate launching with the previously saved enabled configuration.
    defer { restored.stop() }
    restored.resume()
    try await waitFor("重启恢复监听") { restored.status.hasPrefix("监听中") }
    let empty = file("先创建后写入.pdf")
    try Data().write(to: empty)
    try await Task.sleep(for: .milliseconds(175))
    try Data([1, 2]).write(to: empty)
    try await waitFor("空文件填充后归档") { exists("文件/先创建后写入.pdf") }
    restored.processing = { true }
    try fm.moveItem(at: file("下载.pdf.crdownload"), to: file("下载.pdf"))
    try await Task.sleep(for: .milliseconds(400))
    precondition(exists("下载.pdf"))
    restored.processing = { false }
    try await waitFor("岛内任务结束") { exists("文件/下载.pdf") && !restored.working }
    precondition(exists("暂停期间.pdf") && exists("新增.pdf"))
    try fm.moveItem(at: folder, to: root.appendingPathComponent("移动后"))
    try await waitFor("监听文件夹已移动") { !restored.enabled }
    print("Organizer tests passed")
  }
}
