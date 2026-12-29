import Darwin
import SwiftUI

struct RenameRule: Equatable {
  var prefix = "", suffix = "", find = "", replacement = ""
  var numbered = true
  var start = 1
  var base = ""
  func name(_ url: URL, index: Int) -> String {
    let ext = url.pathExtension
    var stem = url.deletingPathExtension().lastPathComponent
    if !base.isEmpty {
      stem = base
    } else if !find.isEmpty {
      stem = stem.replacingOccurrences(of: find, with: replacement)
    }
    let number = numbered ? String(format: "-%03d", start + index) : ""
    return prefix + stem + suffix + number + (ext.isEmpty ? "" : "." + ext)
  }
}

struct RenameStep: Identifiable {
  let from: URL
  let to: URL
  let stamp: Stamp?
  var warning: String?
  var id: URL { from }
  var changed: Bool { from.lastPathComponent != to.lastPathComponent }
  var reverse: Self { Self(from: to, to: from, stamp: stamp) }

  struct Stamp: Equatable {
    let device: dev_t
    let inode: ino_t
    let seconds: time_t
    let nanos: Int
    init?(_ file: URL) {
      var info = stat()
      guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
      device = info.st_dev
      inode = info.st_ino
      seconds = info.st_mtimespec.tv_sec
      nanos = info.st_mtimespec.tv_nsec
    }
  }

  static func plan(_ urls: [URL], rule: RenameRule) -> [Self] {
    var seen = Set<String>()
    return urls.enumerated().map { index, source in
      let name = rule.name(source, index: index)
      let valid =
        !name.isEmpty && !name.hasPrefix(".") && name.utf8.count <= 255 && !name.contains("/")
        && !name.contains(":") && name.rangeOfCharacter(from: .controlCharacters) == nil
      let target = valid ? source.deletingLastPathComponent().appendingPathComponent(name) : source
      var step = Self(from: source, to: target, stamp: Stamp(source))
      if !valid {
        step.warning = "名称无效或过长"
      } else if step.stamp == nil {
        step.warning = "仅支持现有普通文件"
      } else if !seen.insert(target.path.lowercased()).inserted {
        step.warning = "新名称重复"
      } else if step.changed {
        var info = stat()
        if lstat(target.path, &info) == 0 || errno != ENOENT { step.warning = "目标已存在或不可用" }
      }
      return step
    }
  }

  private func move() -> Bool {
    guard let stamp, Stamp(from) == stamp else { return false }
    return renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0
  }

  // Also return any changes that could not be rolled back after an external conflict.
  static func apply(_ steps: [Self]) -> (moved: [Self], error: String?) {
    guard steps.allSatisfy({ $0.warning == nil }) else { return ([], "请先解决预览中的冲突") }
    var moved = [Self]()
    for step in steps where step.changed {
      guard step.move() else {
        let remaining = moved.reversed().filter { !$0.reverse.move() }
        let message = remaining.isEmpty ? "未改名，文件有变化、重名或无权限" : "有 \(remaining.count) 项未能回退，请核对列表"
        return (remaining, step.from.lastPathComponent + " · " + message)
      }
      moved.append(step)
    }
    return (moved, nil)
  }
}

@MainActor
extension Model {
  var canRenameFiles: Bool { canFindFile && fileSearch == nil && !renaming }

  func applyRenames(_ steps: [RenameStep]) async -> (moved: [RenameStep], error: String?) {
    // A rename changes ctime even when the bytes and exclusions stay intact.
    // Bind unviewed images to their pre-rename source before moving them.
    let paths = Set(steps.filter(\.changed).map(\.from))
    let pending = (entries + parked.values.flatMap(\.entries)).filter {
      $0.kind == .image && paths.contains($0.url) && $0.imageSource == nil
    }
    let received = pending.map { ($0.id, $0.url, $0.imageReceivedAt, $0.receivedInode) }
    let managedRoot = scratch.standardizedFileURL.path
    let (result, bindings) = await Task.detached {
      var bindings = [UUID: CaptureRedactions.OCRSource.Identity]()
      for (id, url, time, inode) in received {
        // Renaming must not download an unmaterialized file for a thumbnail.
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_flags & UInt32(SF_DATALESS) == 0 else { continue }
        let managed = url.deletingLastPathComponent().standardizedFileURL.path == managedRoot
        do {
          let file = try CaptureRedactions.OCRSource(url, managed: managed)
          try file.validateReceived(at: time, inode: inode)
          bindings[id] = try file.identity()
        } catch { continue }
      }
      return (RenameStep.apply(steps), bindings)
    }.value
    for entry in pending where entry.imageSource == nil { entry.imageSource = bindings[entry.id] }
    syncRenamed(result.moved)
    return result
  }

  func syncRenamed(_ steps: [RenameStep]) {
    guard !steps.isEmpty else { return }
    let changes = Dictionary(uniqueKeysWithValues: steps.map { ($0.from, $0.to) })
    func renamedEntry(_ old: Entry) -> Entry {
      guard let url = changes[old.url] else { return old }
      // Preserve the association with the selected row, thumbnail and recovery copy.
      let updated = Entry(url, id: old.id)
      updated.imageSource = old.imageSource
      updated.imageReceivedAt = old.imageReceivedAt
      updated.receivedInode = old.receivedInode
      return updated
    }
    let updated = entries.map(renamedEntry)
    if let image = capture.image, let target = changes[image] { capture.renamed(to: target) }
    for key in Array(parked.keys) {
      guard var group = parked[key] else { continue }
      group.entries = group.entries.map(renamedEntry)
      parked[key] = group
    }
    entries = updated
    hoveredID = nil
  }

