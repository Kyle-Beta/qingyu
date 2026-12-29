import AppKit

@MainActor
func checkNoticeLayoutAndRouting() {
  let visible = NSRect(x: -1920, y: -200, width: 1880, height: 1050)
  let frame = BriefNotice.frame(in: visible)
  precondition(frame == NSRect(x: visible.maxX - 350, y: visible.maxY - 86, width: 336, height: 72))
  let narrow = NSRect(x: 2000, y: 70, width: 290, height: 520)
  let compact = BriefNotice.frame(in: narrow)
  precondition(narrow.contains(compact) && compact.width > 0 && compact.maxX == narrow.maxX - 14)
  let badge = NSRect(x: visible.maxX - 180, y: visible.maxY - 46, width: 168, height: 40)
  let lower = BriefNotice.frame(in: visible, avoiding: badge)
  precondition(visible.contains(lower) && lower.maxX == frame.maxX && lower.maxY <= badge.minY)
  precondition(BriefNotice.frame(in: visible, avoiding: badge.offsetBy(dx: -850, dy: 0)) == frame)

  let model = Model()
  let live = model.live
  model.error = "private/path"
  precondition(model.badgeNotice?.message == "点按查看提示")
  model.error = ""
  let pid = ProcessInfo.processInfo.processIdentifier
  live.receive(Notification(name: IslandLive.event, object: "\(pid)|build|start"))
  precondition(model.badgeShowsLive && model.badgeNotice == nil)
  let page = URL(string: "https://example.org/report")!
  live.webAlerts.deliver("已生成报表", false, page)
  precondition(model.badgeNotice?.message == "已生成报表" && live.badgePage?.page == page)
  live.receive(Notification(name: IslandLive.event, object: "ai|codex|approval"))
  precondition(model.badgeNotice?.message == "Codex 等待审批" && live.badgePage == nil)
  live.clearResults()
  precondition(model.badgeNotice == nil)
  live.receive(Notification(name: IslandLive.event, object: "\(pid)|build|0"))
  precondition(model.badgeNotice?.message == "build 完成")
  live.organizationNotice("整理失败", failed: true)
  precondition(model.badgeNotice?.message == "整理失败")
  live.clearResults()
  precondition(model.badgeNotice == nil && !model.hasBadgeContent)
  print("PASS · notice layout, web routing, pending and failed tasks, progress and completion")
}

@MainActor
func checkSideNotices(_ desktop: Desktop) async throws {
  checkNoticeLayoutAndRouting()
  let notice = desktop.model.notice
  defer { notice.dismiss() }
  let key = NSApp.keyWindow
  notice.show("已复制，按 ⌘V 粘贴", for: .paste, duration: 0.05)
  guard let first = notice.panel, first.isVisible else { preconditionFailure("Missing paste notice") }
  precondition(first.ignoresMouseEvents && first.styleMask.contains(.nonactivatingPanel))
  precondition(!first.isKeyWindow && NSApp.keyWindow === key)

  notice.show("窗口受应用尺寸或位置限制", for: .split, duration: 0.65)
  notice.dismiss(.paste)
  try await Task.sleep(for: .milliseconds(220))
  precondition(notice.isVisible && notice.kind == .split)
  precondition(notice.panel === first || !first.isVisible)
  let limit = ContinuousClock.now + .seconds(3)
  while notice.isVisible, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
  precondition(!notice.isVisible && notice.kind == nil)

  notice.show("已放入 2 项", for: .drop)
  notice.dismiss(.shelf)
  precondition(notice.isVisible && notice.kind == .drop)
  notice.dismiss(.drop)
  precondition(!notice.isVisible && notice.kind == nil)
  let avoidFullScreen = desktop.model.avoidFullScreen
  defer { desktop.model.avoidFullScreen = avoidFullScreen }
  desktop.model.avoidFullScreen = false
  desktop.model.showShelfFeedback("已保存 1 项")
  precondition(notice.kind == .shelf && desktop.model.shelfFeedback.isEmpty)
  notice.suspended = true
  precondition(!notice.isVisible && !notice.show("不应显示", for: .memory))
  notice.suspended = false
  print("PASS · right-side notice layout, focus, replacement, expiry and scoped dismissal")
}
