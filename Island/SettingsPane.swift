import Foundation

/// Raw values are persisted in settingsPane and in starred/recent palette commands.
/// Grouping and translated titles must not change these identifiers.
enum SettingsPane: String, CaseIterable {
  case general = "通用", appearance = "外观与布局", statusMenu = "菜单栏", toolbar = "顶部工具栏"
  case shortcuts = "快捷键", split = "窗口分屏", commands = "命令面板", aiService = "配置 AI 服务"
  case clipboard = "剪贴板", capture = "截图与贴图", drag = "拖拽与导出", organizer = "自动整理", modes = "场景与提醒", web = "网页接入"
  case permissions = "隐私与权限", data = "数据与存储", disk = "磁盘清理", configuration = "界面与操作配置"
  case about = "关于", guide = "上手与诊断"

  // The first destination in each group owns the sidebar row. Only the
  // selected segment is mounted, including permission and storage checks.
  static let groups: [[Self]] = [
    [.general], [.appearance], [.statusMenu, .toolbar], [.shortcuts, .split],
    [.commands], [.clipboard], [.capture], [.drag, .organizer], [.modes],
    [.permissions, .data], [.about, .guide],
  ]
  static let primary = groups.compactMap(\.first)

  var parent: Self? {
    switch self {
    case .aiService: .commands
    case .web: .modes
    case .disk, .configuration: .data
    default: nil
    }
  }

  var tabs: [Self] {
    Self.groups.first { $0.contains(parent ?? self) } ?? [self]
  }

  var root: Self { tabs.first ?? self }

  var title: String {
    switch self {
    case .statusMenu: "菜单与工具栏"
    case .commands: "统一搜索"
    case .drag: "拖拽与文件"
    case .organizer: "文件整理"
    case .permissions: "隐私与存储"
    case .about: "关于与诊断"
    default: rawValue
    }
  }

  var tabTitle: String {
    switch self {
    case .statusMenu: "右键菜单"
    case .shortcuts: "组合键"
    case .about: "关于与更新"
    case .permissions, .drag: rawValue
    default: title
    }
  }

  var searchTerms: String { rawValue + " " + tabTitle + " " + details.1 }

  static func sidebarItems(matching query: String) -> [Self] {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return primary }
    // Prefer the specific destination to a group with a similar name.
    let matches = allCases.filter { ($0.title + " " + $0.searchTerms).localizedCaseInsensitiveContains(term) }
    func rank(_ item: Self) -> Int {
      if [item.title, item.rawValue, item.tabTitle].contains(term) { return 0 }
      if item.tabTitle.localizedCaseInsensitiveContains(term) { return 1 }
      if item.title.localizedCaseInsensitiveContains(term) { return 2 }
      return 3
    }
    return matches.sorted { rank($0) < rank($1) }
  }

  var details: (String, String) {
    switch self {
    case .statusMenu: ("menubar.rectangle", "右键菜单 图标 命令面板 剪贴板历史 选择文件 截图上岛 截屏贴图 录屏 贴图组 贴出 隐藏 恢复 关闭")
    case .general: ("gearshape", "登录启动 暂存恢复 草稿")
    case .capture: ("camera.viewfinder", "截屏 截图上岛 截屏贴图 系统截图 自动接收 识别文字 OCR 长截图 贴图组 重启恢复 相机 截图权限 截图快捷键 截图翻译")
    case .modes: ("moon", "场景 专注 演示 前台应用免打扰 提醒声音 分来源声音 试听 模块 AI 终端")
    case .guide: ("questionmark.circle", "首次使用 引导 快速上手 诊断 状态")
    case .appearance: ("rectangle.3.group", "主题 按钮主题色 石墨灰 颜色 配色 强调色 跟随系统 深色 浅色 显示器 网格 面板尺寸 按钮 胶囊 极简 悬停 全屏 高级 动画速度 尺寸 宽度 高度 位置")
    case .commands: ("magnifyingglass", "命令面板 搜索 推荐 拼音 收藏 最近使用")
    case .split: ("rectangle.split.2x1", "窗口分屏 轮盘 贴边 拖动 间距 布局 Loop Option ⌥ 触发键")
    case .shortcuts: ("keyboard", "组合键 热键 截屏贴图 截图上岛 快捷方式 剪贴板历史")
    case .drag: ("arrow.up.doc", "摇动 摇晃 唤出 保存位置 文件夹 接收 移除")
    case .clipboard: ("doc.on.clipboard", "历史 分组 备份 自动粘贴 保留时间 忽略应用 隐私 清理 容量 颜色 暂停")
    case .web: ("globe", "网页提醒 通知 接口 允许来源 高级设置")
    case .organizer: ("folder", "文件夹 规则 下载 手动 预览 移动")
    case .permissions: ("hand.raised", "辅助功能 屏幕录制 截图 截屏 授权")
    case .data: ("internaldrive", "内存概览 内存管理 内存清理 清理内存 高占用应用 退出应用 强制退出 清理轻屿缓存 memory RAM 缓存 容量 存储 备份")
    case .disk: ("internaldrive.fill", "磁盘 大文件 清理文件 硬盘 已用容量 总容量 可用空间 废纸篓 存储 disk cleanup")
    case .toolbar: ("rectangle.topthird.inset.filled", "顶部工具栏 工具栏排序 显示按钮 固定面板 更多菜单 收起面板 隔空投送 录屏 截图 相机")
    case .aiService: ("sparkles", "AI OpenAI API Key 模型 服务地址 密钥 测试连接 截图翻译")
    case .configuration: ("slider.horizontal.3", "高级设置 导入配置 导出配置 重置配置 恢复默认 设置迁移")
    case .about: ("info.circle", "版本 构建标识 运行位置 访达 检查更新 高级 在终端更新 安装脚本 升级 GitHub")
    }
  }
}
