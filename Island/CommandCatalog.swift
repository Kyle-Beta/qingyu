import AppKit

enum CommandInput {
  case text(String)
  case files([URL])
  case image(Data, NSPasteboard.PasteboardType)

  init(_ payload: ClipPayload) {
    switch payload {
    case .text(let text, let url, _): self = .text(url ?? text)
    case .files(let urls): self = .files(urls)
    case .image(let data, let type): self = .image(data, .init(type))
    }
  }

  static func read(_ board: NSPasteboard) -> Self? {
    let revision = board.changeCount
    guard let items = board.pasteboardItems, !items.isEmpty else { return nil }
    let result: Self
    if items.allSatisfy({ $0.types.contains(.fileURL) }),
      let urls = board.readObjects(
        forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
      urls.count == items.count
    {
      result = .files(urls)
    } else if items.count == 1, let item = items.first, !item.types.contains(.fileURL) {
      if let type = item.availableType(from: Model.pasteImageFormats.map(\.0)),
        let data = item.data(forType: type)
      {
        result = .image(data, type)
      } else if let text = item.string(forType: .URL) ?? item.string(forType: .string),
        !text.isEmpty
      {
        result = .text(text)
      } else {
        return nil
      }
    } else {
      return nil
    }
    return revision == board.changeCount ? result : nil
  }

  var text: String? {
    if case .text(let value) = self { return value }
    return nil
  }
  var kinds: [Kind] {
    switch self {
    case .files(let urls): return urls.map { Kind.of($0, isDirectory: $0.hasDirectoryPath) }
    case .image: return [.image]
    case .text: return []
    }
  }
  var preview: String {
    switch self {
    case .files(let urls):
      return (urls.first?.lastPathComponent ?? "") + (urls.count > 1 ? " 等 \(urls.count) 项" : "")
    case .image(let data, _):
      return "剪贴板图片 · "
        + ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
    case .text(let text): return String(text.prefix(140)).replacingOccurrences(of: "\n", with: " ")
    }
  }
}

enum SearchScope: String, CaseIterable {
  case all = "全部"
  case apps = "应用"
  case commands = "功能"
  case clips = "剪贴板"
  case files = "暂存"
  case captures = "截图文字"
  case pins = "贴图"
  case assistant = "AI"
}
enum CommandRoute: Hashable {
  case application(InstalledApp)
  case split(WindowLayout?)
  case local(SearchScope, String)
  case clips, capture, pin, pinClipboard, pictures, restore, manage, record, live, shelf, draft,
    pick, rename, share, pause, timer, group, folder, ocr
  case process(Action)
  case settings(SettingsPane)
  case scene(SceneMode)
  case convert, collect, useText
  case ai(String)
}

struct PaletteItem: Identifiable {
  let route: CommandRoute
  let title, icon, aliases: String
  let phonetic: String
  var id: String {
    if case .application(let app) = route { return "app|" + app.identifier }
    if case .settings(let pane) = route { return "设置 · " + pane.rawValue }
    if case .local(let scope, let key) = route { return scope.rawValue + "|" + key }
    return title
  }
  var canStar: Bool {
    if case .ai = route { return false }
    if case .local = route { return false }
    return route != .useText
  }
  init(_ route: CommandRoute, _ title: String, _ icon: String, _ aliases: String = "") {
    self.route = route
    self.title = title
    self.icon = icon
    self.aliases = aliases.lowercased()
    switch route {
    case .local, .application: phonetic = ""; return
    default: break
    }
    let words = (title.applyingTransform(.mandarinToLatin, reverse: false) ?? title)
      .folding(
        options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "zh_CN")
      )
      .split(separator: " ")
    phonetic = words.joined() + " " + String(words.compactMap(\.first))
  }

  func score(_ query: String, pinyin: Bool) -> Int {
    let name = title.lowercased()
    if name == query { return 5 }
    if name.hasPrefix(query) { return 4 }
    if name.contains(query) { return 3 }
    if aliases.contains(query) || (pinyin && phonetic.contains(query)) { return 2 }
    return 0
  }