  func renameFiles() {
    guard canRenameFiles,
      let parent = NSApp.windows.first(where: { ($0 as? IslandPanel)?.model === self })
    else { return }
    closePreview()
    isChoosing = true
    let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    panel.title = "批量重命名"
    panel.level = .floating
    panel.isReleasedWhenClosed = false
    panel.contentViewController = NSHostingController(
      rootView: RenameEditor(model: self, urls: activeURLs) { [weak panel, weak parent] in
        if let panel { parent?.endSheet(panel) }
      })
    panel.setContentSize(NSSize(width: 600, height: 448))
    parent.beginSheet(panel) { [weak self] _ in
      self?.isChoosing = false
      self?.present()
    }
  }
}

struct RenameEditor: View {
  let model: Model
  let urls: [URL]
  var close: () -> Void = {}
  @State private var rule = RenameRule()
  @State private var preview = [RenameStep]()
  @State private var applied = [RenameStep]()
  @State private var message = ""
  @State private var ready: RenameRule?
  @State private var saving = false
  @State private var revision = 0
  private var done: Bool { !applied.isEmpty }
  private var rows: [RenameStep] { done ? applied : preview }
  private func commit(undo: Bool) {
    guard !model.renaming, !saving else { return }
    let batch = undo ? applied.map(\.reverse) : preview
    saving = true
    model.renaming = true
    Task { @MainActor in
      defer { model.renaming = false; saving = false }
      let result = await model.applyRenames(batch)
      if undo {
        let restored = Set(result.moved.map(\.from))
        applied.removeAll { restored.contains($0.to) }
      } else {
        applied = result.moved
      }
      message = result.error ?? (undo ? "已撤销改名" : "已重命名 \(applied.count) 个文件")
      ready = nil
      revision += 1
    }
  }
  private func previewRow(_ step: RenameStep) -> some View {
    HStack(spacing: 10) {
      Text(step.from.lastPathComponent)
        .frame(width: 236, alignment: .leading).help(step.from.path)
      Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
        .accessibilityHidden(true)
      if let warning = step.warning {
        Label(warning, systemImage: "exclamationmark.triangle.fill")
          .foregroundStyle(.red).help(warning)
      } else {
        Text(step.to.lastPathComponent)
          .foregroundStyle(step.changed ? Color.primary : Color.secondary)
          .help(step.to.path)
      }
      Spacer(minLength: 0)
    }
    .lineLimit(1).truncationMode(.middle)
    .padding(.horizontal, 10).frame(height: 32)
    .accessibilityElement(children: .combine)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("批量重命名").font(.title3.weight(.semibold))
        Spacer()
        Text("保留扩展名，在原位置改名").font(.callout).foregroundStyle(.secondary)
      }
      VStack(spacing: 10) {
        HStack {
          TextField("统一名称（留空保留原名）", text: $rule.base)
          TextField("前缀", text: $rule.prefix)
          TextField("后缀", text: $rule.suffix)
        }
        HStack {
          TextField("查找", text: $rule.find)
          TextField("替换为", text: $rule.replacement)
        }.disabled(!rule.base.isEmpty)
        HStack(spacing: 14) {
          Toggle("按暂存顺序编号", isOn: $rule.numbered)
          Stepper("起始 \(rule.start)", value: $rule.start, in: 0...9999)
            .monospacedDigit().disabled(!rule.numbered)
          Spacer()
        }
      }
      .textFieldStyle(.roundedBorder)
      .disabled(done || saving)
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(rows) { step in
            previewRow(step)
            if step.id != rows.last?.id { Divider().padding(.horizontal, 10) }
          }
        }.padding(.vertical, 4)
      }.scrollHint().shelfSurface().accessibilityLabel("重命名预览")
      HStack(spacing: 8) {
        Text(saving ? "正在处理…" : message.isEmpty ? "共 \(urls.count) 项 · 改名后可在此撤销" : message)
          .font(.callout).foregroundStyle(.secondary).lineLimit(2).help(message)
        Spacer(minLength: 0)
        Button(done ? "完成" : "取消") { close() }.keyboardShortcut(.cancelAction)
        if done {
          Button("撤销改名") { commit(undo: true) }
        } else {
          Button("重命名 \(preview.filter(\.changed).count) 项") { commit(undo: false) }
            .buttonStyle(.borderedProminent)
            .disabled(ready != rule || !preview.contains(where: \.changed)
              || preview.contains { $0.warning != nil })
        }
      }.disabled(saving)
    }
    .padding(20)
    .frame(width: 600, height: 448)
    .background(GlassBackdrop(radius: 0))
    .isletButtonTheme()
    .task(id: rule) { await refresh() }
    .task(id: revision) { if revision > 0 { await refresh() } }
    .onChange(of: rule) { message = "" }
  }
  private func refresh() async {
    guard !done else { return }
    let input = rule
    let files = urls
    ready = nil
    try? await Task.sleep(for: .milliseconds(120))
    guard !Task.isCancelled else { return }
    let steps = await Task.detached { RenameStep.plan(files, rule: input) }.value
    guard !Task.isCancelled, !done, rule == input else { return }
    preview = steps
    ready = input
  }
}
