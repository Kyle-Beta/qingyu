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
    let mainBytes: UInt64
    let childCount: Int
    let searchName: String

    init(id: pid_t, name: String, bytes: UInt64, icon: NSImage?, quitTarget: MemoryAppControl.Target?,
         mainBytes: UInt64? = nil, childCount: Int = 0, searchName: String? = nil) {
      self.id = id
      self.name = name
      self.bytes = bytes
      self.icon = icon
      self.quitTarget = quitTarget
      self.mainBytes = mainBytes ?? bytes
      self.childCount = childCount
      self.searchName = MemorySnapshot.displayName(searchName) ?? name
    }
  }

  let system: SystemMemory?
  let own: UInt64?
  let applications: [Application]
  let skipped: Int
  let hasMore: Bool

  static func top(_ values: [pid_t: UInt64]) -> [pid_t] {
    top(values) { pid, _ in pid }
  }

  // Resolve only enough candidates to fill the visible list. An app can exit
  // between reading its footprint and resolving its name or icon.
  static func top<Row>(_ values: [pid_t: UInt64], limit: Int = 10,
                       resolving: (pid_t, UInt64) -> Row?) -> [Row] {
    let ranked = values.sorted {
      $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
    }
    var result = [Row]()
    for (pid, bytes) in ranked {
      if result.count >= limit || Task.isCancelled { break }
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

// Only follow direct parent links to helpers shipped inside the same bundle.
// A name match alone would also charge terminals for arbitrary child jobs.
enum MemoryChildren {
  struct Identity: Equatable {
    let parent: pid_t
    let owner: uid_t
    let seconds: UInt64
    let micros: UInt64
  }

  struct Usage {
    var bytes: UInt64 = 0
    var count = 0
    var executable: String?
  }

  private static func identity(of pid: pid_t) -> Identity? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
          info.pbi_pid == UInt32(pid), info.pbi_uid == info.pbi_ruid,
          info.pbi_start_tvsec > 0, let parent = pid_t(exactly: info.pbi_ppid) else { return nil }
    return Identity(parent: parent, owner: info.pbi_uid, seconds: info.pbi_start_tvsec,
                    micros: info.pbi_start_tvusec)
  }

  private static func executable(of pid: pid_t) -> String? {
    var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let length = buffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
    guard length > 0, length < buffer.count else { return nil }
    return String(bytes: buffer.prefix(Int(length)), encoding: .utf8)
  }

  private static let limit = 512
  private static func children(of pid: pid_t) -> [pid_t] {
    var ids = [pid_t](repeating: 0, count: limit)
    let bytes = ids.withUnsafeMutableBytes {
      proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), $0.baseAddress, Int32($0.count))
    }
    guard bytes > 0 else { return [] }
    return Array(ids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride))
  }

  private static func isHelper(_ path: String, in contents: String) -> Bool {
    guard path.hasPrefix(contents) else { return false }
    let parts = path.dropFirst(contents.count).split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count >= 5, let location = parts.first,
          ["Frameworks", "Helpers", "XPCServices"].contains(location),
          parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
          parts.dropLast(4).allSatisfy({ !$0.lowercased().hasSuffix(".app") && !$0.lowercased().hasSuffix(".xpc") }),
          parts[parts.count - 3] == "Contents", parts[parts.count - 2] == "MacOS" else { return false }
    let bundle = parts[parts.count - 4].lowercased()
    return bundle.hasSuffix(".xpc") || (bundle.hasSuffix(".app") && bundle.contains("helper"))
  }

  static func sample(pid: pid_t, bundle: String, independent: Set<pid_t>, user: uid_t = getuid(),
                     children: (pid_t) -> [pid_t] = children(of:),
                     identity: (pid_t) -> Identity? = identity(of:),
                     executable: (pid_t) -> String? = executable(of:),
                     footprint: (pid_t) -> UInt64? = SystemMemory.footprint(of:)) -> Usage {
    let contents = bundle + "/Contents/"
    let macOS = contents + "MacOS/"
    guard !Task.isCancelled, user != 0, pid > 1,
          let root = identity(pid), root.owner == user,
          let main = executable(pid), main.hasPrefix(macOS) else { return Usage() }
    let name = main.dropFirst(macOS.count)
    guard !name.isEmpty, !name.contains("/") else { return Usage() }
    var seen: Set<pid_t> = [pid]

    func visit(_ parent: pid_t, depth: Int) -> Usage {
      var result = Usage()
      guard depth < 4, !Task.isCancelled, seen.count <= limit else { return result }
      for child in children(parent) {
        guard !Task.isCancelled, seen.count <= limit else { break }
        guard child > 1, !independent.contains(child), seen.insert(child).inserted,
              let before = identity(child), before.owner == user, before.parent == parent,
              let path = executable(child), isHelper(path, in: contents),
              let bytes = footprint(child), bytes > 0 else { continue }
        let nested = visit(child, depth: depth + 1)
        // Discard the entire branch on exit, PID reuse, exec or reparenting.
        guard !Task.isCancelled, executable(child) == path, identity(child) == before,
              bytes <= .max - result.bytes, nested.bytes <= .max - result.bytes - bytes else { continue }
        result.bytes += bytes + nested.bytes
        result.count += 1 + nested.count
      }
      return result
    }

    var result = visit(pid, depth: 0)
    guard !Task.isCancelled, executable(pid) == main, identity(pid) == root else { return Usage() }
    result.executable = String(name)
    return result
  }
}

