import AppKit

@MainActor
func checkMemoryBrowser() {
  typealias App = MemorySnapshot.Application
  let browser = MemoryBrowser()
  let name = "测试浏览器"
  func fixture(_ launch: TimeInterval, bytes: UInt64, pid: pid_t = 9021) -> App {
    let target = MemoryAppControl.Target(app: .current, pid: pid, bundleID: "test.memory.browser",
      bundlePath: "/Applications/Browser.app", launchedAt: Date(timeIntervalSince1970: launch), name: name)
    return App(id: pid, name: name, bytes: bytes, icon: nil, quitTarget: target,
               mainBytes: 3, childCount: 2, searchName: "Browser")
  }
  let small = fixture(100, bytes: 9)
  let readOnly = (1...11).map { number in
    App(id: pid_t(7700 + number), name: "工具 \(number)", bytes: UInt64(80 - number), icon: nil, quitTarget: nil)
  }
  let apps = readOnly + [small]
  precondition(browser.rows(in: apps).count == 10 && !browser.requiresAll)
  for query in ["浏览器", "  bROwser ", "9021"] {
    browser.query = query
    precondition(browser.requiresAll && browser.rows(in: apps).map(\.id) == [9021])
  }
  browser.query = "902"
  precondition(browser.rows(in: apps).isEmpty)
  browser.query = "工具"
  browser.onlyQuittable = true
  precondition(browser.rows(in: apps).isEmpty)
  browser.query = " "
  precondition(browser.rows(in: apps).map(\.id) == [9021])
  browser.clearFilters()
  browser.showAll = true
  browser.hold(browser.rows(in: apps))
  let updated = fixture(100, bytes: 120)
  let refreshed = browser.rows(in: [updated] + readOnly.dropFirst())
  precondition(refreshed.count == 12 && refreshed.first?.stale == true)
  precondition(refreshed.last?.app.bytes == 120 && refreshed.last?.stale == false)
  let relaunched = fixture(101, bytes: 140)
  precondition(browser.rows(in: [relaunched] + readOnly).last?.stale == true)
  browser.release()
  precondition(browser.rows(in: [relaunched] + readOnly).first?.app.bytes == 140)
  browser.hold(browser.rows(in: apps))
  browser.query = "浏览"
  precondition(!browser.holdingOrder)
  browser.message = "退出提示"
  browser.reset()
  precondition(!browser.requiresAll && browser.message.isEmpty && browser.query.isEmpty)

  // Two instances with the same name must be selectable independently.
  let peer = fixture(100, bytes: 125, pid: 9022)
  let first = small.quitTarget!, second = peer.quitTarget!
  browser.reconcile([peer] + apps)
  browser.toggle(first) // Below the top ten, not a visible choice.
  precondition(browser.selected.isEmpty)
  browser.toggle(second)
  browser.showAll = true
  browser.toggle(first)
  precondition(browser.selected == [second, first] && browser.selectedBytes == 134)
  browser.toggle(second)
  precondition(!browser.isSelected(second) && browser.isSelected(first))
  browser.toggle(second)
  browser.showAll = false
  let fallen = readOnly + [peer, small]
  browser.reconcile(fallen)
  let retained = browser.rows(in: fallen)
  precondition(retained.count == 12 && retained.suffix(2).map(\.id) == [peer.id, small.id])
  browser.hold(retained)
  browser.reconcile([peer, updated] + readOnly)
  precondition(browser.selected == [first, second] && browser.selectedBytes == 245)
  browser.reconcile([peer, relaunched] + readOnly)
  precondition(browser.selected == [second] && browser.selectedBytes == 125)
  browser.toggle(first)
  browser.toggle(relaunched.quitTarget!) // A stale slot cannot select either instance.
  precondition(browser.selected == [second])
  browser.release()
  browser.toggle(relaunched.quitTarget!)
  precondition(browser.selectedBytes == 265)
  let protected = App(id: peer.id, name: name, bytes: 125, icon: nil, quitTarget: nil)
  browser.reconcile([protected, relaunched])
  precondition(browser.selected == [relaunched.quitTarget!])
  browser.reconcile([])
  precondition(browser.selected.isEmpty && browser.selectedBytes == 0)

  browser.reconcile([fixture(100, bytes: .max), peer])
  browser.toggle(first)
  browser.toggle(second)
  precondition(browser.selectedBytes == .max)
  browser.query = "浏览器"
  precondition(browser.selected.isEmpty)
  browser.toggle(second)
  browser.query = " 浏览器 "
  precondition(browser.isSelected(second))
  browser.onlyQuittable = true
  precondition(browser.selected.isEmpty)
  browser.toggle(first)
  browser.clearSelection()
  precondition(browser.selected.isEmpty && browser.selectedBytes == 0)
  browser.toggle(second)
  browser.reset()
  browser.toggle(second)
  precondition(browser.selected.isEmpty && !browser.requiresAll)
  print("PASS · multi-select validates instances, protects hidden rows, refreshes usage and drops stale targets")

  let rounded = MemoryCleanup.Report(before: 44_760 * 1_048_576 / 1000, after: 44_540 * 1_048_576 / 1000,
                                     thumbnails: 1, recognitions: 0)
  precondition(rounded.comparison == "44.8 MB → 44.5 MB" && rounded.summary == "净减 0.3 MB")
  let smaller = MemoryCleanup.Report(before: 1_048_576 + 52_429, after: 1_048_576, thumbnails: 0, recognitions: 0)
  precondition(smaller.summary == "占用基本不变")
  let report = MemoryCleanup.Report(before: 1024, after: 1024, thumbnails: 0, recognitions: 0,
                                   filterCacheReleased: true)
  precondition(report.notice == "已清 1 项 · 占用基本不变" && report.cacheSummary.contains("贴图滤镜缓存"))
  print("PASS · memory filtering, locked live rows, PID reuse, reset and filter cache accounting")
}
