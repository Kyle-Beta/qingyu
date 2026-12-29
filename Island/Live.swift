import SwiftUI

struct DiskCapacity: Equatable, Sendable {
  let total: Int64
  let available: Int64
  var used: Int64 { total - available }

  init?(total: Int64, available: Int64) {
    guard total > 0, available >= 0 else { return nil }
    self.total = total
    self.available = min(available, total)
  }

  static func sample(_ folder: URL = .homeDirectory) -> Self? {
    guard let info = try? folder.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
      let total = info.volumeTotalCapacity, let available = info.volumeAvailableCapacity else { return nil }
    return Self(total: Int64(total), available: Int64(available))
  }

  // Match macOS disk advertising units (decimal GB/TB), with a compact
  // single-unit used/total label and a more precise accessible description.
  var label: String {
    let unit: (divisor: Double, suffix: String, format: String) = total >= 1_000_000_000_000
      ? (1_000_000_000_000, "TB", "%.1f")
      : total >= 1_000_000_000 ? (1_000_000_000, "GB", "%.0f") : (1_000_000, "MB", "%.0f")
    let locale = Locale(identifier: "en_US_POSIX")
    return String(format: unit.format, locale: locale, Double(used) / unit.divisor)
      + "/" + String(format: unit.format, locale: locale, Double(total) / unit.divisor) + " " + unit.suffix
  }

  var detail: String {
    func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    return "当前用户所在磁盘：已用约 " + size(used) + "，总计 " + size(total) + "，可用约 " + size(available)
  }
}

struct VitalSigns: Sendable {
  var disk: DiskCapacity?
  private var lastDiskSample: Double?
  var ticks: [UInt32] = []
  var traffic: (UInt64, UInt64, Double)?
  var cpu = "—", memory = "—", network = "—"

  mutating func sample() {
    var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / 4)
    var load = host_cpu_load_info()
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    let result = withUnsafeMutablePointer(to: &load) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
      }
    }
    if result == KERN_SUCCESS {
      let t = load.cpu_ticks
      let next = [t.0, t.1, t.2, t.3]
      let delta = zip(next, ticks).map { Double($0 &- $1) }
      let total = delta.reduce(0, +)
      if total > 0 { cpu = "\(Int(100 * (total - delta[2]) / total))%" }
      ticks = next
    }
    memory = SystemMemory.sample().map { SystemMemory.gigabytes($0.used) } ?? "—"
    var first: UnsafeMutablePointer<ifaddrs>?
    if getifaddrs(&first) == 0, let first {
      defer { freeifaddrs(first) }
      var rx: UInt64 = 0
      var tx: UInt64 = 0
      for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let i = ptr.pointee
        guard i.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
          String(cString: i.ifa_name).hasPrefix("en"),
          let d = i.ifa_data?.assumingMemoryBound(to: if_data.self).pointee
        else { continue }
        rx += UInt64(d.ifi_ibytes)
        tx += UInt64(d.ifi_obytes)
      }
      let now = ProcessInfo.processInfo.systemUptime
      if let (a, b, time) = traffic, now > time {
        let bytes = (rx &- a) & 0xffff_ffff
        let sent = (tx &- b) & 0xffff_ffff
        network = "↓" + Self.rate(bytes, now - time) + " ↑" + Self.rate(sent, now - time)
      }
      traffic = (rx, tx, now)
    }
    let now = ProcessInfo.processInfo.systemUptime
    if lastDiskSample.map({ now - $0 >= 10 }) ?? true {
      disk = DiskCapacity.sample()
      lastDiskSample = now
    }
  }
  var display: VitalDisplay {
    VitalDisplay(disk: disk, cpu: cpu, memory: memory, network: network)
  }
  static func rate(_ bytes: UInt64, _ seconds: Double) -> String {
    let kb = Double(bytes) / seconds / 1000
    return kb >= 1000 ? String(format: "%.1fM", kb / 1000) : "\(Int(kb))K"
  }
}

/// Only the displayed values enter SwiftUI state; counters and timestamps stay
/// in a background sampler scoped to the visible panel session.
struct VitalDisplay: Equatable, Sendable {
  var disk: DiskCapacity?
  var cpu = "—", memory = "—", network = "—"
}

