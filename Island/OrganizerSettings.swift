import SwiftUI

struct OrganizerSettings: View {
  @ObservedObject var organizer: Organizer
  @State private var editing: FolderRule?
  @State private var confirmUndo = false

  private func choose() {
    let dialog = NSOpenPanel()
    dialog.canChooseFiles = false
    dialog.canChooseDirectories = true
    dialog.canCreateDirectories = true
    dialog.directoryURL = organizer.folder ?? .downloadsDirectory
    dialog.prompt = "选择整理位置"
    if dialog.runModal() == .OK, let folder = dialog.url { organizer.choose(folder) }
  }

  var body: some View {
    Section {
      HStack {
        Image(systemName: "folder.fill").foregroundStyle(ButtonTheme.current.color)
        if let url = organizer.folder {
          Button((url.path as NSString).abbreviatingWithTildeInPath) {
            NSWorkspace.shared.open(url)
          }.isletLink().lineLimit(1).truncationMode(.middle).help(url.path)
        } else {
          Text("未选择文件夹").foregroundStyle(.secondary)
        }
        Spacer()
        Button("选择文件夹…", action: choose).disabled(organizer.locked)
      }
      Toggle(
        "自动整理新增文件",
        isOn: Binding(
          get: { organizer.enabled }, set: { if $0 { organizer.start() } else { organizer.stop() } }
        )
      ).disabled(organizer.working || !organizer.canRun)
      HStack {
        Button {
          editing = FolderRule()
        } label: {
          Label("添加规则", systemImage: "plus")
        }
        .disabled(organizer.locked)
        Button("预览已有文件…") { Task { await organizer.scan() } }
          .disabled(!organizer.canRun || organizer.locked)
        if let last = organizer.last {
          Button("撤销上批（\(last.moves.count)）") { confirmUndo = true }
            .disabled(organizer.locked)
        }
        Spacer()
        if organizer.working { ProgressView().controlSize(.small) }
      }
      if !organizer.status.isEmpty {
        Text(organizer.status).foregroundStyle(.secondary).fixedSize(
          horizontal: false, vertical: true)
      }
    } footer: {
      Text(
        organizer.enabled
          ? "暂停自动整理后，可编辑规则、预览或撤销上批。"
          : "自动整理会把新增文件移入当前目录的子文件夹。同名跳过，子目录不扫描。")
    }
    .alert("把上批文件移回原位置？", isPresented: $confirmUndo) {
      Button("取消", role: .cancel) {}
      Button("移回") { Task { await organizer.undo() } }
    } message: {
      Text("已变化或原位置有同名文件的项目会跳过。")
    }
    .sheet(item: $organizer.preview) { batch in
      MovePreview(organizer: organizer, batch: batch)
    }

    Section {
      ForEach(organizer.rules) { rule in
        HStack(spacing: 8) {
          VStack(alignment: .leading, spacing: 2) {
            Text(rule.destination).fontWeight(.medium)
            Text(
              [rule.extensions, rule.keyword.isEmpty ? "" : "包含「\(rule.keyword)」"]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            )
            .foregroundStyle(.secondary).font(.caption)
          }.lineLimit(1)
          Spacer()
          Button {
            var list = organizer.rules
            if let index = list.firstIndex(of: rule), index > 0 {
              list.swapAt(index, index - 1)
              organizer.setRules(list)
            }
          } label: {
            Image(systemName: "arrow.up")
          }
          .disabled(organizer.rules.first == rule).help("上移规则")
          Button("编辑") { editing = rule }
        }
      }
    } header: {
      Text("移动规则 · 从上到下，首条匹配生效")
    }
    .disabled(organizer.locked)
    .sheet(item: $editing) { rule in
      RuleEditor(organizer: organizer, draft: rule)
    }
  }
}

private struct RuleEditor: View {
  @ObservedObject var organizer: Organizer
  @State var draft: FolderRule
  @Environment(\.dismiss) private var dismiss
  private var existing: Bool { organizer.rules.contains { $0.id == draft.id } }
  private var rule: FolderRule {
    FolderRule(
      id: draft.id, extensions: draft.extensions.trimmingCharacters(in: .whitespacesAndNewlines),
      keyword: draft.keyword.trimmingCharacters(in: .whitespacesAndNewlines),
      destination: draft.destination.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(existing ? "编辑移动规则" : "添加移动规则").font(.headline)
      Form {
        TextField("扩展名", text: $draft.extensions, prompt: Text("pdf, jpg, png"))
        TextField("文件名包含", text: $draft.keyword, prompt: Text("例如 发票"))
        TextField("移入子文件夹", text: $draft.destination, prompt: Text("例如 报销材料"))
      }.formStyle(.columns).textFieldStyle(.roundedBorder)
      Text("前两项至少填一项，同时填写时需全部满足。目标只填一个文件夹名，移动时会自动创建。")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        if existing {
          Button("删除规则", role: .destructive) {
            organizer.setRules(organizer.rules.filter { $0.id != rule.id })
            dismiss()
          }
        }
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("保存") {
          var list = organizer.rules
          if let i = list.firstIndex(where: { $0.id == rule.id }) {
            list[i] = rule
          } else {
            list.append(rule)
          }
          organizer.setRules(list)
          dismiss()
        }.keyboardShortcut(.defaultAction).disabled(!rule.valid)
      }
    }.padding(22).frame(width: 420)
  }
}

private struct MovePreview: View {
  @ObservedObject var organizer: Organizer
  let batch: Organizer.Batch
  @State private var selected = Set<String>()

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("整理预览").font(.headline)
        Spacer()
        Button(selected.count == batch.moves.count ? "取消全选" : "全选") {
          selected = selected.count == batch.moves.count ? [] : Set(batch.moves.map(\.name))
        }
      }
      Text(batch.folder.url.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
      List(batch.moves) { move in
        Toggle(
          isOn: Binding(
            get: { selected.contains(move.name) },
            set: {
              if $0 { selected.insert(move.name) } else { selected.remove(move.name) }
            })
        ) {
          HStack {
            Text(move.name).truncationMode(.middle)
            Spacer()
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            Text(move.destination).foregroundStyle(.secondary)
          }.lineLimit(1).help(move.target)
        }.toggleStyle(.checkbox)
      }.scrollHint().frame(height: 210)
      Text("只移动勾选项。重名、已变化或岛内使用中的文件会跳过。")
        .font(.callout).foregroundStyle(.secondary)
      HStack {
        Text("共 \(batch.moves.count) 项")
        Spacer()
        Button("取消") { organizer.preview = nil }.keyboardShortcut(.cancelAction)
        Button("移动所选（\(selected.count)）") {
          Task { await organizer.confirm(selected) }
        }.disabled(selected.isEmpty).buttonStyle(.borderedProminent)
      }
    }.padding(20).frame(width: 460)
  }
}
