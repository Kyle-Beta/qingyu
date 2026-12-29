import AppKit
import Carbon.HIToolbox

enum ShortcutAction: String, CaseIterable, Codable {
  case commands = "命令面板"
  case split = "窗口分屏"
  case live = "实时任务"
  case pause = "暂停或恢复记录"
  case clear = "清空当前暂存页"
  case draft = "新建文字"
  case panel = "展开或收起面板"
  case clipboard = "剪贴板历史"
  case capture = "截图上岛"
  case pinCapture = "截屏贴图"
}

struct Shortcut: Codable, Hashable {
  let code: UInt16
  let flags: UInt
  private static let keys: [UInt16: String] = [
    0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B",
    12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4",
    22: "6", 23: "5", 25: "9", 26: "7", 28: "8", 29: "0", 31: "O", 32: "U", 34: "I", 35: "P",
    37: "L", 38: "J", 40: "K", 45: "N", 46: "M",
  ]
  static let mask: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
  var modifiers: NSEvent.ModifierFlags { .init(rawValue: flags) }
  init(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags) {
    self.code = code
    flags = modifiers.intersection(Self.mask).rawValue
  }
  init(_ event: NSEvent) { self.init(event.keyCode, event.modifierFlags) }
  var valid: Bool {
    Self.keys[code] != nil && flags & ~Self.mask.rawValue == 0 && flags.nonzeroBitCount >= 2
      && !modifiers.intersection([.control, .command]).isEmpty
  }
  var title: String {
    (modifiers.contains(.control) ? "⌃" : "") + (modifiers.contains(.option) ? "⌥" : "")
      + (modifiers.contains(.shift) ? "⇧" : "") + (modifiers.contains(.command) ? "⌘" : "")
      + (Self.keys[code] ?? "")
  }
  var carbon: UInt32 {
    var value = 0
    if modifiers.contains(.control) { value |= controlKey }
    if modifiers.contains(.option) { value |= optionKey }
    if modifiers.contains(.shift) { value |= shiftKey }
    if modifiers.contains(.command) { value |= cmdKey }
    return UInt32(value)
  }
}

struct Shortcuts: Codable, Equatable {
  static let pinKey = Shortcut(7, [.shift, .command])
  static let commandKey = Shortcut(40, [.option, .command])
  static let splitKey = Shortcut(13, [.control, .option])
  var extra: [ShortcutAction: Shortcut] = [
    .pinCapture: Self.pinKey, .commands: Self.commandKey, .split: Self.splitKey
  ]
  private var hasSplitPreference: Bool? = true
  mutating func upgradeSplit() {
    guard hasSplitPreference == nil else { return }
    hasSplitPreference = true
    if extra[.split] == nil {
      extra[.split] = Self.splitKey
      if !valid { extra[.split] = nil }
    }
  }
  private var hasCommandPreference: Bool? = true

  mutating func upgradeCommands() {
    guard hasCommandPreference == nil else { return }
    hasCommandPreference = true
    if extra[.commands] == nil {
      extra[.commands] = Self.commandKey
      if !valid { extra[.commands] = nil }
    }
  }
  private var hasPinPreference: Bool? = true

  mutating func upgradePinPreference() {
    guard hasPinPreference == nil else { return }
    hasPinPreference = true
    if extra[.pinCapture] == nil {
      extra[.pinCapture] = Self.pinKey
      if !valid { extra[.pinCapture] = nil }
    }
  }
  var panel = Shortcut(2, [.control, .option])
  var clipboard = Shortcut(9, [.command, .shift])
  var capture = Shortcut(1, [.control, .option])
  subscript(_ action: ShortcutAction) -> Shortcut {
    get {
      switch action {
      case .panel: panel
      case .clipboard: clipboard
      case .capture: capture
      default: extra[action] ?? Shortcut(0, [])
      }
    }
    set {
      switch action {
      case .panel: panel = newValue
      case .clipboard: clipboard = newValue
      case .capture: capture = newValue
      default: extra[action] = newValue
      }
    }
  }
  var valid: Bool {
    let all = [panel, clipboard, capture] + Array(extra.values)
    return Set(extra.keys).isSubset(of: [.live, .pause, .clear, .draft, .pinCapture, .commands, .split]) && all.allSatisfy(\.valid)
      && Set(all).count == all.count
  }
}

// The portable profile deliberately excludes paths, privacy controls and user content.
enum SceneMode: String, Codable, CaseIterable {
  case work = "办公"
  case focus = "专注"
  case present = "演示"
}
enum Theme: String, Codable, CaseIterable {
  case system = "跟随系统"
  case light = "浅色"
  case dark = "深色"
}
enum ToolItem: String, Codable, CaseIterable {
  case search = "统一搜索"
  case recording = "录屏"
  case camera = "截图"
  case clipboard = "剪贴板"
  case share = "隔空投送"
  case pin = "固定面板"
  case more = "更多菜单"
  case collapse = "收起面板"
}

