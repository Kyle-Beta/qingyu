import AppKit
import Network

@MainActor final class AIAvailability: ObservableObject {
  static let shared = AIAvailability()
  private let monitor = NWPathMonitor()
  @Published private(set) var online = false
  private init() {
    monitor.pathUpdateHandler = { [weak self] path in
      let online = path.status == .satisfied
      Task { @MainActor in
        guard let self, self.online != online else { return }
        self.online = online
        CaptureOCRView.translationAvailabilityChanged()
      }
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
      let payload = try await captureInput(texts)
      try Task.checkCancellation()
      guard AIAvailability.shared.online else { throw IslandError("AI 未连接") }
      guard verified == api else { throw IslandError("AI 服务已变更，请重新测试连接。") }
      let result = try await api.run(
        payload,
        task: "将 JSON 字符串数组逐项翻译为" + target + "，仅输出合法 JSON 字符串数组，保留原顺序和元素数量，不合并行，不添加 Markdown 标记")
      return try await captureResponse(result, count: texts.count)
    }
  }

  // Nonisolated async work uses the generic executor, outside the OCR panel's
  // main-actor callback. Check both the visible rows and the final JSON bytes.
  static func captureInput(_ texts: [String]) async throws -> Input {
    try Task.checkCancellation()
    // A JSON array costs at least two quotes per item and one separator.
    var bytes = 1
    for row in texts {
      bytes += row.utf8.count + 3
      guard bytes <= Input.byteLimit else { throw IslandError("文字超过 100 KB，请分段处理。") }
    }
    guard !PaletteItem.sensitive(texts.joined(separator: "\n"), forOCR: true) else {
      throw IslandError("检测到敏感内容，请缩小选区。")
    }
    try Task.checkCancellation()
    let payload = try JSONEncoder().encode(texts)
    return try Input(String(decoding: payload, as: UTF8.self))
  }

  private static func captureResponse(_ result: String, count: Int) async throws -> [String] {
    try Task.checkCancellation()
    guard let values = try? JSONDecoder().decode([String].self, from: Data(result.utf8)),
      values.count == count,
      values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    else { throw IslandError("翻译行数不匹配，请缩小选区重试。") }
    return values
  }
}
