import AppKit

extension Model {
  func openWebReminder(_ row: IslandLive.Row) {
    guard let url = row.page, (live.rows + live.recent).contains(where: { $0.generation == row.generation }),
      let origin = WebAlerts.origin(live.webAlerts.source),
      WebAlerts.page(url.absoluteString, origin: origin) == url
    else { error = "提醒来源已更改，请检查网页设置"; present(); return }
    guard NSWorkspace.shared.open(url) else {
      present()
      error = "无法打开网页，请检查默认浏览器"
      return
    }
    if !pinned { hide() }
  }
}
