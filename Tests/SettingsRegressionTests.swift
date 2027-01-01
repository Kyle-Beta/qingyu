import SwiftUI

@MainActor
enum SettingsRegressionTests {
  static func run(_ desktop: Desktop) throws {
    let primary = SettingsPane.sidebarItems(matching: "")
    precondition(primary.map(\.title) == [
      "通用", "外观与布局", "菜单与工具栏", "快捷键", "统一搜索",
      "剪贴板", "截图与贴图", "拖拽与文件", "场景与提醒", "隐私与存储", "关于与诊断",
    ])
    precondition(SettingsPane.sidebarItems(matching: " \n ") == primary)
    let tabs = SettingsPane.groups.flatMap { $0 }
    precondition(Set(tabs).count == tabs.count)
    let state = PreferencesState()
    for pane in SettingsPane.allCases {
      precondition(primary.contains(pane.root))
      precondition(tabs.contains(pane) == (pane.parent == nil))
      precondition(pane.tabs.contains(pane.parent ?? pane))
      let commands = PaletteItem.catalog.filter { $0.route == .settings(pane) }
      precondition(commands.count == 1 && commands[0].id == "设置 · " + pane.rawValue)
      precondition(SettingsPane.sidebarItems(matching: pane.rawValue).first == pane)
      state.query = pane.rawValue
      state.pane = pane
      precondition(state.selection == pane)
      state.query = ""
      precondition(state.pane == pane && state.selection == pane.root)
    }
    let old: [String: SettingsPane] = [
      "菜单栏": .statusMenu, "命令面板": .commands, "拖拽与导出": .drag,
      "自动整理": .organizer, "隐私与权限": .permissions, "数据与存储": .data,
      "上手与诊断": .guide, "关于": .about, "网页接入": .web, "窗口分屏": .split,
    ]
    for (name, pane) in old {
      precondition(SettingsPane(rawValue: name) == pane)
      let hits = PaletteItem.search(PaletteItem.catalog, query: name, pinyin: false, preferred: [])
      precondition(hits.contains { $0.id == "设置 · " + name && $0.route == .settings(pane) })
    }
    for (query, pane) in [
      (" API Key ", SettingsPane.aiService), ("工具栏", .toolbar), ("网页提醒", .web),
      ("导出配置", .configuration), ("分屏", .split), ("内存清理", .data),
      ("磁盘清理", .disk), ("终端更新", .about), ("文件整理", .organizer),
      ("截图", .capture), ("贴图", .capture), ("系统截图", .capture), ("OCR", .capture),
    ] {
      precondition(SettingsPane.sidebarItems(matching: query).first == pane, query)
      state.query = query
      state.navigate(to: pane)
      precondition(!state.filtering && state.selection == pane.root && state.pane == pane)
    }
    precondition(SettingsPane.disk.parent == .data && SettingsPane.disk.root == .permissions)
    precondition(SettingsPane.configuration.parent == .data && SettingsPane.web.parent == .modes)
    precondition(SettingsPane.aiService.parent == .commands && SettingsPane.guide.root == .about)
    print("PASS · screenshot settings, every secondary destination, search, old links and stable command IDs")

    try checkToolbar()
    checkMenus(desktop)
  }

  private static func checkToolbar() throws {
    let tools = ToolItem.allCases
    let h = ToolbarMove.rowHeight
    var profile = SettingsStore()
    let visibility = tools.map(profile.toolVisible)
    for source in tools.indices {
      for destination in tools.indices {
        let move = ToolbarMove(source: source, count: tools.count, translation: CGFloat(destination - source) * h)!
        precondition(move.destination == destination)
        var expected = tools
        let tool = expected.remove(at: source)
        expected.insert(tool, at: destination)
        for index in tools.indices {
          let visual = index + Int(move.offset(at: index) / h)
          precondition(expected[visual] == tools[index])
        }
        precondition((profile.reordering(tools[source], to: destination) ?? tools) == expected)
        precondition(profile.order == tools)
      }
    }
    precondition(ToolbarMove(source: 1, count: tools.count, translation: h * 0.49)?.destination == 1)
    precondition(ToolbarMove(source: 3, count: tools.count, translation: -999)?.destination == 0)
    precondition(ToolbarMove(source: 3, count: tools.count, translation: 999)?.destination == tools.count - 1)
    precondition(ToolbarMove(source: 0, count: 0, translation: 0) == nil)
    precondition(profile.reordering(.search, to: tools.count) == nil)
    profile.order = profile.reordering(.search, to: 3)!
    let restored = try SettingsStore.decode(JSONEncoder().encode(profile))
    precondition(restored.order[3] == .search && tools.map(restored.toolVisible) == visibility)
    profile.showToolbar = false
    precondition(profile.reordering(.camera, to: 0) == nil)
    print("PASS · toolbar drag preview, all move directions, bounds, visibility and profile round trip")
  }

  private static func checkMenus(_ desktop: Desktop) {
    let model = desktop.model
    let old = model.profile
    defer { model.profile = old }
    var profile = old
    profile.statusActions = [.groups, .visibility, .restore, .closeAll, .recording, .paste]
    profile.order = Array(ToolItem.allCases.reversed())
    profile.showToolbar = false
    model.profile = profile
    let menu = desktop.statusMenu()
    let pictures = menu.item(withTitle: "贴图管理")!
    precondition(pictures.isEnabled && pictures.submenu != nil)
    let submenu = pictures.submenu!
    precondition(submenu.items.compactMap { $0.representedObject as? String }
      == StatusAction.pictureActions.map(\.rawValue))
    precondition(submenu.item(withTitle: StatusAction.groups.label.0)?.submenu != nil)
    precondition(menu.item(withTitle: StatusAction.paste.label.0) != nil)
    precondition(menu.item(withTitle: StatusAction.recording.label.0) != nil)
    SettingsReset(model: model, pane: .statusMenu).reset()
    profile.statusActions = nil
    precondition(model.profile == profile && desktop.statusMenu().item(withTitle: "贴图管理") == nil)
    profile.statusActions = [.restore]
    model.profile = profile
    SettingsReset(model: model, pane: .toolbar).reset()
    profile.resetToolbar()
    precondition(model.profile == profile)
    precondition(desktop.statusMenu().item(withTitle: "贴图管理")?.submenu?.numberOfItems == 1)
    print("PASS · picture submenu honors opt-ins, keeps recording accessible and resets only the chosen tab")
  }
}