  static let catalog: [Self] = {
    var items: [Self] = [
      .init(.clips, "剪贴板历史", "clock.arrow.circlepath", "clipboard paste 复制历史"),
      .init(.capture, "截图识别文字", "text.viewfinder", "ocr screenshot 截屏 标注 打码 马赛克"),
      .init(.draft, "新建文字", "square.and.pencil", "草稿 笔记 速记 note"),
      .init(.pick, "选择文件", "folder", "添加文件 open file"),
      .init(.timer, "番茄钟", "timer", "timer pomodoro 开始专注 暂停 倒计时"),
      .init(.rename, "批量重命名", "pencil.line", "改名字 批量改名 rename"),
      .init(.shelf, "打开暂存区", "tray", "shelf"),
      .init(.live, "实时任务", "waveform.path.ecg", "live 进度"),
      .init(.pin, "截屏贴图", "pin", "截图贴图 pin"),
      .init(.pinClipboard, "贴出剪贴板内容", "rectangle.on.rectangle"),
      .init(.pictures, "隐藏或显示当前组贴图", "eye"),
      .init(.restore, "恢复上一张贴图", "arrow.uturn.backward"),
      .init(.manage, "管理贴图组", "square.stack"),
      .init(.record, "屏幕录制", "record.circle", "录屏 record"),
      .init(.pause, "暂停或恢复剪贴板记录", "pause.circle"),
      .init(.group, "新建暂存分组", "folder.badge.plus"),
      .init(.folder, "选择保存位置", "folder.badge.gearshape", "导出目录"),
      .init(.share, "隔空投送", "airplayaudio", "airdrop"),
      .init(.ocr, "提取图片文字", "text.viewfinder", "ocr 图片识别"),
      .init(.split(nil), "窗口分屏", "rectangle.split.2x1", "loop split window option ⌥ 布局 轮盘 平铺"),
    ]
    for layout in WindowLayout.allCases {
      items.append(.init(.split(layout), layout.rawValue + "窗口", layout.symbol, "分屏 布局 \(layout)"))
    }
    let aliases: [Action: String] = [
      .jpg: "图片压缩 compress jpeg", .pdf: "图片转 PDF 合并 PDF merge", .split: "拆分 PDF split",
      .render: "PDF 转图片 png", .translate: "translate", .zip: "文件压缩 zip 7z", .qr: "qr code",
      .note: "markdown", .clean: "exif", .audio: "m4a", .compress: "视频压缩",
    ]
    for action: Action in [
      .jpg, .png, .clean, .pdf, .split, .render, .audio, .compress, .gif, .zip, .stats, .duplicates,
      .qr, .note, .translate, .read, .unpack, .browse,
    ] {
      items.append(.init(.process(action), action.info.0, action.info.1, aliases[action] ?? ""))
    }
    for scene in SceneMode.allCases {
      items.append(.init(.scene(scene), scene.rawValue + "模式", "moon"))
    }
    for pane in SettingsPane.allCases {
      items.append(
        .init(
          .settings(pane), "设置 · " + pane.title, pane.details.0, pane.details.1 + " settings"))
    }
    return items
  }()

