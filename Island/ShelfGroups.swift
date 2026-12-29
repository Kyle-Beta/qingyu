import SwiftUI

struct ShelfGroup {
  var entries: [Entry] = []
  var draft = ""
  var editing = false
}

extension Model {
  var hasShelfContent: Bool {
    !entries.isEmpty || !draft.isEmpty || parked.values.contains { !$0.entries.isEmpty || !$0.draft.isEmpty }
  }

  var canEditShelf: Bool {
    !busy && !renaming && !isChoosing && !sharing && !translating && archiveScreen == nil
  }
  var canSwitchGroup: Bool { canEditShelf && outcome == nil }
  func switchGroup(_ name: String, discardEmpty: Bool = false) {
    guard canSwitchGroup, !name.isEmpty, name != groupName else { return }
    if discardEmpty && entries.isEmpty && draft.isEmpty { finishClear() }
    deselectFiles()
    closePreview()
    resetArchive()
    fileSearch = nil
    var groups = parked
    let next = groups.removeValue(forKey: name) ?? ShelfGroup()
    if !discardEmpty || !entries.isEmpty || !draft.isEmpty {
      groups[groupName] = ShelfGroup(entries: entries, draft: draft, editing: editing)
    }
    groupName = name
    if !groups.isEmpty { parked = groups }
    entries = next.entries
    draft = next.draft
    if groups.isEmpty { parked = groups }
    editing = next.editing
    shelfUndo.refresh(self)
    selectedID = entries.first?.id
    hoveredID = nil
    previews.removeAll()
    error = ""
    showingLive = false
    refreshCapsule()
  }
  func newGroup() {
    let alert = NSAlert()
    alert.messageText = "新建暂存分组"
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 245, height: 24))
    field.placeholderString = "项目名称"
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    alert.addButton(withTitle: "创建")
    alert.addButton(withTitle: "取消")
    isChoosing = true
    let response = alert.runModal()
    isChoosing = false
    guard response == .alertFirstButtonReturn else { return }
    let name = String(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).prefix(30))
    guard !name.isEmpty, parked[name] == nil, name != groupName else {
      error = "请输入一个未使用的分组名称。"
      return
    }
    switchGroup(name)
  }

  var cardSize: NSSize {
    var size = profile.size.size
    // Both views of the same shelf use the same height. Resizing the NSPanel
    // on every file/draft toggle forces AppKit and SwiftUI to lay out and
    // display the new content synchronously, even though the shelf is unchanged.
    if profile.adaptive && !showingLive && archiveScreen == nil && outcome == nil && !busy {
      let rows = profile.grid ? (entries.count + 2) / 3 : entries.count
      size.height += CGFloat(min(3, max(0, rows - 3))) * 40
    }
    return size
  }
}

struct ShelfGroupMenu: View {
  @ObservedObject var model: Model
  var body: some View {
    Menu {
      ForEach(model.parked.keys.sorted(), id: \.self) { name in
        Button(name) { model.switchGroup(name) }
      }
      Divider()
      Button("新建分组…") { model.newGroup() }
      if let next = model.parked.keys.sorted().first, model.entries.isEmpty, model.draft.isEmpty, model.clearNotice.isEmpty {
        Button("移除当前空分组") { model.switchGroup(next, discardEmpty: true) }
      }
    } label: {
      Label(model.groupName, systemImage: "square.stack").lineLimit(1).truncationMode(.tail)
    }.menuStyle(.borderlessButton).disabled(!model.canSwitchGroup)
  }
}