struct SettingsStore: Codable, Equatable {
  var statusActions: Set<StatusAction>?
  var order = ToolItem.allCases
  var theme = Theme.system
  // Absent in older profiles. Keeping the default absent also makes a reset
  // round-trip identically to the original preferences.
  private var buttonTint: ButtonTheme?
  var buttonTheme: ButtonTheme {
    get { buttonTint ?? .system }
    set { buttonTint = newValue == .system ? nil : newValue }
  }
  var scene = SceneMode.work
  var grid = false
  var adaptive = false
  var badgeWidth = 0
  var badgeHeight = 0
  var position = 0
  var duration = 6
  var speed = 1.0
  var ai = true
  var terminal = true
  var metrics = true
  var webSound = true
  var aiSound = true
  var taskSound = true
  var fileSound = true
  private static let key = "Islet.interface.v1"
  var version = 1
  var size = PanelSize.standard
  // Earlier exports stored three individual toolbar flags.
  private var showCamera: Bool?
  private var showClipboard: Bool?
  private var showAirDrop: Bool?
  private var toolbarHidden: Bool?
  // Fresh profiles and explicit resets use a shorter toolbar. Synthesized
  // decoding keeps a missing legacy key nil (all buttons were visible).
  private static let defaultHiddenTools: Set<ToolItem> = [.recording, .share]
  private var hiddenTools: Set<ToolItem>? = defaultHiddenTools
  var showToolbar: Bool {
    get { toolbarHidden != true }
    set { toolbarHidden = newValue ? nil : true }
  }
  func toolEnabled(_ tool: ToolItem) -> Bool { hiddenTools?.contains(tool) != true }
  func toolVisible(_ tool: ToolItem) -> Bool { showToolbar && toolEnabled(tool) }
  mutating func setTool(_ tool: ToolItem, enabled: Bool) {
    var hidden = hiddenTools ?? []
    if enabled { hidden.remove(tool) } else { hidden.insert(tool) }
    hiddenTools = hidden.isEmpty ? nil : hidden
  }
  func reordering(_ tool: ToolItem, to index: Int) -> [ToolItem]? {
    guard showToolbar, let source = order.firstIndex(of: tool),
      source != index, order.indices.contains(index) else { return nil }
    var result = order
    result.remove(at: source)
    result.insert(tool, at: index)
    return result
  }

  mutating func resetToolbar() {
    order = ToolItem.allCases
    hiddenTools = Self.defaultHiddenTools
    toolbarHidden = nil
  }
  var hoverExpand = true
  var motion = true
  var removeAfterDrop = false
  var sensitivity = 1
  var automatic = true
  var shakeEnabled = true
  var shortcuts = Shortcuts()
  private var windowSpacing: Int?
  // Opt in on a new install. In existing profiles nil still means enabled,
  // including explicit opt-ins which were encoded by omitting the key.
  private var disableEdgeSnap: Bool? = true
  private var plainSnap: Bool? = false
  private var globeWheel: Bool? = false
  var snapWithoutShift: Bool {
    get { plainSnap ?? true }
    set { plainSnap = newValue ? nil : false }
  }
  var splitWithOption: Bool {
    get { globeWheel ?? true }
    set { globeWheel = newValue ? nil : false }
  }
  var splitGap: Int {
    get { windowSpacing ?? 0 }
    set { windowSpacing = newValue == 0 ? nil : newValue }
  }
  var edgeSnap: Bool {
    get { disableEdgeSnap != true }
    set { disableEdgeSnap = newValue ? nil : true }
  }

  static func decode(_ data: Data) throws -> Self {
    var result = try JSONDecoder().decode(Self.self, from: data)
    result.shortcuts.upgradePinPreference()
    result.shortcuts.upgradeCommands()
    result.shortcuts.upgradeSplit()
    if result.order.count == 3, Set(result.order) == [.camera, .clipboard, .share] {
      result.order = [.search, .recording] + result.order + [.pin, .more, .collapse]
      if result.showCamera == false { result.setTool(.camera, enabled: false) }
      if result.showClipboard == false { result.setTool(.clipboard, enabled: false) }
      if result.showAirDrop == false { result.setTool(.share, enabled: false) }
      result.showCamera = nil
      result.showClipboard = nil
      result.showAirDrop = nil
    }
    guard result.order.count == ToolItem.allCases.count, Set(result.order) == Set(ToolItem.allCases),
      (0...100).contains(result.badgeWidth), (0...16).contains(result.badgeHeight),
      (-100...100).contains(result.position), (1...60).contains(result.duration),
      [0.75, 1.0, 1.4].contains(result.speed), result.version == 1,
      (0...2).contains(result.sensitivity), (0...24).contains(result.splitGap), result.shortcuts.valid
    else { throw CocoaError(.fileReadCorruptFile) }
    return result
  }

  static func load(_ defaults: UserDefaults = .standard) -> Self {
    if let data = defaults.data(forKey: key), let saved = try? decode(data) { return saved }
    var initial = Self()
    initial.hoverExpand = defaults.object(forKey: "hoverExpand") as? Bool ?? true
    initial.motion = defaults.object(forKey: "motion") as? Bool ?? true
    initial.removeAfterDrop = defaults.bool(forKey: "removeAfterDrop")
    initial.sensitivity = defaults.object(forKey: "sensitivity") as? Int ?? 1
    initial.shakeEnabled = !defaults.bool(forKey: "disableShake")
    initial.automatic = !defaults.bool(forKey: "manualOnly")
    return initial
  }

  func save(_ defaults: UserDefaults = .standard) {
    if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
  }
}
