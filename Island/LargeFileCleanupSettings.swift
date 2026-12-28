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
    bytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  @State private var capacity: DiskCapacity?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let capacity {
        VStack(spacing: 7) {
          HStack {
            Label(folder == nil ? "主目录所在磁盘" : "所选文件夹所在磁盘", systemImage: "internaldrive")
              .fontWeight(.medium)
            Spacer()
            Text("已用 \(size(capacity.used)) / \(size(capacity.total))")
              .foregroundStyle(.secondary)
          }
          ProgressView(value: Double(capacity.used) / Double(capacity.total))
            .accessibilityLabel("磁盘已用空间")
        }
      }
      VStack(spacing: 10) {
        HStack {
          Label("大文件分析", systemImage: "doc.text.magnifyingglass").font(.headline)
          Spacer()
          Text("仅扫描本地文件夹").font(.caption).foregroundStyle(.secondary)
        }
        HStack {
          Image(systemName: "folder.fill").foregroundStyle(.tint)
          Text(folder?.path ?? "尚未选择文件夹")
            .foregroundStyle(folder == nil ? .secondary : .primary)
            .lineLimit(1).truncationMode(.middle).help(folder?.path ?? "请选择要分析的文件夹")
          Spacer(minLength: 0)
          if folder == nil {
            Button("选择文件夹…", action: chooseFolder).buttonStyle(.borderedProminent)
          } else {
            Button("更换文件夹…", action: chooseFolder)
          }
        }
        .disabled(busy || moving)
        Divider()
        HStack {
          Text("最小文件大小")
          Picker("最小文件大小", selection: $minimumMB) {
            Text("100 MB").tag(Int64(100))
            Text("500 MB").tag(Int64(500))
            Text("1 GB").tag(Int64(1000))
          }
          .labelsHidden().pickerStyle(.segmented).frame(width: 190)
          .disabled(busy || moving)
          .onChange(of: minimumMB) { resetResults() }
          Spacer(minLength: 4)
          if busy {
            Button("取消分析", action: cancel)
          } else {
            Button(scan == nil ? "开始分析" : "重新分析") {
              if let folder { start(folder) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(folder == nil || moving)
          }
        }
      }
      .padding(14)
      .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
      if let scan, !scan.files.isEmpty {
        results(scan)
      } else {
        VStack(spacing: 8) {
          if busy {
            ProgressView().controlSize(.small)
            Text("正在查找大文件…").font(.headline)
          } else {
            Image(systemName: scan == nil ? "magnifyingglass.circle" : "checkmark.circle")
              .font(.system(size: 30)).foregroundStyle(.secondary)
            Text(message.isEmpty ? (folder == nil ? "选择文件夹，查找大文件" : "点击「开始分析」查看大文件") : message)
              .font(.headline)
          }
          Text("跳过隐藏文件、系统目录、应用包和符号链接。\n只有勾选并确认后，文件才会移到废纸篓。")
            .font(.callout).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .padding(.horizontal, 22).padding(.top, 8).padding(.bottom, 16)
    .task(id: folder) {
      let url = folder ?? .homeDirectory
      capacity = nil
      let value = await Task.detached(priority: .utility) { DiskCapacity.sample(url) }.value
      if !Task.isCancelled { capacity = value }
    }
    .alert("确认移到废纸篓？", isPresented: $confirmTrash) {
      Button("取消", role: .cancel) {}
      Button("移到废纸篓", role: .destructive) { trashSelected() }
    } message: {
      Text("将所选 \(selected.count) 个文件（\(size(selectedBytes))）移入废纸篓，不会永久删除。文件若在扫描后变化，将跳过。")
    }
    .onDisappear { cancel() }
  }

  @ViewBuilder
  private func results(_ scan: LargeFileCleanup.Scan) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        Text("找到 \(scan.files.count) 个大文件").font(.headline)
        Text(message).foregroundStyle(.secondary).font(.caption)
      }
      Spacer()
      Button(selected.count == scan.files.count ? "取消全选" : "全选") {
        selected = selected.count == scan.files.count ? [] : Set(scan.files.map(\.id))
      }
      .disabled(moving)
    }
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(scan.files) { file in
          HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { selected.contains(file.id) }, set: {
              if $0 { selected.insert(file.id) } else { selected.remove(file.id) }
            })) {
              VStack(alignment: .leading, spacing: 3) {
                Text(file.name).lineLimit(1).truncationMode(.middle).help(file.id)
                Text(file.id).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                  .help(file.url(in: scan.root).path)
              }
            }
            .toggleStyle(.checkbox)
            Spacer()
            Text(size(file.size)).fixedSize().monospacedDigit().foregroundStyle(.secondary)
            Button {
              NSWorkspace.shared.activateFileViewerSelecting([file.url(in: scan.root)])
            } label: {
              Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("在访达中显示").help("在访达中显示")
          }
          .padding(.vertical, 5)
          Divider()
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .disabled(moving)
    HStack {
      Text(selected.isEmpty ? "请勾选要清理的文件" : "已选 \(selected.count) 项 · \(size(selectedBytes))")
        .foregroundStyle(.secondary)
      Spacer()
      Button("移到废纸篓…", role: .destructive) { confirmTrash = true }
        .disabled(selected.isEmpty || moving)
      if moving { ProgressView().controlSize(.small) }
    }
    Text("按文件逻辑大小统计。清空废纸篓后才会释放空间。")
      .font(.caption).foregroundStyle(.secondary)
  }

  private func resetResults() {
    scan = nil
    selected.removeAll()
    message = ""
  }

  private func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.resolvesAliases = false
    panel.prompt = "选择文件夹"
    panel.message = "选择要检查的大文件目录，不会自动删除文件。"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    guard url != folder else { return }
    folder = url
    resetResults()
  }
  private func start(_ url: URL) {
    cancel()
    resetResults()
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
    if busy { message = "已取消分析。" }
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
      message = "已移入废纸篓 \(result.moved) 项，跳过或失败 \(result.failed) 项。请重新分析以查看当前文件。"
    }
  }
}