actor VitalSampler {
  private var metrics = VitalSigns()

  func sample() -> VitalDisplay? {
    guard !Task.isCancelled else { return nil }
    metrics.sample()
    guard !Task.isCancelled else { return nil }
    return metrics.display
  }
}

@MainActor
final class IslandLive: NSObject, ObservableObject {
  static let event = Notification.Name("local.kyle.DropIsland.command")
  struct Row: Identifiable {
    enum Phase: Int { case attention, failed, running, completed }
    let id: String
    let message: String
    let phase: Phase
    let detail: String
    let origin: SessionLink?
    let page: URL?
    let generation = UUID()
    var date = Date()
    var result: URL?
    func age(at now: Date) -> String {
      let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
      if minutes == 0 { return "刚刚" }
      if minutes < 60 { return "\(minutes) 分钟前" }
      if minutes < 1440 { return "\(minutes / 60) 小时前" }
      return "\(minutes / 1440) 天前"
    }
  }
  @Published private(set) var rows: [Row] = []
  // History never contributes to the badge or the pending count.
  @Published private(set) var recent: [Row] = []
  private func remember(_ row: Row) {
    recent = [row] + recent.prefix(19)
  }
  func recordCompletion(_ title: String, result: URL? = nil, date: Date = Date(),
                        timerFinished: Bool = false) {
    if timerFinished {
      // Keep ordinary reminders out of the timer's three-beep sequence.
      lastSound = ProcessInfo.processInfo.systemUptime
    } else {
      soundReminder()
    }
    remember(Row(id: UUID().uuidString, message: title, phase: .completed,
                 detail: "", origin: nil, page: nil, date: date, result: result))
  }
  func removeHistory(_ generation: UUID? = nil) {
    let ids = Set(recent.filter { generation == nil || $0.generation == generation }.map(\.generation))
    recent.removeAll { ids.contains($0.generation) }
    rows.removeAll { ids.contains($0.generation) }
    update()
  }
  private(set) var jobs: [Int32: String] = [:]
  var failures: [String] { rows.filter { $0.phase == .failed }.map(\.message) }
  var success: String? { rows.first { $0.phase == .completed }?.message }
  var lastJob: String? { failures.first ?? success }
  var successDelay: Duration = .seconds(4)
  var attention: String? {
    let pending = rows.prefix { $0.phase == .attention }
    return pending.count > 1 ? "\(pending.count) 项待处理" : pending.first?.message
  }
  var changed = {}
  var playReminder: () -> Void = {}
  private var lastSound = -Double.infinity
  var allowSound: (String) -> Bool = { _ in true }
  var acceptEvent: (Bool) -> Bool = { _ in true }
  func soundReminder(_ source: String = "file") {
    guard allowSound(source) else { return }
    let now = ProcessInfo.processInfo.systemUptime
    guard now - lastSound >= 1.5 else { return }
    lastSound = now
    playReminder()
  }
  private var timer: Timer?
  private var missingPIDs: Set<Int32> = []
  var active: Bool { !rows.isEmpty }
  var webFlash: String? { rows.first { $0.id == "web.flash" }?.message }
  var badgePage: Row? {
    let pending = rows.prefix { $0.phase == .attention }
    if !pending.isEmpty { return pending.count == 1 && pending.first?.page != nil ? pending.first : nil }
    guard failures.isEmpty else { return nil }
    return rows.first { $0.id == "web.flash" && $0.page != nil }
  }
  var badge: String {
    if let attention { return attention }
    if failures.count > 1 { return "\(failures.count) 项异常" }
    if let failure = failures.first { return failure }
    if let webFlash { return webFlash }
    if jobs.count > 1 { return "\(jobs.count) 个任务" }
    return rows.first?.message ?? ""
  }
  func clearResults() {
    rows.removeAll { $0.phase != .running }
    update()
  }
  func dismiss(_ id: String) {
    rows.removeAll { $0.id == id && $0.phase != .running }
    update()
  }
  private func put(
    _ id: String, _ message: String, _ phase: Row.Phase,
    _ detail: String, _ origin: SessionLink?, page: URL? = nil
  ) {
    if phase != .running { soundReminder(id) }
    let item = Row(id: id, message: message, phase: phase, detail: detail, origin: origin, page: page)
    var next = rows.filter { $0.id != id }
    let i = next.firstIndex { $0.phase.rawValue >= phase.rawValue } ?? next.endIndex
    next.insert(item, at: i)
    if next.count > 128, let old = next.lastIndex(where: { $0.phase != .running }) {
      next.remove(at: old)
    }
    rows = next
    if phase == .completed {
      remember(item)
      Task { [weak self, successDelay] in
        try? await Task.sleep(for: successDelay)
        guard let self, self.rows.contains(where: { $0.generation == item.generation }) else {
          return
        }
        self.dismiss(id)
      }
    }
  }
  lazy var webAlerts: WebAlerts = {
    let alerts = WebAlerts()
    alerts.deliver = { [weak self] message, sticky, page in
      guard let self else { return }
      var id = sticky ? "web.sticky" : "web.flash"
      if sticky, let page {
        let pages = self.rows.filter { $0.page != nil && $0.phase == .attention }
        if let existing = pages.first(where: { $0.page == page }) { id = existing.id }
        else {
          if pages.count >= 16, let oldest = pages.last { self.dismiss(oldest.id) }
          id += "." + UUID().uuidString
        }
      }
      self.put(id, "网页 · " + message, sticky ? .attention : .completed, "", nil, page: page)
      self.update()
    }
    return alerts
  }()
  func organizationNotice(_ message: String, failed: Bool) {
    put("organizer", message, failed ? .failed : .completed, "", nil)
    update()
  }
  func listen() {
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(receive(_:)), name: Self.event, object: nil,
      suspensionBehavior: .deliverImmediately)
  }
  @objc func receive(_ note: Notification) {
    guard let payload = note.object as? String, payload.utf8.count <= 256 else { return }
    if let event = IslandAI(payload: payload) {
      let key = event.key
      let detail = key == event.source ? "" : "#" + String(key.suffix(6))
      switch event.kind {
      case "approval", "input":
        guard acceptEvent(true) else { return }
        put(key, event.message, .attention, detail, event.origin)
      case "resume", "done", "failed":
        // Disabling reminders must not strand a pending approval from the same session.
        let notify = event.kind != "resume" && acceptEvent(true)
        guard notify || rows.contains(where: { $0.id == key && $0.phase == .attention }) else { return }
        rows.removeAll { $0.id == key }
        guard notify else { break }
        if event.kind == "done" {
          put(key + ".done", event.message, .completed, detail, event.origin)
        } else {
          put(key + ".failed", event.message, .failed, detail, event.origin)
        }
      default: return
      }
      update()
      return
    }
    let fields = payload.split(separator: "|")
    guard fields.count == 3, let pid = Int32(fields[0]), pid > 1,
      fields[1].allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) })
    else { return }
    let name = String(fields[1].prefix(20))
    let key = "job.\(pid)"
    if fields[2] == "start", acceptEvent(false), jobs.count < 32 {
      missingPIDs.remove(pid)
      jobs[pid] = name
      put(key, name + " 运行中", .running, "PID \(pid)", SessionLink.ancestor(of: pid))
    } else if let code = UInt8(fields[2]), jobs[pid] == name {
      jobs[pid] = nil
      let origin = rows.first { $0.id == key }?.origin
      rows.removeAll { $0.id == key }
      put(
        key + "." + UUID().uuidString, code == 0 ? name + " 完成" : name + " 退出 \(code)",
        code == 0 ? .completed : .failed, "PID \(pid)", origin)
    } else {
      return
    }
    update()
  }
  func update() {
    if jobs.isEmpty {
      missingPIDs.removeAll()
      timer?.invalidate()
      timer = nil
    } else if timer == nil {
      let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          let previousCount = self.jobs.count
          // A normal exit notification may still be queued when the wrapper disappears.
          let missing = Set(self.jobs.keys.filter { kill($0, 0) != 0 && errno == ESRCH })
          for pid in missing.intersection(self.missingPIDs) {
            if let name = self.jobs[pid] {
              self.put("job.\(pid)", name + " 已中断", .failed, "PID \(pid)", nil)
            }
            self.jobs[pid] = nil
          }
          self.missingPIDs = missing
          if previousCount != self.jobs.count { self.update() }
        }
      }
      RunLoop.main.add(t, forMode: .common)
      timer = t
    }
    changed()
  }
}
