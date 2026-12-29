import SwiftUI

struct ArchiveSettings {
  var format = "zip"
  var level = 5
  var name = ""
  var password = ""
  var passwordSources: [URL: ArchiveTool.Source] = [:]
  var filter = true
  var selected: Set<Int> = []
  var index: [ArchiveTool.Member]?
  var secret: String? { password.isEmpty ? nil : password }
  static func basename(_ url: URL) -> String {
    var name = url.deletingPathExtension().lastPathComponent
    if name.lowercased().hasSuffix(".tar") { name = String(name.dropLast(4)) }
    while name.utf8.count > 180 { name.removeLast() }
    return name.isEmpty || name.hasPrefix(".") ? "归档" : name
  }
  func pack(_ inputs: [URL], root: URL, progress: @escaping (Double) -> Void) async throws
    -> Outcome
  {
    var base = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if base.lowercased().hasSuffix("." + format) { base.removeLast(format.count + 1) }
    guard !base.isEmpty, !base.hasPrefix("."), !base.utf8.contains(47), !base.utf8.contains(58),
      !base.utf8.contains(0), base.utf8.count <= 220
    else { throw IslandError("请缩短文件名，去掉斜杠、冒号或开头的点。") }
    let manager = FileManager.default
    try manager.createDirectory(at: root, withIntermediateDirectories: true)
    var output = root.appendingPathComponent(base + "." + format)
    var n = 2
    while manager.fileExists(atPath: output.path) {
      try Task.checkCancellation()
      output = root.appendingPathComponent(base + " (\(n))." + format)
      n += 1
    }
    let packed = try await PackTool.pack(
      inputs, output: output, format: format, level: level, password: secret, excludeJunk: filter,
      progress: progress)
    let pretty = ByteCountFormatter.string(fromByteCount: packed.size, countStyle: .file)
    var summary = "\(packed.count) 个文件 · \(pretty)" + (secret == nil ? "" : " · 已加密")
    if packed.exceedsPreviewLimit { summary += "\n超出轻屿限制，无法在此预览或解压" }
    return Outcome(files: [output], summary: summary)
  }
}

struct ArchiveView: View {
  @ObservedObject var model: Model
  let mode: Action
  @FocusState private var searchFocused: Bool

  var body: some View {
    VStack(spacing: 9) {
      HStack(spacing: 6) {
        Button {
          model.resetArchive()
        } label: {
          Label("返回", systemImage: "chevron.left")
        }.buttonStyle(.plain).frame(width: 72, alignment: .leading)
        Text(mode == .zip ? "打包 \(model.activeEntries.count) 个项目"
          : (model.activeEntries.first?.url.lastPathComponent ?? "压缩包"))
          .font(.headline).lineLimit(1).truncationMode(.middle)
          .frame(maxWidth: .infinity)
        Text(mode == .browse ? "\(model.settings.index?.count ?? 0) 项" : "")
          .monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
          .frame(width: 72, alignment: .trailing)
      }.frame(height: 24)
      if mode == .zip { pack } else { preview }
    }.frame(maxHeight: .infinity)
  }