// One reader per open detail view. Resolving bundle paths and app icons may
// involve Launch Services, so refresh those separately from the byte counters.
actor MemorySampler {
  private var observation: NSKeyValueObservation?
  private var needsReload = true
  private var candidates = [(app: NSRunningApplication, bundle: String)]()
  private var nestedApps = [NSRunningApplication]()
  private typealias Icon = (app: NSRunningApplication, image: NSImage)
  private var icons = [pid_t: Icon]()

  private func invalidate() { needsReload = true }

  static func mainBundle(_ url: URL?) -> Bool {
    guard let url, url.isFileURL, url.pathExtension.lowercased() == "app" else { return false }
    return !url.path.localizedCaseInsensitiveContains(".app/Contents/")
  }

  func sample(all: Bool = false) -> MemorySnapshot? {
    autoreleasepool {
      guard !Task.isCancelled else { return nil }
      if observation == nil {
        observation = NSWorkspace.shared.observe(\.runningApplications, options: []) {
          [weak self] _, _ in Task { await self?.invalidate() }
        }
      }
      guard !Task.isCancelled else { return nil }
      if needsReload { reload(NSWorkspace.shared.runningApplications) }
      return snapshot(all: all)
    }
  }

  // Observe just the workspace. Even ineligible apps can become regular apps
  // without a launch, and their NSRunningApplication wrappers can be transient.
  // Cache bundle checks and re-read eligibility on each visible sample.
  func reload(_ applications: [NSRunningApplication]) {
    candidates.removeAll(keepingCapacity: true)
    nestedApps.removeAll(keepingCapacity: true)
    icons.removeAll()
    for app in applications {
      guard !Task.isCancelled else { return }
      guard let url = app.bundleURL else { continue }
      if Self.mainBundle(url) { candidates.append((app, url.path)) }
      else if url.isFileURL { nestedApps.append(app) }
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

  func snapshot(all: Bool = false) -> MemorySnapshot? {
    var targets = [pid_t: NSRunningApplication]()
    var sizes = [pid_t: UInt64]()
    var skipped = 0
    var extras = [pid_t: MemoryChildren.Usage]()
    var independent = Set<pid_t>()
    for app in nestedApps {
      guard !Task.isCancelled else { return nil }
      if !app.isTerminated, app.activationPolicy == .regular { independent.insert(app.processIdentifier) }
    }
    // A separate application with its own row must never also count as a helper.
    for (app, _) in candidates {
      guard !Task.isCancelled else { return nil }
      if !app.isTerminated { independent.insert(app.processIdentifier) }
    }
    for (app, bundle) in candidates {
      guard !Task.isCancelled else { return nil }
      guard !app.isTerminated else { needsReload = true; continue }
      guard app.activationPolicy != .prohibited else { continue }
      let pid = app.processIdentifier
      guard pid > 0 else { continue }
      if let bytes = SystemMemory.footprint(of: pid) {
        var usage = MemoryChildren.Usage()
        if pid != getpid() {
          usage = MemoryChildren.sample(pid: pid, bundle: bundle, independent: independent)
          if usage.bytes > .max - bytes { usage = MemoryChildren.Usage() }
        }
        extras[pid] = usage
        sizes[pid] = bytes + usage.bytes
        targets[pid] = app
      } else if !app.isTerminated && app.processIdentifier == pid {
        skipped += 1
      } else { needsReload = true }
    }
    var nextIcons = [pid_t: Icon]()
    let rows: [MemorySnapshot.Application] = MemorySnapshot.top(sizes, limit: all ? sizes.count : 10) { pid, bytes in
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
      let target = MemoryAppControl.target(app, name: name)
      guard current(app, pid: pid) else { return nil }
      let usage = extras[pid] ?? MemoryChildren.Usage()
      // Launch Services can report the English bundle name for our Chinese UI.
      let own = pid == getpid()
      return .init(id: pid, name: own ? "轻屿" : name, bytes: bytes, icon: icon, quitTarget: target,
                   mainBytes: bytes - usage.bytes, childCount: usage.count,
                   searchName: own ? "Islet" : usage.executable)
    }
    guard !Task.isCancelled else { return nil }
    icons = nextIcons
    return MemorySnapshot(system: SystemMemory.sample(), own: sizes[getpid()] ?? SystemMemory.footprint(),
                          applications: rows, skipped: skipped,
                          hasMore: !all && rows.count == 10 && sizes.count > rows.count)
  }
}
