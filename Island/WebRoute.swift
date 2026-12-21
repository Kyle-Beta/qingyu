import AppKit
import Carbon

extension WebAlerts {
  // Pass the page as event data, never as executable script text.
  static let focusScript = """
    on focuspage(targetURL)
      with timeout of 2 seconds
        tell application id "com.google.Chrome"
          repeat with w in windows
            if mode of w is "normal" then
              set n to 0
              repeat with t in tabs of w
                set n to n + 1
                considering case
                  if (URL of t as text) is targetURL then
                    set active tab index of w to n
                    set minimized of w to false
                    set index of w to 1
                    activate
                    return true
                  end if
                end considering
              end repeat
            end if
          end repeat
        end tell
      end timeout
      return false
    end focuspage
    """

  static func openPage(_ url: URL) -> Bool {
    if chromeAllowed(prompt: false), let script = NSAppleScript(source: focusScript) {
      let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite),
        eventID: AEEventID(kASSubroutineEvent), targetDescriptor: nil,
        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
      event.setParam(NSAppleEventDescriptor(string: "focuspage"), forKeyword: AEKeyword(keyASSubroutineName))
      let arguments = NSAppleEventDescriptor.list()
      arguments.insert(NSAppleEventDescriptor(string: url.absoluteString), at: 1)
      event.setParam(arguments, forKeyword: AEKeyword(keyDirectObject))
      var error: NSDictionary?
      if script.executeAppleEvent(event, error: &error).booleanValue { return true }
    }
    return NSWorkspace.shared.open(url)
  }
}

extension Model {
  func openWebReminder(_ row: IslandLive.Row) {
    guard let url = row.page, (live.rows + live.recent).contains(where: { $0.generation == row.generation }),
      let origin = WebAlerts.origin(live.webAlerts.source),
      WebAlerts.page(url.absoluteString, origin: origin) == url
    else { error = "提醒来源已更改，请检查网页设置"; present(); return }
    guard WebAlerts.openPage(url) else {
      present()
      error = "无法打开网页，请检查默认浏览器"
      return
    }
    if !pinned { hide() }
  }
}
