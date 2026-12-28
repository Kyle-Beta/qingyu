import AppKit
import Darwin

struct SystemMemory: Equatable {
  let total: UInt64
  let applications: UInt64
  let wired: UInt64
  let compressed: UInt64
  var used: UInt64 { applications + wired + compressed }
  var available: UInt64 { total - used }
  var percent: Int { Int((Double(used) / Double(total) * 100).rounded()) }

  // Anonymous pages exclude file-backed caches. The kernel's counters can
  // move during sampling, so clamp both subtraction and the stacked bar.
  init?(total: UInt64, pages: vm_statistics64, pageSize: UInt32) {
    guard total > 0, pageSize > 0 else { return nil }
    let size = UInt64(pageSize)
    self.total = total
    wired = min(total, UInt64(pages.wire_count) * size)
    compressed = min(total - wired, UInt64(pages.compressor_page_count) * size)
    let internalPages = pages.internal_page_count
    let anonymous = internalPages - min(pages.purgeable_count, internalPages)
    applications = min(total - wired - compressed, UInt64(anonymous) * size)
  }

  static func sample() -> Self? {
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    var vm = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &vm) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics64(host, HOST_VM_INFO64, $0, &count)
      }
    }
    // The host page size matches HOST_VM_INFO64 even under Rosetta.
    var pageSize = vm_size_t()
    guard status == KERN_SUCCESS, host_page_size(host, &pageSize) == KERN_SUCCESS,
          let size = UInt32(exactly: pageSize) else { return nil }
    return Self(total: ProcessInfo.processInfo.physicalMemory, pages: vm, pageSize: size)
  }

  static func gigabytes(_ bytes: UInt64) -> String {
    String(format: "%.1f GB", Double(bytes) / 1_073_741_824)
  }

  static func footprint(of pid: pid_t = getpid()) -> UInt64? {
    guard pid > 0 else { return nil }
    var info = rusage_info_v2()
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
      }
    }
    guard result == 0, info.ri_phys_footprint > 0 else { return nil }
    return info.ri_phys_footprint
  }
}

// This snapshot lives only in the explicitly opened detail view. Never send
// application names to history, settings, logs or any external service.
struct MemorySnapshot {
  struct Application: Identifiable {
    let id: pid_t
    let name: String
    let bytes: UInt64
    let icon: NSImage?
    let quitTarget: MemoryAppControl.Target?
  }

  let system: SystemMemory?
  let own: UInt64?
  let applications: [Application]
  let skipped: Int

  static func top(_ values: [pid_t: UInt64]) -> [pid_t] {
    top(values) { pid, _ in pid }
  }

  // Resolve only enough candidates to fill the visible list. An app can exit
  // between reading its footprint and resolving its name or icon.
  static func top<Row>(_ values: [pid_t: UInt64], resolving: (pid_t, UInt64) -> Row?) -> [Row] {
    let ranked = values.sorted {
      $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
    }
    var result = [Row]()
    for (pid, bytes) in ranked {
      if result.count == 10 || Task.isCancelled { break }
      if pid > 0, bytes > 0, let row = resolving(pid, bytes) { result.append(row) }
    }
    return result
  }

  static func displayName(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let name = String(raw.unicodeScalars.prefix(256))
      .components(separatedBy: CharacterSet.controlCharacters.union(.newlines))
      .joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return name.isEmpty ? nil : name
  }
}

// One reader per open detail view. Resolving bundle paths and app icons may
// involve Launch Services, so refresh those separately from the byte counters.
actor MemorySampler {
  private var observation: NSKeyValueObservation?
  private var needsReload = true
  private var candidates = [NSRunningApplication]()
  private typealias Icon = (app: NSRunningApplication, image: NSImage)
  private var icons = [pid_t: Icon]()

  private func invalidate() { needsReload = true }

  static func mainBundle(_ url: URL?) -> Bool {
    guard let url, url.isFileURL, url.pathExtension.lowercased() == "app" else { return false }
    return !url.path.localizedCaseInsensitiveContains(".app/Contents/")
  }

  func sample() -> MemorySnapshot? {
    autoreleasepool {
      guard !Task.isCancelled else { return nil }
      if observation == nil {
        observation = NSWorkspace.shared.observe(\.runningApplications, options: []) {
          [weak self] _, _ in Task { await self?.invalidate() }
        }
      }
      guard !Task.isCancelled else { return nil }
      if needsReload { reload(NSWorkspace.shared.runningApplications) }
      return snapshot()
    }
  }

  // Observe just the workspace. Even ineligible apps can become regular apps
  // without a launch, and their NSRunningApplication wrappers can be transient.
  // Cache bundle checks and re-read eligibility on each visible sample.
  func reload(_ applications: [NSRunningApplication]) {
    candidates.removeAll(keepingCapacity: true)
    icons.removeAll()
    for app in applications {
      guard !Task.isCancelled else { return }
      if Self.mainBundle(app.bundleURL) { candidates.append(app) }
    }
    needsReload = false
  }

  // Launch Services can take long enough for a process to exit or change PID.
  // Check again between lookups so a cancelled read never starts another one.
  private func current(_ app: NSRunningApplication, pid: pid_t) -> Bool {
    guard !Task.isCancelled else { return false }
    guard !app.isTerminated, app.processIdentifier == pid, app.activationPolicy != .prohibited else {
      needsReload = true
      return false
    }
    return true
  }

  func snapshot() -> MemorySnapshot? {
    var targets = [pid_t: NSRunningApplication]()
    var sizes = [pid_t: UInt64]()
    var skipped = 0
    for app in candidates {
      guard !Task.isCancelled else { return nil }
      guard !app.isTerminated else { needsReload = true; continue }
      guard app.activationPolicy != .prohibited else { continue }
      let pid = app.processIdentifier
      guard pid > 0 else { continue }
      if let bytes = SystemMemory.footprint(of: pid) {
        sizes[pid] = bytes
        targets[pid] = app
      } else if !app.isTerminated && app.processIdentifier == pid {
        skipped += 1
      } else { needsReload = true }
    }
    var nextIcons = [pid_t: Icon]()
    let rows: [MemorySnapshot.Application] = MemorySnapshot.top(sizes) { pid, bytes in
      guard let app = targets[pid], current(app, pid: pid) else { return nil }
      let name = MemorySnapshot.displayName(app.localizedName)
      guard current(app, pid: pid) else { return nil }
      guard let name else {
        skipped += 1
        return nil
      }
      let icon: NSImage?
      if let cached = icons[pid], cached.app === app {
        icon = cached.image
      } else {
        icon = app.icon
        guard current(app, pid: pid) else { return nil }
      }
      if let icon { nextIcons[pid] = (app, icon) }
      let quitTarget = MemoryAppControl.target(app, name: name)
      guard current(app, pid: pid) else { return nil }
      return .init(id: pid, name: name, bytes: bytes, icon: icon, quitTarget: quitTarget)
    }
    guard !Task.isCancelled else { return nil }
    icons = nextIcons
    return MemorySnapshot(system: SystemMemory.sample(), own: sizes[getpid()] ?? SystemMemory.footprint(),
                          applications: rows, skipped: skipped)
  }
}
