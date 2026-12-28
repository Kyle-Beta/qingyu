import AppKit

enum CommandInput {
  case text(String)
  case files([URL], origin: FileOrigin = .selection(Date()))
  case image(Data, NSPasteboard.PasteboardType, masks: CaptureRedactions = .empty)

  enum FileOrigin {
    case selection(Date)
    case shelf([Entry])
    case history(revision: UUID, copiedAt: Date, preview: ClipImages.FileSource?, unavailable: Bool)
  }

  init(_ item: ClipItem) {
    if case .files(let urls) = item.payload {
      self = .files(urls, origin: .history(revision: item.searchRevision, copiedAt: item.date,
                                          preview: item.previewFile, unavailable: item.filePreviewUnavailable))
    } else {
      self.init(item.payload)
    }
  }

  init(_ payload: ClipPayload) {
    switch payload {
    case .text(let text, let url, _): self = .text(url ?? text)
    case .files(let urls): self = .files(urls)
    case .image(let data, let type): self = .image(data, .init(type))
    }
  }

  @MainActor static func read(_ board: NSPasteboard) -> Self? {
    let received = Date()
    guard let snapshot = Model.PasteSnapshot(board) else { return nil }
    let items = snapshot.entries
    let result: Self
    if snapshot.fileURLsOnly {
      guard let urls = snapshot.readFiles(board) else { return nil }
      result = .files(urls, origin: .selection(received))
    } else if items.count == 1, let entry = items.first {
      let item = entry.item
      if let file = entry.file {
        result = .files([file], origin: .selection(received))
      } else if let marked = entry.marked {
        result = .image(marked.data, marked.type, masks: marked.masks)
      } else if let type = item.availableType(from: Model.pasteImageFormats.map(\.0)),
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
    return snapshot.unchanged(on: board) ? result : nil
  }

  @MainActor func stageImage(on board: NSPasteboard) -> Bool {
    guard case .image(let data, let type, let masks) = self else { return false }
    let item = NSPasteboardItem()
    guard item.setData(data, forType: type), masks.write(to: item) else { return false }
    board.clearContents()
    return board.writeObjects([item])
  }

  var text: String? {
    if case .text(let value) = self { return value }
    return nil
  }
  var kinds: [Kind] {
    switch self {
    case .files(let urls, _): return urls.map { Kind.of($0, isDirectory: $0.hasDirectoryPath) }
    case .image: return [.image]
    case .text: return []
    }
  }
  var preview: String {
    switch self {
    case .files(let urls, _):
      return (urls.first?.lastPathComponent ?? "") + (urls.count > 1 ? " 等 \(urls.count) 项" : "")
    case .image(let data, _, _):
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
    pick, rename, share, pause, timer, group, folder, ocr, memoryOverview, cleanMemory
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
      .init(.timer, "番茄钟", "timer", "timer pomodoro 时间管理 开始专注 暂停 倒计时"),
      .init(.rename, "批量重命名", "pencil.line", "改名字 批量改名 rename"),
      .init(.shelf, "打开暂存区", "tray", "shelf"),
      .init(.live, "实时任务", "waveform.path.ecg", "live 进度"),
      .init(.memoryOverview, "内存概览", "chart.bar", "全机内存 系统内存 高占用应用 应用列表 内存排行 memory ram"),
      .init(.cleanMemory, "清理内存", "memorychip", "内存清理 释放内存 轻屿 缓存 memory ram"),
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
    let name = #"(?:密码|验证码|password|api[\h_-]?key|access[\h_-]?token|verification\h*code|one[- ]time\h*(?:code|password)|passcode|otp)"#
    let assignment = #"(?:[:=：]|["']\s*[=：]|["']\s*:(?!\s*(?:true|false)\s*[,}]))"#
    // OCR often puts a field label on a line of its own. Keep the label
    // requirement so unrelated table rows containing a number stay public.
    let adjacent = #"\h*\R\s*\S"#
    return try! NSRegularExpression(
      pattern: #"(?i)\#(name)(?:[\s+]*\#(assignment)|\#(adjacent))"#)
  }()

  // OCR may split one form label across lines or run a short code straight
  // into the label. Keep this tolerance out of general text and JSON.
  private static let captureLabel: NSRegularExpression = {
    let name = #"(?:密\s*码|验\s*证\s*码|password|api[\s_-]*key?|access[\s_-]*token|verification\s*code|one[-\s]+time\s*(?:code|password)|passcode|otp(?:\s*code)?)"#
    let hint = #"[\h*＊]*+(?:[(（][^)\r\n）]{1,48}[)）][\h*＊]*+)?"#
    // Vision sometimes drops the final descender in “API Key”. A label
    // alone needs a following row, an assignment, or a 4–8 digit value.
    return try! NSRegularExpression(
      pattern: #"(?i)\#(name)\#(hint)(?:[:=：]|\R\s*\S|\d{4,8}(?!\d))"#)
  }()

  // Check the inexpensive literal prefixes before doing Unicode boundary work.
  // An invisible separator may itself be a word character (e.g. a variation
  // selector). Treat it as a boundary too, before removing it inside names.
  private static let separators = CharacterSet.newlines.union(CharacterSet(charactersIn: ":=："))
  private static let prefix = try! NSRegularExpression(pattern: #"(?i)sk-|ghp_|github_pat_|bearer\s|-----BEGIN "#)
  private static let credential = try! NSRegularExpression(
    pattern: #"(?i)(?:\b|(?<=\p{Default_Ignorable_Code_Point}))(?:bearer\s+|sk-|ghp_|github_pat_)[\w.\-]{8}|-----BEGIN [A-Z ]*PRIVATE KEY"#)
  // Try only once per header run. Hyphens are word boundaries, so matching
  // eyJ[\w-]+ at each boundary would rescan the same suffix quadratically.
  // Commit to the first candidate, since all candidates share the same dot.
  private static let jwt = try! NSRegularExpression(
    pattern: #"(?i)(?<![\w-])(?>[\w-]*?(?:\b|(?<=\p{Default_Ignorable_Code_Point}))eyJ)[\w-]++\.[\w.\-]{8}"#)

  // Removing an invisible delimiter AND an invisible inside a credential
  // would join it to preceding prose. Match that combination on the raw
  // copy, only when the compact copy has a candidate prefix.
  private static let hiddenCredential: NSRegularExpression = {
    let gap = #"\p{Default_Ignorable_Code_Point}*+"#
    let names = ["sk-", "ghp_", "github_pat_", "bearer"].map {
      $0.map(String.init).joined(separator: gap) + ($0 == "bearer" ? gap + #"\s[\s\p{Default_Ignorable_Code_Point}]*+"# : "")
    }.joined(separator: "|")
    return try! NSRegularExpression(
      pattern: #"(?i)(?<=\p{Default_Ignorable_Code_Point})(?:\#(names))(?:\#(gap)[\w.-]){8}"#)
  }()

  // The same single scan per header as above, with hidden separators
  // allowed inside the header and payload.
  private static let hiddenJWT: NSRegularExpression = {
    let hidden = #"\p{Default_Ignorable_Code_Point}"#
    let run = #"[\w\#(hidden)-]"#
    return try! NSRegularExpression(
      pattern: #"(?i)(?<!\#(run))(?>\#(run)*?(?<=\#(hidden))e\#(hidden)*+y\#(hidden)*+J)\#(hidden)*+[\w-]\#(run)*+\.(?:\#(hidden)*+[\w.-]){8}"#)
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
    // Ignore invisible scalars only *inside* a successful escape. Filtering
    // the entire string first could erase a credential's leading boundary.
    // Speculative reads advance a local cursor, never the main scan.
    func nextASCII(_ cursor: inout Int) -> UInt8? {
      while cursor < bytes.count {
        let byte = bytes[cursor]
        if byte < 0x80 {
          cursor += 1
          return byte
        }
        var input = bytes[cursor...].makeIterator()
        var decoder = UTF8()
        guard case let .scalarValue(scalar) = decoder.decode(&input),
          scalar.properties.isDefaultIgnorableCodePoint else { return nil }
        cursor += scalar.utf8.count
      }
      return nil
    }
    func hexByte(_ cursor: inout Int) -> UInt8? {
      guard let high = nextASCII(&cursor), let low = nextASCII(&cursor) else { return nil }
      return ClipPayload.hexByte(high, low)
    }
    func codeUnit(_ cursor: inout Int) -> UInt32? {
      guard let high = hexByte(&cursor), let low = hexByte(&cursor) else { return nil }
      return UInt32(high) << 8 | UInt32(low)
    }
    var i = 0
    while i < bytes.count {
      let byte = bytes[i]
      i += 1
      var cursor = i
      if byte == percent, let decoded = hexByte(&cursor) {
        result.append(decoded)
        i = cursor
        continue
      }
      if byte == slash, let kind = nextASCII(&cursor) {
        if kind == UInt8(ascii: "u"), let unit = codeUnit(&cursor) {
          i = cursor
          // JSON encodes supplementary characters (including invisible tags
          // and variation selectors) as two escaped UTF-16 code units.
          if (0xd800...0xdbff).contains(unit), nextASCII(&cursor) == slash,
            nextASCII(&cursor) == UInt8(ascii: "u"),
            let trail = codeUnit(&cursor), (0xdc00...0xdfff).contains(trail)
          {
            let code = 0x10000 + ((unit - 0xd800) << 10) + (trail - 0xdc00)
            result.append(contentsOf: (UnicodeScalar(code) ?? "\u{fffd}").utf8)
            i = cursor
          } else {
            result.append(contentsOf: (UnicodeScalar(unit) ?? "\u{fffd}").utf8)
          }
          continue
        }
        switch kind {
        case slash, UInt8(ascii: "\""), UInt8(ascii: "/"): result.append(kind)
        case UInt8(ascii: "r"), UInt8(ascii: "n"), UInt8(ascii: "t"),
          UInt8(ascii: "b"), UInt8(ascii: "f"): result.append(32)
        default: result.append(byte); continue
        }
        i = cursor
        continue
      }
      result.append(byte)
    }
    return result.count < bytes.count ? String(decoding: result, as: UTF8.self) : nil
  }

  static func sensitive(_ text: String, forOCR: Bool = false) -> Bool {
    func containsMarker(_ value: String, original: String? = nil) -> Bool {
      let range = NSRange(location: 0, length: value.utf16.count)
      let separated = value.rangeOfCharacter(from: separators) != nil
      if separated, marker.firstMatch(in: value, range: range) != nil { return true }
      // Without a separator the only possible OCR match is a numeric code.
      if forOCR, separated || value.rangeOfCharacter(from: .decimalDigits) != nil,
        captureLabel.firstMatch(in: value, range: range) != nil { return true }
      func matches(_ pattern: NSRegularExpression, fallback: NSRegularExpression) -> Bool {
        if pattern.firstMatch(in: value, range: range) != nil { return true }
        guard let original else { return false }
        return fallback.firstMatch(in: original, range: NSRange(location: 0, length: original.utf16.count)) != nil
      }
      if prefix.firstMatch(in: value, range: range) != nil,
        matches(credential, fallback: hiddenCredential) { return true }
      // Even a one-byte payload character needs eight bytes after the dot.
      // Skip both scans when all dots fall inside that last short suffix.
      let bytes = value.utf8
      if let dot = bytes.firstIndex(of: UInt8(ascii: ".")),
        bytes.index(dot, offsetBy: 9, limitedBy: bytes.endIndex) != nil,
        bytes.contains(UInt8(ascii: "J")) || bytes.contains(UInt8(ascii: "j")),
        matches(jwt, fallback: hiddenJWT)
      {
        return true
      }
      return value.utf8.contains(UInt8(ascii: "%")) && ClipPayload.containsAPIKey(value, url: nil)
    }

    // Keep the original separators through decoding too. For example a JSON
    // escape may introduce the first letter of a token after a zero-width mark.
    // Check at most two decoding layers, including the compact form of escapes
    // split by invisible characters. Never alter the actual request bytes.
    func check(_ value: String, depth: Int) -> Bool {
      var compact = value
      var original: String?
      if value.utf8.contains(where: { $0 >= 0x80 }),
        value.unicodeScalars.contains(where: { $0.properties.isDefaultIgnorableCodePoint })
      {
        compact = String(value.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint })
        if compact.isEmpty { return false }
        original = value
        if containsMarker(value) { return true }
        if depth < 2, let decoded = decodedMarkers(value), check(decoded, depth: depth + 1) {
          return true
        }
      }
      if containsMarker(compact, original: original) { return true }
      let range = NSRange(location: 0, length: compact.utf16.count)
      if passcode.firstMatch(in: compact, options: .anchored, range: range) != nil { return true }
      guard depth < 2, let decoded = decodedMarkers(compact) else { return false }
      return check(decoded, depth: depth + 1)
    }
    return check(text, depth: 0)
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
