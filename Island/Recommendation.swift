import Foundation

/// Persist counts for coarse input categories only. No paths, hosts or draft text.
struct ActionRecommendation {
  private let defaults: UserDefaults
  private let key: String
  private let candidates: [Action]

  init(kinds: [Kind], draft: String?, defaults: UserDefaults = .standard) {
    self.defaults = defaults
    let category: String
    var choices: [Action]
    let preferred: Action?
    if let draft {
      let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
      let fitsQR = draft.utf8.count <= Action.qrByteLimit
      let link = fitsQR && Self.isWebLink(text)
      category = link ? "link" : "draft"
      choices = text.isEmpty ? [] : (fitsQR ? [.translate, .note, .qr] : [.translate, .note])
      preferred = link ? .qr : (text.contains("\n") ? .note : .translate)
    } else {
      choices = Action.options(for: kinds)
      let types = Set(kinds.map(\.rawValue)).sorted().joined(separator: "+")
      category = (kinds.count > 1 ? "many." : "one.") + types
      if kinds == [.pdf] {
        preferred = .split
      } else if kinds.count > 1 && kinds.allSatisfy({ $0 == .image }) {
        preferred = .pdf
      } else {
        preferred = choices.first
      }
    }
    if let preferred, let index = choices.firstIndex(of: preferred) {
      choices.swapAt(0, index)
    }
    key = "actionCounts.v1." + category
    candidates = choices
  }

  private static func isWebLink(_ text: String) -> Bool {
    guard !text.contains(where: { $0.isWhitespace }), let url = URL(string: text),
      let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme)
    else { return false }
    return url.host?.isEmpty == false
  }

  private var counts: [String: Int] { defaults.dictionary(forKey: key) as? [String: Int] ?? [:] }

  func allows(_ action: Action) -> Bool { candidates.contains(action) }

  var suggestion: Action? {
    let usage = counts
    // A tie preserves the contextual default and the visible grid never moves.
    return candidates.max { usage[$0.rawValue, default: 0] < usage[$1.rawValue, default: 0] }
  }

  func record(_ action: Action) {
    guard candidates.contains(action) else { return }
    var usage = counts
    if usage[action.rawValue, default: 0] >= 100 { usage = usage.mapValues { $0 / 2 } }
    usage[action.rawValue, default: 0] += 1
    defaults.set(usage, forKey: key)
  }
}
