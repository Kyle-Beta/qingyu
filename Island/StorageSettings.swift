import SwiftUI
import UniformTypeIdentifiers

struct StorageSettings: View {
  @ObservedObject var model: Model
  @State private var usage: [String: Int64] = [:]
  @State private var refresh = 0
  @State private var message = ""
  @State private var pending: SettingsStore?
  @State private var confirm = false
  private static let root = URL.applicationSupportDirectory.appendingPathComponent(
    "local.kyle.DropIsland")

  nonisolated private static func measure(_ directory: URL) -> Int64? {
    let fm = FileManager.default
    guard fm.fileExists(atPath: directory.path) else { return 0 }
    do {
      let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
      guard try directory.resourceValues(forKeys: keys).isSymbolicLink == false else { return nil }
      let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
      return try files.reduce(Int64(0)) { count, url in
        let info = try url.resourceValues(forKeys: keys)
        guard info.isRegularFile == true, info.isSymbolicLink == false else { return count }
        return count + Int64(info.fileSize ?? 0)
      }
    } catch { return nil }
  }

  private func exportProfile() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "Islet.json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try JSONEncoder().encode(model.profile).write(to: url, options: .atomic)
      message = "已导出配置。"
    } catch { message = error.localizedDescription }
  }

  private func importProfile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let file = try FileHandle(forReadingFrom: url)
      defer { try? file.close() }
      guard let data = try file.read(upToCount: 65537), data.count <= 65536 else {
        throw CocoaError(.fileReadCorruptFile)
      }
      pending = try SettingsStore.decode(data)
      confirm = true
    } catch { message = "无法导入，请选择有效的 Islet 配置文件。" }
  }

  var body: some View {
    Section("本机恢复数据") {
      storageRow("暂存文件与草稿副本", "Shelf", model.restoreShelf)
      storageRow("剪贴板加密备份", "Clipboard", model.backupClips)
      HStack {
        Button("刷新占用") { refresh += 1 }
        Button("在 Finder 中查看") { NSWorkspace.shared.open(Self.root) }
          .disabled(!FileManager.default.fileExists(atPath: Self.root.path))
      }
      Text("仅统计恢复目录中的文件，不含原件或导出文件。可在「通用」和「剪贴板」分别管理恢复副本。")
        .foregroundStyle(.secondary)
    }.task(id: refresh) {
      let root = Self.root
      let values = await Task.detached(priority: .utility) {
        var totals = [String: Int64]()
        for name in ["Shelf", "Clipboard"] {
          totals[name] = Self.measure(root.appendingPathComponent(name)) ?? -1
        }
        return totals
      }.value
      if !Task.isCancelled { usage = values }
    }
    Section("预览缓存") {
      let clips =
        model.clipState?.history.items.filter { $0.isImagePreview }.compactMap(\.thumbnail) ?? []
      let images = Array(model.previews.values) + clips
      let estimated = images.reduce(Int64(0)) { $0 + Int64($1.size.width * $1.size.height * 4) }
      LabeledContent(
        "缩略图内存估算", value: ByteCountFormatter.string(fromByteCount: estimated, countStyle: .memory))
      Button("清理缩略图缓存") {
        model.previews.removeAll()
        model.clipState?.history.releaseThumbnails()
        refresh += 1
      }.disabled(images.isEmpty)
      Text("重新查看时按需生成，不删除历史、暂存文件或恢复副本。").foregroundStyle(.secondary)
    }
    Section("界面与操作配置") {
      Text("包含布局、场景、模块、分来源声音、拖拽和快捷键组合。不会更改快捷键开关、隐私设置、文件路径或历史记录。")
        .foregroundStyle(.secondary)
      HStack {
        Button("导出配置…", action: exportProfile)
        Button("导入配置…", action: importProfile)
        Spacer()
        Button("恢复默认配置…") {
          pending = nil
          confirm = true
        }
      }
      if !message.isEmpty { Text(message) }
    }.alert(pending == nil ? "恢复默认配置？" : "导入配置？", isPresented: $confirm) {
      Button("取消", role: .cancel) {}
      Button("应用") {
        model.profile = pending ?? SettingsStore()
        message = "已应用配置。"
      }
    } message: {
      Text("将替换当前界面和操作偏好，保留所有暂存内容与剪贴板记录。")
    }
  }

  private func storageRow(_ label: String, _ key: String, _ enabled: Bool) -> some View {
    LabeledContent(label) {
      Text(enabled ? "已开启" : "已关闭").foregroundStyle(.secondary)
      if let bytes = usage[key] {
        Text(
          bytes < 0 ? "无法读取" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
      } else {
        ProgressView().controlSize(.small)
      }
    }
  }
}
