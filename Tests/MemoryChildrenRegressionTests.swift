import AppKit

// Synthetic PIDs and paths only. No workspace discovery or app control.
@MainActor func checkMemoryChildren() async throws {
  typealias Identity = MemoryChildren.Identity
  let bundle = "/Applications/Fixture.app"
  let main = bundle + "/Contents/MacOS/Fixture"
  let helper = bundle + "/Contents/Frameworks/Engine.framework/Versions/A/Helpers/Fixture Helper.app/Contents/MacOS/Fixture Helper"
  let xpc = bundle + "/Contents/XPCServices/Render.xpc/Contents/MacOS/Render"
  let root = Identity(parent: 1, owner: 501, seconds: 10, micros: 0)
  let child = Identity(parent: 10, owner: 501, seconds: 11, micros: 0)
  let grandchild = Identity(parent: 11, owner: 501, seconds: 12, micros: 0)
  let paths: [pid_t: String] = [
    10: main, 11: helper, 12: xpc, 13: "/bin/zsh", 14: main,
    15: helper.replacingOccurrences(of: "Fixture.app", with: "Fixture.app.old"),
    16: helper.replacingOccurrences(of: "Fixture Helper.app", with: "Another.app"),
    17: helper.replacingOccurrences(of: "Frameworks/", with: "Library/LoginItems/"),
    18: helper.replacingOccurrences(of: "Frameworks/", with: "Frameworks/../"),
    19: helper, 20: helper, 21: helper, 22: helper, 23: helper
  ]
  var reads = [pid_t]()
  let usage = MemoryChildren.sample(pid: 10, bundle: bundle, independent: [19], user: 501,
    children: { pid in
      switch pid {
      case 10: return [11, 11] + Array(13...24)
      case 11: return [12, 10]
      case 12: return []
      default: preconditionFailure("Skipped or unverified branches must never be traversed")
      }
    }, identity: { pid in
      switch pid {
      case 10: return root
      case 12, 20: return grandchild
      case 21: return Identity(parent: 10, owner: 502, seconds: 11, micros: 0)
      case 22: return nil
      default: return child
      }
    }, executable: { paths[$0] }, footprint: { pid in
      reads.append(pid)
      return pid == 23 ? nil : UInt64(pid)
    })
  precondition(usage.count == 2 && usage.bytes == 23 && usage.executable == "Fixture")
  precondition(reads == [11, 12, 23])
  let row = MemorySnapshot.Application(id: 10, name: "测试", bytes: 100 + usage.bytes, icon: nil,
    quitTarget: nil, mainBytes: 100, childCount: usage.count, searchName: usage.executable)
  precondition(row.searchName == "Fixture" && row.mainBytes == 100 && row.childCount == 2)
  precondition(MemorySnapshot.top([row.id: row.bytes, 200: 115]) == [10, 200])
  let fallback = MemorySnapshot.Application(id: 10, name: "测试", bytes: 100, icon: nil, quitTarget: nil)
  precondition(fallback.searchName == fallback.name && fallback.mainBytes == 100 && fallback.childCount == 0)

  // A process can disappear, change executable or be replaced while reading its descendants.
  for unstable in [pid_t(10), 11] {
    for execChange in [true, false] {
      var changed = false
      let result = MemoryChildren.sample(pid: 10, bundle: bundle, independent: [], user: 501,
        children: { $0 < 12 ? [$0 + 1] : [] }, identity: { pid in
          let value = pid == 10 ? root : (pid == 11 ? child : grandchild)
          guard !execChange, changed, pid == unstable else { return value }
          return Identity(parent: value.parent, owner: value.owner, seconds: value.seconds, micros: 1)
        }, executable: { pid in
          execChange && changed && pid == unstable ? "/bin/sh" : paths[pid]
        }, footprint: { pid in changed = pid == 12; return 1 })
      precondition(changed && result.count == 0 && result.bytes == 0)
      precondition(result.executable == (unstable == 10 ? nil : "Fixture"))
    }
  }
  let wrongUser = MemoryChildren.sample(pid: 10, bundle: bundle, independent: [], user: 502,
    children: { _ in preconditionFailure() }, identity: { _ in root },
    executable: { _ in preconditionFailure() }, footprint: { _ in preconditionFailure() })
  precondition(wrongUser.count == 0 && wrongUser.executable == nil)
  let bounded = MemoryChildren.sample(pid: 10, bundle: bundle, independent: [], user: 501,
    children: { pid in pid == 10 ? Array(11...1010) : [] }, identity: { $0 == 10 ? root : child },
    executable: { $0 == 10 ? main : helper }, footprint: { _ in 1 })
  precondition(bounded.count == 512 && bounded.bytes == 512)
  let cancelled = await Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return MemoryChildren.sample(pid: 10, bundle: bundle, independent: [], user: 501,
      children: { _ in preconditionFailure() }, identity: { _ in preconditionFailure() },
      executable: { _ in preconditionFailure() }, footprint: { _ in preconditionFailure() })
  }.value
  precondition(cancelled.count == 0 && cancelled.executable == nil)
  print("PASS · verified nested helpers, deduplication, PID reuse, executable changes and search names")
}
