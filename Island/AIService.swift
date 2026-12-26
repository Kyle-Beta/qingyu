import AppKit
import Network

@MainActor final class AIAvailability: ObservableObject {
  static let shared = AIAvailability()
  private let monitor = NWPathMonitor()
  @Published private(set) var online = false
  private init() {
    monitor.pathUpdateHandler = { [weak self] path in
      Task { @MainActor in self?.online = path.status == .satisfied }
    }
    monitor.start(queue: DispatchQueue(label: "islet.network.status"))
  }
  var ready: Bool { online && CommandAI.verified != nil }
}

extension Desktop {
  @objc(isletTranslate:userData:error:)
  func isletTranslate(
    _ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>
  ) {
    selectedText(board, task: "翻译为中文", error: error)
  }
  @objc(isletPolish:userData:error:)
  func isletPolish(
    _ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>
  ) {
    selectedText(board, task: "润色", error: error)
  }
  private func selectedText(
    _ board: NSPasteboard, task: String, error: AutoreleasingUnsafeMutablePointer<NSString?>
  ) {
    guard
      let text = board.string(forType: .string)
        ?? board.string(forType: NSPasteboard.PasteboardType("NSStringPboardType"))
    else {
      error.pointee = "请先选择文字"
      return
    }
    if let reason = commands.startAI(text, task: task) { error.pointee = reason as NSString }
  }
}

extension CommandAI {
  @MainActor static func captureProvider() -> CaptureOCRView.TranslationProvider? {
    guard AIAvailability.shared.online, let api = verified else { return nil }
    return .init(name: (api.endpoint.host ?? "") + " · " + api.model) { texts, target in
      guard verified == api else { throw IslandError("AI 服务已变更，请重新测试连接。") }
      let text = texts.joined(separator: "\n")
      guard !PaletteItem.sensitive(text) else { throw IslandError("检测到敏感内容，请缩小选区。") }
      let payload = String(decoding: try JSONEncoder().encode(texts), as: UTF8.self)
      let result = try await api.run(
        payload,
        task: "将 JSON 字符串数组逐项翻译为" + target + "，仅输出合法 JSON 字符串数组，保留原顺序和元素数量，不合并行，不添加 Markdown 标记")
      guard let values = try? JSONDecoder().decode([String].self, from: Data(result.utf8)),
        values.count == texts.count,
        values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
      else { throw IslandError("翻译行数不匹配，请缩小选区重试。") }
      return values
    }
  }
}
