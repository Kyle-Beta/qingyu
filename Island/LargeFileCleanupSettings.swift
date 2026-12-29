import SwiftUI

struct LargeFileCleanupSettings: View {
  private enum ResultKind: String, CaseIterable, Identifiable {
    case folders = "大文件夹"
    case files = "大文件"
    var id: Self { self }
  }
  @State private var resultKind: ResultKind = .folders
  @State private var minimumMB: Int64 = 100
  @State private var folder: URL?
  @State private var previousFolders: [LargeFileCleanup.Scan] = []
  @State private var directOnly = true
  @State private var inspected = 0
  @State private var restoredSnapshot = false
  @State private var scan: LargeFileCleanup.Scan?
  @State private var selected: Set<String> = []
  @State private var deselectedCount = 0
  @State private var outcome: LargeFileCleanup.Outcome?
  @State private var worker: Task<LargeFileCleanup.Scan, Error>?
  @State private var searchID = UUID()
  @State private var busy = false
  @State private var moving = false
  @State private var confirmTrash = false
  @State private var message = ""
  private var visibleScan: LargeFileCleanup.Scan? {
    scan?.filtered(minimumBytes: minimumMB * 1_000_000, directOnly: directOnly)
  }
  private func title(_ kind: ResultKind, in result: LargeFileCleanup.Scan?) -> String {
    guard let result else { return kind.rawValue }
    let count = kind == .files ? result.files.count : result.folders.count
    let limited = kind == .files ? result.fileResultsLimited : result.folderResultsLimited
    let retained = kind == .files && !selected.isEmpty ? " · 已选 \(selected.count)" : ""
    return "\(kind.rawValue)  \(count)" + (limited ? "+" : "") + retained
  }
  private func size(_ bytes: Int64) -> String {
    bytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  @State private var capacity: DiskCapacity?

  var body: some View {
    let result = visibleScan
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
        if result == nil {
          HStack {
            Label("磁盘空间分析", systemImage: "doc.text.magnifyingglass").font(.headline)
            Spacer()
            Text("仅扫描本地文件夹").font(.caption).foregroundStyle(.secondary)
          }
        }
        HStack {
          if !previousFolders.isEmpty {
            Button {
              if let previous = previousFolders.popLast() {
                resetResults()
                folder = previous.root
                scan = previous
                restoredSnapshot = true
              }
            } label: { Image(systemName: "chevron.left") }
              .buttonStyle(.borderless).help("返回上一级分析").accessibilityLabel("返回上一级分析")
          }
          Image(systemName: "folder.fill").foregroundStyle(.tint)
          Text(folder?.path ?? "尚未选择文件夹")
            .foregroundStyle(folder == nil ? .secondary : .primary)
            .lineLimit(1).truncationMode(.middle).help(folder?.path ?? "请选择要分析的文件夹")
          Spacer(minLength: 0)
          if folder != .homeDirectory {
            Button("个人主目录") {
              previousFolders.removeAll()
              folder = .homeDirectory
              resetResults()
            }
          }
          if folder == nil {
            Button("选择文件夹…", action: chooseFolder).buttonStyle(.borderedProminent)
          } else {
            Button("更换文件夹…", action: chooseFolder)
          }
        }
        .disabled(busy || moving)
        Divider()
        Picker("分析结果", selection: $resultKind) {
          ForEach(ResultKind.allCases) { kind in Text(title(kind, in: result)).tag(kind) }
        }
        .labelsHidden().pickerStyle(.segmented).frame(maxWidth: .infinity)
        .disabled(moving)
        HStack {
          Text("最小占用")
          Picker("最小占用", selection: $minimumMB) {
            Text("100 MB").tag(Int64(100))
            Text("500 MB").tag(Int64(500))
            Text("1 GB").tag(Int64(1000))
          }
          .labelsHidden().pickerStyle(.segmented).frame(width: 190)
          .disabled(busy || moving)
          .onChange(of: minimumMB) {
            let retained = visibleScan?.selection(selected).ids ?? []
            deselectedCount = selected.count - retained.count
            selected = retained
          }
          Spacer(minLength: 4)
          if busy {
            Button("取消分析", action: cancel)
          } else {
            Button(scan == nil && outcome == nil ? "开始分析" : "重新分析") {
              if let folder { start(folder) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(folder == nil || moving)
          }
        }
        if deselectedCount > 0 {
          Text("已取消勾选 \(deselectedCount) 个低于最小占用的文件")
            .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .padding(result == nil ? 14 : 10)
      .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
      if let outcome {
        trashResults(outcome)
      } else if let scan = result, resultKind == .folders {
        folderResults(scan)
      } else if let scan = result, resultKind == .files, !scan.files.isEmpty {
        results(scan)
      } else {
        VStack(spacing: 8) {
          if busy {
            ProgressView().controlSize(.small)
            Text("正在分析文件大小和文件夹占用…").font(.headline)
            Text("已检查 \(inspected) 项").font(.caption).foregroundStyle(.secondary).monospacedDigit()
              .accessibilityLabel("已检查 \(inspected) 项")
          } else {
            Image(systemName: scan == nil ? "magnifyingglass.circle" : "checkmark.circle")
              .font(.system(size: 30)).foregroundStyle(.secondary)
            Text(scan != nil ? "没有找到符合条件的\(resultKind.rawValue)" : (message.isEmpty ? (folder == nil ? "选择文件夹，分析磁盘空间" : "点击「开始分析」查看结果") : message))
              .font(.headline)
            if let result {
              Text(status(result))
                .font(.caption).foregroundStyle(.secondary)
            }
          }
          Text("跳过隐藏文件、受保护目录、应用包、硬链接和符号链接。\n文件夹分析只读；大文件须勾选确认后才能移到废纸篓。")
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
      if let result {
        let choice = result.selection(selected)
        Text("将所选 \(choice.ids.count) 个文件（\(size(choice.bytes))）移入废纸篓，不会永久删除。文件若在扫描后变化，将跳过。")
      }
    }
    .onDisappear { cancel() }
  }

  @ViewBuilder
  private func folderResults(_ scan: LargeFileCleanup.Scan) -> some View {
    HStack {
      Picker("目录范围", selection: $directOnly) {
        Text("当前层级").tag(true)
        Text("全部子目录").tag(false)
      }
      .labelsHidden().pickerStyle(.segmented).frame(width: 200)
      Spacer()
      Text(scan.folderResultsLimited ? "仅显示占用最大的 \(scan.folders.count) 个文件夹" : "按占用从大到小排序")
        .font(.caption).foregroundStyle(.secondary)
    }
    VStack(alignment: .leading, spacing: 3) {
      Text("已检查 \(scan.inspected) 项 · 文件占用约 \(size(scan.allocatedBytes))" + (restoredSnapshot ? " · 上次分析快照" : ""))
      if scan.traversalPartial {
        Text("部分目录未扫完，请缩小范围或检查权限。")
      }
    }
    .font(.caption).foregroundStyle(.secondary)
    if scan.folders.isEmpty {
      VStack(spacing: 8) {
        Image(systemName: "folder").font(.system(size: 28)).foregroundStyle(.secondary)
        Text("没有符合条件的大文件夹").font(.headline)
        if !scan.files.isEmpty {
          Button("查看大文件") { resultKind = .files }
        } else {
          Text(minimumMB > 100 ? "可降低最小占用或更换文件夹。" : "可更换文件夹重新分析。")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 0) {
          ForEach(scan.folders) { item in
            HStack(spacing: 10) {
              Image(systemName: "folder.fill").foregroundStyle(.tint)
              VStack(alignment: .leading, spacing: 3) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                Text(item.id + " · \(item.fileCount) 个文件" + (item.partial ? " · 部分结果" : ""))
                  .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
              }
              .help(item.url(in: scan.root).path)
              Spacer()
              VStack(alignment: .trailing, spacing: 4) {
                Text("约 " + size(item.allocatedBytes))
                  .fixedSize().monospacedDigit().foregroundStyle(.secondary)
                if scan.allocatedBytes > 0 {
                  ProgressView(value: min(1, Double(item.allocatedBytes) / Double(scan.allocatedBytes)))
                    .frame(width: 78).accessibilityLabel("占已扫描空间比例")
                }
              }
              Button {
                NSWorkspace.shared.activateFileViewerSelecting([item.url(in: scan.root)])
              } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless).help("在访达中显示").accessibilityLabel("在访达中显示")
              Button {
                let url = item.url(in: scan.root)
                if let current = self.scan {
                  previousFolders.append(current)
                  if previousFolders.count > 16 { previousFolders.removeFirst() }
                }
                folder = url
                start(url)
              } label: { Image(systemName: "chevron.right") }
                .buttonStyle(.borderless).help("深入分析此文件夹").accessibilityLabel("深入分析此文件夹")
            }
            .padding(.vertical, 7)
            Divider()
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    Text("文件夹只读，包含子目录和小文件。父子目录或 APFS 共享空间可能重复计入。")
      .font(.caption).foregroundStyle(.secondary)
      .help("按普通文件的分配空间估算，跳过隐藏项、受保护目录、应用包和链接。")
  }

  @ViewBuilder
  private func results(_ scan: LargeFileCleanup.Scan) -> some View {
    let choice = scan.selection(selected)
    let allSelected = choice.ids.count == scan.files.count
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        Text(scan.fileResultsLimited ? "仅显示最大的 \(scan.files.count) 个文件" : "找到 \(scan.files.count) 个大文件").font(.headline)
        Text(status(scan) + (restoredSnapshot ? " 上次分析快照，可重新分析刷新。" : "")).foregroundStyle(.secondary).font(.caption)
      }
      Spacer()
      Button(allSelected ? "取消全选" : "全选") {
        deselectedCount = 0
        selected = allSelected ? [] : Set(scan.files.map(\.id))
      }
      .disabled(moving)
    }
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(scan.files) { file in
          HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { selected.contains(file.id) }, set: {
              deselectedCount = 0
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
      Text(choice.ids.isEmpty ? "请勾选要清理的文件" : "已选 \(choice.ids.count) 项 · \(size(choice.bytes))")
        .foregroundStyle(.secondary)
      Spacer()
      Button("移到废纸篓…", role: .destructive) { confirmTrash = true }
        .disabled(choice.ids.isEmpty || moving)
      if moving { ProgressView().controlSize(.small) }
    }
    Text("按文件逻辑大小统计。清空废纸篓后才会释放空间。")
      .font(.caption).foregroundStyle(.secondary)
  }

  private func trashResults(_ result: LargeFileCleanup.Outcome) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Label("已移入废纸篓 \(result.moved) 项" + (result.failed > 0 ? " · 未移入 \(result.failed) 项" : ""),
            systemImage: result.failed > 0 ? "exclamationmark.triangle" : "checkmark.circle")
        .font(.headline)
      Text("重新分析可查看当前文件。清空废纸篓后才会释放空间。")
        .font(.caption).foregroundStyle(.secondary)
      if !result.skipped.isEmpty {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(result.skipped) { item in
              Divider()
              HStack {
                VStack(alignment: .leading, spacing: 3) {
                  Text(item.id).lineLimit(1).truncationMode(.middle).help(item.id)
                  Text(item.reason).font(.caption).foregroundStyle(.secondary)
                }
                .textSelection(.enabled)
                Spacer()
                if let url = item.revealURL {
                  Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                  } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless).help("在访达中显示").accessibilityLabel("在访达中显示")
                }
              }
            }
          }
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  private func status(_ result: LargeFileCleanup.Scan) -> String {
    "已检查 \(result.inspected) 项。" + (result.traversalPartial ? " 部分目录未扫完，请缩小范围或检查权限。" : "")
  }
  private func resetResults() {
    restoredSnapshot = false
    inspected = 0
    scan = nil
    selected.removeAll()
    deselectedCount = 0
    outcome = nil
    message = ""
  }

  private func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.resolvesAliases = false
    panel.prompt = "选择文件夹"
    panel.message = "选择要分析的本地文件夹，不会自动删除文件。"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    guard url != folder else { return }
    previousFolders.removeAll()
    folder = url
    resetResults()
  }
  private func start(_ url: URL) {
    cancel()
    resetResults()
    busy = true
    let id = UUID()
    searchID = id
    // Always retain results down to the smallest supported threshold.
    // The buffered stream avoids queuing UI updates during fast scans.
    let (updates, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let task = Task.detached(priority: .utility) {
      defer { continuation.finish() }
      return try LargeFileCleanup.scan(url, minimumBytes: 100_000_000, progress: { continuation.yield($0) })
    }
    worker = task
    Task { @MainActor in
      for await count in updates {
        guard searchID == id, busy else { return }
        inspected = count
      }
    }
    Task { @MainActor in
      defer { if searchID == id { busy = false; worker = nil } }
      do {
        let result = try await task.value
        guard searchID == id else { return }
        scan = result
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
    guard resultKind == .files, let scan = visibleScan, !moving else { return }
    let ids = scan.selection(selected).ids
    guard !ids.isEmpty else { return }
    moving = true
    Task { @MainActor in
      let result = await Task.detached(priority: .utility) {
        LargeFileCleanup.moveToTrash(scan, selected: ids)
      }.value
      moving = false
      // Earlier directory snapshots may have included moved files.
      previousFolders.removeAll()
      resetResults()
      outcome = result
    }
  }
}
