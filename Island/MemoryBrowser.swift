import AppKit
import Observation

/// Ephemeral state shared by the overview, its footer and the panel shortcuts.
@MainActor @Observable
final class MemoryBrowser {
  typealias App = MemorySnapshot.Application

  struct Row: Identifiable {
    let app: App
    let stale: Bool
    var id: pid_t { app.id }

    func represents(_ target: MemoryAppControl.Target) -> Bool {
      !stale && id == target.pid && app.quitTarget == target
    }
  }

  var query = "" {
    didSet {
      if oldValue.trimmingCharacters(in: .whitespacesAndNewlines) != term { filtersChanged() }
    }
  }
  var onlyQuittable = false { didSet { if oldValue != onlyQuittable { filtersChanged() } } }
  var showAll = false { didSet { if oldValue != showAll { held = nil } } }
  var focusRequest = 0
  var message = ""
  private(set) var selected: [MemoryAppControl.Target] = []
  private var held: [App]?
  // Share the snapshot's array storage so delayed clicks can be checked against
  // the latest sample without retaining older samples or observing each app.
  private var latest: [App] = []

  private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
  var filtering: Bool { onlyQuittable || !term.isEmpty }
  var requiresAll: Bool { showAll || filtering }
  var holdingOrder: Bool { held != nil }

  var selectedBytes: UInt64 {
    var total: UInt64 = 0
    for target in selected {
      guard let app = latest.first(where: { $0.quitTarget == target }) else { continue }
      let (sum, overflow) = total.addingReportingOverflow(app.bytes)
      if overflow { return .max }
      total = sum
    }
    return total
  }

  func isSelected(_ target: MemoryAppControl.Target) -> Bool {
    selected.contains(target)
  }

  func toggle(_ target: MemoryAppControl.Target) {
    if let index = selected.firstIndex(of: target) {
      selected.remove(at: index)
      return
    }
    guard !selected.contains(where: { $0.pid == target.pid }),
          rows(in: latest).contains(where: { $0.represents(target) })
    else { return }
    selected.append(target)
  }

  func clearSelection() { selected.removeAll() }

  func reconcile(_ apps: [App]) {
    latest = apps
    pruneSelection()
  }

  private func pruneSelection() {
    guard !selected.isEmpty else { return }
    let visible = rows(in: latest)
    let kept = selected.filter { target in
      visible.contains { $0.represents(target) }
    }
    if kept.count != selected.count { selected = kept }
  }

  private func filtersChanged() {
    held = nil
    clearSelection()
  }

  func clearFilters() {
    query = ""
    onlyQuittable = false
  }

  func reset() {
    clearFilters()
    showAll = false
    latest = []
    clearSelection()
    held = nil
    message = ""
  }

  func hold(_ rows: [Row]) {
    guard held == nil, !rows.isEmpty else { return }
    held = rows.map(\.app)
  }

  func release() {
    held = nil
    pruneSelection()
  }

  func rows(in apps: [App]) -> [Row] {
    // Keep the target under the pointer stationary while its usage changes.
    // An exited app or a reused PID leaves a disabled slot until the mouse leaves.
    if let held {
      let current = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })
      return held.map { old in
        guard let fresh = current[old.id], fresh.name == old.name, fresh.quitTarget == old.quitTarget else {
          return Row(app: old, stale: true)
        }
        return Row(app: fresh, stale: false)
      }
    }
    let term = term
    let pid = pid_t(term)
    let matches = apps.filter { app in
      (!onlyQuittable || app.quitTarget != nil) &&
        (term.isEmpty || pid == app.id || app.name.localizedStandardContains(term)
          || app.searchName.localizedStandardContains(term))
    }
    // A selected app can fall below tenth place. Keep it visible after the
    // leaders rather than hiding it or selecting whichever app took its place.
    let all = requiresAll
    return matches.enumerated().compactMap { index, app in
      guard all || index < 10 || app.quitTarget.map(isSelected) == true else { return nil }
      return Row(app: app, stale: false)
    }
  }
}
