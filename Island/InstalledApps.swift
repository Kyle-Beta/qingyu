import AppKit
import CoreServices

/// A launch target is always an installed bundle, never the user's search string.
struct InstalledApp: Hashable {
  let url: URL
  let identifier: String
  let name: String
  private let names: Set<String>
  private let phonetic: Set<String>

  private static let aliases = [
    "com.google.Chrome": ["谷歌浏览器", "谷歌"],
    "com.microsoft.VSCode": ["VSCode"],
    "com.tencent.xinWeChat": ["微信"],
    "com.apple.calculator": ["计算器"],
    "com.apple.Terminal": ["终端"],
    "com.apple.finder": ["访达"],
    "com.apple.systempreferences": ["系统设置"]
  ]

  static func searchKey(_ value: String) -> String {
    value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                  locale: Locale(identifier: "zh_CN"))
      .filter { !$0.isWhitespace }
  }

  init(url: URL, identifier: String, name: String, aliases: [String]) {
    self.url = url
    self.identifier = identifier
    self.name = name
    let titles = Set([name, url.deletingPathExtension().lastPathComponent] + aliases
                     + (Self.aliases[identifier] ?? []))
    names = Set(titles.map(Self.searchKey))
    var spellings = Set<String>()
    for title in titles {
      let latin = title.applyingTransform(.mandarinToLatin, reverse: false) ?? title
      let words = latin.split(whereSeparator: { $0.isWhitespace || $0 == "-" })
      spellings.insert(Self.searchKey(latin))
      if words.count > 1 { spellings.insert(Self.searchKey(String(words.compactMap(\.first)))) }
    }
    phonetic = spellings.subtracting(names)
  }

  func score(_ key: String, pinyin: Bool) -> Int {
    if names.contains(key) { return 5 }
    if names.contains(where: { $0.hasPrefix(key) }) { return 4 }
    if pinyin && phonetic.contains(key) { return 4 }
    if names.contains(where: { $0.contains(key) }) { return 3 }
    return pinyin && phonetic.contains(where: { $0.hasPrefix(key) }) ? 2 : 0
  }

  private static func read(_ url: URL) -> InstalledApp? {
    guard url.pathExtension.lowercased() == "app", let bundle = Bundle(url: url),
      let id = bundle.bundleIdentifier, !id.isEmpty,
      bundle.infoDictionary?["LSBackgroundOnly"] as? Bool != true,
      let executable = bundle.executableURL, FileManager.default.isExecutableFile(atPath: executable.path)
    else { return nil }

    // Spotlight supplies localized names even for system apps whose translations
    // are not stored inside the .app bundle. Keep the file name as an alias.
    let item = MDItemCreateWithURL(nil, url as CFURL)
    let display = item.flatMap { MDItemCopyAttribute($0, kMDItemDisplayName) as? String }
      ?? FileManager.default.displayName(atPath: url.path)
    let name = display.lowercased().hasSuffix(".app") ? String(display.dropLast(4)) : display
    let otherNames = ["CFBundleDisplayName", "CFBundleName"].compactMap {
      bundle.object(forInfoDictionaryKey: $0) as? String
    }
    return InstalledApp(url: url, identifier: id, name: name, aliases: otherNames)
  }

  static func scan() -> [InstalledApp] {
    let fm = FileManager.default
    let roots = [URL(fileURLWithPath: "/System/Applications"),
                 URL(fileURLWithPath: "/Applications"),
                 fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
                 URL(fileURLWithPath: "/System/Library/CoreServices/Applications")]
    // Finder lives outside Applications. Safari can be a hidden system symlink.
    return scan(roots: roots, extras: [URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"),
                                       URL(fileURLWithPath: "/Applications/Safari.app")])
  }

  static func scan(roots: [URL], extras: [URL] = []) -> [InstalledApp] {
    var apps = [String: InstalledApp]()
    func add(_ url: URL) {
      if let app = read(url), apps[app.identifier] == nil { apps[app.identifier] = app }
    }
    for url in extras { add(url) }
    for root in roots {
      guard let files = FileManager.default.enumerator(at: root,
        includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
        options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
      for case let url as URL in files {
        if Task.isCancelled { return [] }
        if url.pathExtension.lowercased() == "app" {
          files.skipDescendants()
          add(url)
        } else if files.level >= 3 {
          files.skipDescendants()
        }
      }
    }
    return apps.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  var isAvailable: Bool {
    guard let bundle = Bundle(url: url), bundle.bundleIdentifier == identifier,
          let executable = bundle.executableURL else { return false }
    return FileManager.default.isExecutableFile(atPath: executable.path)
  }
}
