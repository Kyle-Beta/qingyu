import AppKit
import Carbon.HIToolbox

enum ShortcutAction: String, CaseIterable, Codable {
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
  var extra: [ShortcutAction: Shortcut] = [.pinCapture: Self.pinKey]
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
    return Set(extra.keys).isSubset(of: [.live, .pause, .clear, .draft, .pinCapture]) && all.allSatisfy(\.valid)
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
  case camera = "截图"
  case clipboard = "剪贴板"
  case share = "隔空投送"
}

struct SettingsStore: Codable, Equatable {
  var order = ToolItem.allCases
  var theme = Theme.system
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
  var timer = true
  var metrics = true
  var webSound = true
  var aiSound = true
  var taskSound = true
  var fileSound = true
  var timerSound = true
  private static let key = "Islet.interface.v1"
  var version = 1
  var size = PanelSize.standard
  var showCamera = true
  var showClipboard = true
  var showAirDrop = true
  var hoverExpand = true
  var motion = true
  var removeAfterDrop = false
  var sensitivity = 1
  var automatic = true
  var shakeEnabled = true
  var shortcuts = Shortcuts()

  static func decode(_ data: Data) throws -> Self {
    var result = try JSONDecoder().decode(Self.self, from: data)
    result.shortcuts.upgradePinPreference()
    guard result.order.count == 3, Set(result.order) == Set(ToolItem.allCases),
      (0...100).contains(result.badgeWidth), (0...16).contains(result.badgeHeight),
      (-100...100).contains(result.position), (1...60).contains(result.duration),
      [0.75, 1.0, 1.4].contains(result.speed), result.version == 1,
      (0...2).contains(result.sensitivity), result.shortcuts.valid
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
