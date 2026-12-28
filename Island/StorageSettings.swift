import Combine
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

  nonisolated static func measure(_ directory: URL) -> Int64? {
    let fm = FileManager()
    do {
      let attributes = try fm.attributesOfItem(atPath: directory.path)
      guard attributes[.type] as? FileAttributeType == .typeDirectory else { return nil }
    } catch CocoaError.fileReadNoSuchFile { return 0 }
    catch { return nil }
    do {
      let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
      let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
      return try files.reduce(Int64(0)) { count, url in
        let info = try url.resourceValues(forKeys: keys)
        guard info.isRegularFile == true, info.isSymbolicLink == false else { return count }
        guard let bytes = info.fileSize else { throw CocoaError(.fileReadUnknown) }
        return count + Int64(bytes)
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
    MemorySettings(model: model)
    Section("磁盘清理") {
      Button("打开大文件清理") { model.openDiskCleanup() }
    }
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
          bytes < 0 ? "无法读取" : bytes == 0 ? "0 KB"
            : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
      } else {
        ProgressView().controlSize(.small)
      }
    }
  }
}

private struct MemorySettings: View {
  @ObservedObject var model: Model
  @State private var windowVisible = false
  @State private var measured: UInt64?
  @State private var estimated: Int64 = 0
  @State private var thumbnailMessage = ""

  private var previewBytes: Int64 {
    func bytes(_ image: NSImage) -> Int64 { Int64(image.size.width * image.size.height * 4) }
    var size = model.previews.values.reduce(Int64(0)) { $0 + bytes($1) }
    for item in model.clipState?.history.items ?? [] where item.isImagePreview {
      if let thumbnail = item.thumbnail { size += bytes(thumbnail) }
    }
    return size
  }

  var body: some View {
    let cleanup = model.memoryCleanup
    Section {
      HStack {
        Label("轻屿占用", systemImage: "memorychip")
        Text(measured.map(MemoryCleanup.size) ?? "—").monospacedDigit()
        Button {
          measured = SystemMemory.footprint()
          estimated = previewBytes
          thumbnailMessage = ""
        } label: {
          Image(systemName: "arrow.clockwise")
        }.buttonStyle(.borderless).help("刷新内存占用").accessibilityLabel("刷新内存占用")
          .disabled(cleanup.running)
        Spacer()
        Button("内存概览") { model.openMemoryOverview() }.disabled(!model.canOpenMemoryOverview)
        if cleanup.running { ProgressView().controlSize(.small) }
        Button(cleanup.running ? "正在清理…" : "清理内存") { cleanup.start(model) }
          .buttonStyle(.borderedProminent).disabled(cleanup.running)
      }
      .memoryWindowTask(changed: { visible in
        windowVisible = visible
        if !visible { thumbnailMessage = "" }
      }) {
        measured = SystemMemory.footprint()
        estimated = previewBytes
        // Coalesce thumbnail batches without buffering copies of the images.
        let clips = model.clipState?.history.$items.dropFirst().map { _ in () }.eraseToAnyPublisher()
        let changes = model.$previews.dropFirst().map { _ in () }
          .merge(with: clips ?? Empty().eraseToAnyPublisher())
          .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
        for await _ in changes.values {
          guard windowVisible, !Task.isCancelled else { return }
          estimated = previewBytes
        }
      }
      .onChange(of: cleanup.running) {
        guard windowVisible else { return }
        thumbnailMessage = ""
        if !cleanup.running {
          measured = cleanup.last?.after
          estimated = previewBytes
        }
      }
      if let report = cleanup.last {
        VStack(alignment: .leading, spacing: 4) {
          Text("上次清理  " + report.comparison + " · " + report.summary).monospacedDigit()
          Text(report.cacheSummary).foregroundStyle(.secondary)
        }
      }
      HStack {
        Text("缩略图估算")
        Text(estimated == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: estimated, countStyle: .memory))
          .foregroundStyle(.secondary)
        Spacer()
        Button("清理缩略图缓存") {
          let count = model.releaseIdleThumbnails()
          thumbnailMessage = count > 0 ? "已清理 \(count) 张缩略图。" : "当前没有闲置的缩略图。"
          estimated = previewBytes
          let release = model.thumbnailRelease
          Task { @MainActor in
            await release?.value
            if windowVisible && !cleanup.running { measured = SystemMemory.footprint() }
          }
        }.disabled(estimated == 0 || cleanup.running)
      }
      if !thumbnailMessage.isEmpty { Text(thumbnailMessage).foregroundStyle(.secondary) }
    } header: {
      Text("内存")
    } footer: {
      Text("仅清理轻屿的空闲内存和可重建的缓存。保留正在使用的预览、草稿、历史和原文件。")
    }
  }
}