  private func option<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
    HStack(spacing: 10) {
      Text(title).frame(width: 32, alignment: .leading)
      control().frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private var pack: some View {
    VStack(spacing: 8) {
      VStack(spacing: 10) {
        option("名称") {
          HStack(spacing: 6) {
            TextField("压缩包名称", text: $model.settings.name)
            Text("." + model.settings.format).monospaced().foregroundStyle(.secondary).fixedSize()
          }
        }
        option("格式") {
          Picker("压缩格式", selection: $model.settings.format) {
            Text("ZIP").tag("zip")
            Text("7z").tag("7z")
            Text("tar.gz").tag("tar.gz")
          }.labelsHidden().pickerStyle(.segmented).disabled(!model.settings.password.isEmpty)
        }
        option("压缩") {
          Picker("压缩级别", selection: $model.settings.level) {
            Text("快速").tag(1)
            Text("均衡").tag(5)
            Text("高压缩").tag(9)
          }.labelsHidden().pickerStyle(.segmented)
        }
        option("密码") {
          if model.settings.format == "zip" {
            SecureField("可选 · AES-256 加密内容，文件名仍可见", text: $model.settings.password)
          } else {
            Text("需要密码时请选择 ZIP").foregroundStyle(.secondary).frame(height: 26)
          }
        }
        option("") {
          Toggle("跳过 .DS_Store 等系统杂项", isOn: $model.settings.filter)
        }
      }.textFieldStyle(.roundedBorder)
      Spacer(minLength: 0)
      HStack(spacing: 8) {
        Label(model.settings.secret == nil ? "同名压缩包会自动编号，保留已有文件" : "加密 ZIP 仍显示文件名，密码不会保存",
              systemImage: "info.circle")
          .font(.caption).foregroundStyle(.secondary)
        Spacer(minLength: 0)
        Button {
          model.start(.zip)
        } label: {
          Label(model.settings.secret == nil ? "开始压缩" : "加密压缩",
                systemImage: model.settings.secret == nil ? "archivebox" : "lock")
        }.buttonStyle(.borderedProminent).fixedSize()
      }
    }
  }

  private var preview: some View {
    let members = model.settings.index ?? []
    let shown = model.query.isEmpty
      ? members : members.filter { $0.path.localizedCaseInsensitiveContains(model.query) }
    return VStack(spacing: 9) {
      HStack(spacing: 8) {
        HStack(spacing: 7) {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField("搜索包内路径", text: $model.query).textFieldStyle(.plain).focused($searchFocused)
          if !model.query.isEmpty {
            Button {
              model.query = ""
              searchFocused = true
            } label: {
              Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }.buttonStyle(.plain).accessibilityLabel("清除包内搜索")
          }
        }.padding(.horizontal, 10).frame(height: 30).shelfSurface(focused: searchFocused)
        Button("全选匹配") { model.settings.selected.formUnion(shown.map(\.id)) }
          .disabled(shown.isEmpty)
        Button("取消选择") { model.settings.selected.removeAll() }
          .disabled(model.settings.selected.isEmpty)
      }.buttonStyle(.bordered)
      ScrollView {
        LazyVStack(spacing: 2) {
          ForEach(shown) { item in memberRow(item) }
        }.padding(6)
      }.scrollHint().shelfSurface()
        .overlay {
          if shown.isEmpty {
            Text(members.isEmpty ? "没有可预览的内容" : "没有匹配项").foregroundStyle(.secondary)
          }
        }
      HStack(spacing: 10) {
        SecureField("解压密码（可选）", text: $model.settings.password).textFieldStyle(.roundedBorder)
        if model.settings.index == nil {
          Button("重新读取") { model.start(.browse) }
        } else {
          let count = model.settings.selected.count
          Button(count > 0 ? "解压所选 · \(count) 项" : "全部解压") { model.start(.unpack) }
            .disabled(members.isEmpty || (count == 0 && !model.query.isEmpty))
            .help("选中文件夹时包含其全部子项")
        }
      }.buttonStyle(.borderedProminent)
    }
  }

  private func memberRow(_ item: ArchiveTool.Member) -> some View {
    let marked = model.settings.selected.contains(item.id)
    let accent = ButtonTheme.current.color
    return Button {
      if marked {
        model.settings.selected.remove(item.id)
      } else {
        model.settings.selected.insert(item.id)
      }
    } label: {
      HStack(spacing: 8) {
        Image(systemName: marked ? "checkmark.circle.fill" : "circle")
          .foregroundStyle(marked ? accent : .secondary).frame(width: 16)
        Image(systemName: item.isDirectory ? "folder.fill" : "doc")
          .foregroundStyle(.secondary).frame(width: 16)
        Text(item.path).lineLimit(1).truncationMode(.middle)
        Spacer(minLength: 0)
        if !item.isDirectory {
          Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
            .font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
        }
      }.padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
        .background(marked ? accent.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
    }.buttonStyle(.plain).help(item.path)
      .accessibilityAddTraits(marked ? .isSelected : [])
  }
}
