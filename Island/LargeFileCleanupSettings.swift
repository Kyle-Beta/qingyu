import SwiftUI

struct LargeFileCleanupSettings: View {
  @State private var minimumMB: Int64 = 100
  @State private var folder: URL?
  @State private var scan: LargeFileCleanup.Scan?
  @State private var selected: Set<String> = []
  @State private var worker: Task<LargeFileCleanup.Scan, Error>?
  @State private var searchID = UUID()
  @State private var busy = false
  @State private var moving = false
  @State private var confirmTrash = false
  @State private var message = ""
  private var requestedFiles: [LargeFileCleanup.File] {
    scan?.files.filter { selected.contains($0.id) } ?? []
  }
  private var selectedBytes: Int64 {
    requestedFiles.reduce(Int64(0)) { total, file in
      let (sum, overflow) = total.addingReportingOverflow(file.size)
      return overflow ? Int64.max : sum
    }
  }
  private func size(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  var body: some View {
    Section("大文件清理") {
      Text("仅扫描你主动选择的本地文件夹，跳过隐藏文件、系统目录、应用包和符号链接。文件不会自动删除。")
        .foregroundStyle(.secondary)
      HStack {
        Button("选择文件夹…") { chooseFolder() }
          .disabled(busy || moving)
        Picker("最小文件大小", selection: $minimumMB) {
          Text("100 MB").tag(Int64(100))
          Text("500 MB").tag(Int64(500))
          Text("1 GB").tag(Int64(1000))
        }
        .fixedSize()
        .disabled(busy || moving)
        Button("扫描") { if let folder { start(folder) } }
          .disabled(folder == nil || busy || moving)
        if busy {
          ProgressView().controlSize(.small)
          Button("取消") { cancel() }
        }
      }
      .onChange(of: minimumMB) { _, _ in scan = nil; selected.removeAll(); message = "" }
      if let folder {
        Text(folder.path).font(.caption).foregroundStyle(.secondary)
          .textSelection(.enabled)
      }
      if let scan, !scan.files.isEmpty {
        HStack {
          Text("找到 \(scan.files.count) 个大文件")
          Spacer()
          Button("全选") { selected = Set(scan.files.map(\.id)) }
          Button("取消选择") { selected.removeAll() }
        }
        .disabled(moving)
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(scan.files) { file in
              HStack(spacing: 10) {
                Toggle(isOn: Binding(get: { selected.contains(file.id) }, set: {
                  if $0 { selected.insert(file.id) } else { selected.remove(file.id) }
                })) {
                  VStack(alignment: .leading, spacing: 3) {
                    Text(file.name).lineLimit(1).help(file.id)
                    Text(file.id).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                      .help(file.url(in: scan.root).path)
                  }
                }
                .toggleStyle(.checkbox)
                Spacer()
                Text(size(file.size)).monospacedDigit().foregroundStyle(.secondary)
                Button {
                  NSWorkspace.shared.activateFileViewerSelecting([file.url(in: scan.root)])
                } label: {
                  Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("在 Finder 中显示")
              }
              .padding(.vertical, 5)
              Divider()
            }
          }
        }
        .frame(maxHeight: 250)
        .disabled(moving)
        HStack {
          Text("已选 \(selected.count) 项 · \(size(selectedBytes))")
            .foregroundStyle(.secondary)
          Spacer()
          Button("移到废纸篓…", role: .destructive) { confirmTrash = true }
            .disabled(selected.isEmpty || moving)
          if moving { ProgressView().controlSize(.small) }
        }
        Text("显示的是文件逻辑大小；移入废纸篓不会立即释放磁盘空间。")
          .font(.caption).foregroundStyle(.secondary)
      }
      if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
    }
    .alert("确认移到废纸篓？", isPresented: $confirmTrash) {
      Button("取消", role: .cancel) {}
      Button("移到废纸篓", role: .destructive) { trashSelected() }
    } message: {
      Text("将所选 \(selected.count) 个文件（\(size(selectedBytes))）移入废纸篓，不会永久删除。文件若在扫描后变化，将跳过。")
    }
    .onDisappear { cancel() }
  }

  private func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.resolvesAliases = false
    panel.prompt = "扫描"
    panel.message = "选择要检查的大文件目录，不会自动删除文件。"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    start(url)
  }
  private func start(_ url: URL) {
    cancel()
    folder = url
    scan = nil
    selected.removeAll()
    message = ""
    busy = true
    let id = UUID()
    searchID = id
    let minimum = minimumMB * 1_000_000
    let task = Task.detached(priority: .utility) {
      try LargeFileCleanup.scan(url, minimumBytes: minimum)
    }
    worker = task
    Task { @MainActor in
      defer { if searchID == id { busy = false; worker = nil } }
      do {
        let result = try await task.value
        guard searchID == id else { return }
        scan = result
        message = "已检查 \(result.inspected) 项。" + (result.files.isEmpty ? " 没有找到符合条件的大文件。" : "")
          + (result.truncated ? " 受时间、权限或结果数量限制，仅显示部分结果。" : "")
      } catch {
        guard searchID == id else { return }
        message = error.localizedDescription
      }
    }
  }
  private func cancel() {
    worker?.cancel()
    worker = nil
    searchID = UUID()
    if busy { message = "已取消扫描。" }
    busy = false
  }
  private func trashSelected() {
    guard let scan, !selected.isEmpty, !moving else { return }
    let ids = selected
    moving = true
    Task { @MainActor in
      let result = await Task.detached(priority: .utility) {
        LargeFileCleanup.moveToTrash(scan, selected: ids)
      }.value
      moving = false
      self.scan = nil
      selected.removeAll()
      message = "已移入废纸篓 \(result.moved) 项，跳过或失败 \(result.failed) 项。请重新扫描以查看当前文件。"
    }
  }
}