  // Match suffixes too (db_password, smtpPassword, 数据库密码). A JSON
  // boolean such as "hasPassword": false is metadata, not a string secret.
  private static let marker: NSRegularExpression = {
    let name = #"(?:密码|验证码|password|api[_-]?key|access[_-]?token)"#
    let assignment = #"(?:[:=：]|["']\s*[=：]|["']\s*:(?!\s*(?:true|false)\s*[,}]))"#
    return try! NSRegularExpression(
      pattern: #"(?i)\b(?:bearer\s+|sk-|ghp_|github_pat_|eyJ[\w-]+\.)[\w.\-]{8,}|-----BEGIN [A-Z ]*PRIVATE KEY|\#(name)[\s+]*\#(assignment)"#)
  }()
  // Keeping the whole-input check separate lets ICU skip unrelated characters
  // when searching for the other markers in large texts.
  private static let passcode = try! NSRegularExpression(pattern: #"^\s*\d{4,8}\s*$"#)

  // Decode one layer for screening only. A snippet can have surrounding prose,
  // duplicate keys, or a broken escape unrelated to a later valid field.
  private static func decodedMarkers(_ text: String) -> String? {
    let percent = UInt8(ascii: "%"), slash = UInt8(ascii: "\\")
    guard text.utf8.contains(slash) || text.utf8.contains(percent) else { return nil }
    let bytes = Array(text.utf8)
    var result = [UInt8]()
    result.reserveCapacity(bytes.count)
    var i = 0
    while i < bytes.count {
      let byte = bytes[i]
      i += 1
      if byte == percent, i + 2 <= bytes.count,
        let decoded = ClipPayload.hexByte(bytes[i], bytes[i + 1])
      {
        result.append(decoded)
        i += 2
        continue
      }
      if byte == slash, i < bytes.count {
        if bytes[i] == UInt8(ascii: "u"), i + 5 <= bytes.count,
          let high = ClipPayload.hexByte(bytes[i + 1], bytes[i + 2]),
          let low = ClipPayload.hexByte(bytes[i + 3], bytes[i + 4])
        {
          let unit = UInt32(high) << 8 | UInt32(low)
          i += 5
          // JSON encodes supplementary characters (including invisible tags
          // and variation selectors) as two escaped UTF-16 code units.
          if (0xd800...0xdbff).contains(unit), i + 6 <= bytes.count,
            bytes[i] == slash, bytes[i + 1] == UInt8(ascii: "u"),
            let hi = ClipPayload.hexByte(bytes[i + 2], bytes[i + 3]), (0xdc...0xdf).contains(hi),
            let lo = ClipPayload.hexByte(bytes[i + 4], bytes[i + 5])
          {
            let trail = UInt32(hi) << 8 | UInt32(lo)
            let code = 0x10000 + ((unit - 0xd800) << 10) + (trail - 0xdc00)
            result.append(contentsOf: (UnicodeScalar(code) ?? "\u{fffd}").utf8)
            i += 6
          } else {
            result.append(contentsOf: (UnicodeScalar(unit) ?? "\u{fffd}").utf8)
          }
          continue
        }
        switch bytes[i] {
        case slash, UInt8(ascii: "\""), UInt8(ascii: "/"): result.append(bytes[i])
        case UInt8(ascii: "r"), UInt8(ascii: "n"), UInt8(ascii: "t"),
          UInt8(ascii: "b"), UInt8(ascii: "f"): result.append(32)
        default: result.append(byte); continue
        }
        i += 1
        continue
      }
      result.append(byte)
    }
    return result.count < bytes.count ? String(decoding: result, as: UTF8.self) : nil
  }

  static func sensitive(_ text: String) -> Bool {
    func containsMarker(_ value: String) -> Bool {
      Self.marker.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        || (value.utf8.contains(UInt8(ascii: "%")) && ClipPayload.containsAPIKey(value, url: nil))
    }
    var value = text
    // Bound repeated decoding for nested JSON strings and double-encoded links.
    for layer in 0...2 {
      if containsMarker(value) { return true }
      // ICU whitespace misses invisible characters such as U+200B, including
      // ones inside names or introduced by JSON and URL decoding. Screen both
      // forms so removing a separator cannot hide an existing token boundary.
      // Only this local copy is normalized. The request uses the original bytes.
      if value.utf8.contains(where: { $0 >= 0x80 }),
        value.unicodeScalars.contains(where: { $0.properties.isDefaultIgnorableCodePoint })
      {
        value = String(value.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint })
        if containsMarker(value) { return true }
      }
      if passcode.firstMatch(in: value, options: .anchored, range: NSRange(value.startIndex..., in: value)) != nil {
        return true
      }
      guard layer < 2, let decoded = decodedMarkers(value) else { break }
      value = decoded
    }
    return false
  }

  static func context(_ input: CommandInput, smart: Bool, ai: Bool) -> (String, [Self]) {
    let checked = ai ? input.text.flatMap { try? CommandAI.Input($0) } : nil
    return context(input, smart: smart, checked: checked)
  }

  static func context(_ input: CommandInput, smart: Bool, checked: CommandAI.Input?) -> (String, [Self]) {
    let kinds = input.kinds
    let source = input.text
    var label = source == nil ? Set(kinds).count == 1 ? kinds[0].rawValue : "文件" : "文字"
    let advice = ActionRecommendation(kinds: kinds, draft: source)
    var routes: [CommandRoute] = []
    var result: [Self] = []
    if let source, smart {
      if let tip = ClipSuggestion.classify(source) {
        label = tip.category
        result.append(.init(.convert, tip.title, "arrow.up.right.square"))
      } else if source.prefix(256).filter({ $0.isASCII && $0.isLetter }).count > 5,
        !source.prefix(256).contains(where: { !$0.isASCII && $0.isLetter })
      {
        label = "英文"
      }
    }
    if kinds == [.image] { routes.append(.ocr) }
    if smart, let first = advice.suggestion { routes.append(.process(first)) }
    let actions: [Action] = source == nil ? Action.options(for: kinds) : [.translate, .note, .qr]
    for action in actions where advice.allows(action) && !routes.contains(.process(action)) {
      routes.append(.process(action))
    }
    if source == nil { routes += [.rename, .share] }
    result += routes.compactMap { route in catalog.first { $0.route == route } }
    result.append(.init(.collect, "添加到暂存区", "tray.and.arrow.down", "保存到岛上"))
    if let source, checked?.matches(source) == true {
      for (task, _) in CommandAI.samples {
        result.append(.init(.ai(task), "AI " + task, "sparkles"))
      }
    }
    return (label, result)
  }

  static func search(_ items: [Self], query: String, pinyin: Bool, preferred: [String]) -> [Self] {
    let key = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !key.isEmpty else { return items }
    let appKey = InstalledApp.searchKey(key)
    return items.compactMap { item -> (Self, Int)? in
      let score: Int
      if case .application(let app) = item.route {
        score = app.score(appKey, pinyin: pinyin)
      } else {
        score = item.score(key, pinyin: pinyin)
      }
      guard score > 0 else { return nil }
      return (item, score * 100 + (preferred.firstIndex(of: item.id).map { 90 - $0 } ?? 0))
    }.sorted { $0.1 > $1.1 }.map(\.0)
  }
}
