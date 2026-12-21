import AppKit

// Interactive smoke test. A drag origin and the real DropArea share one window.
@main @MainActor
enum DropHarness {
  final class Origin: NSView, NSDraggingSource {
    var url: URL!
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {
      let item = NSDraggingItem(pasteboardWriter: url as NSURL)
      let point = convert(event.locationInWindow, from: nil)
      item.setDraggingFrame(
        NSRect(x: point.x, y: point.y, width: 28, height: 28),
        contents: NSWorkspace.shared.icon(forFile: url.path))
      beginDraggingSession(with: [item], event: event, source: self)
    }
    func draggingSession(
      _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation { .copy }
  }
  static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let menu = NSMenu()
    let appMenu = NSMenu()
    let item = NSMenuItem()
    menu.addItem(item)
    item.submenu = appMenu
    appMenu.addItem(
      withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    app.mainMenu = menu
    let model = Model()
    let panel = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 510, height: 510),
      styleMask: [.titled, .closable], backing: .buffered, defer: false)
    panel.title = "拖入测试"
    let area = DropArea(model: model)
    area.setFrameOrigin(NSPoint(x: 10, y: 102))
    panel.contentView!.addSubview(area)
    let label = NSTextField(labelWithString: "⬆︎  拖动此处的测试图片到上方面板")
    label.frame = NSRect(x: 120, y: 28, width: 300, height: 34)
    panel.contentView!.addSubview(label)
    let origin = Origin(frame: NSRect(x: 20, y: 10, width: 470, height: 80))
    if let file = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("/") }) {
      origin.url = URL(fileURLWithPath: file)
    } else if let sample = Bundle.main.url(forResource: "Sample", withExtension: "png") {
      origin.url = sample
    } else {
      print("Provide an absolute path to a sample image, or bundle Sample.png.")
      return
    }
    panel.contentView!.addSubview(origin)
    panel.isReleasedWhenClosed = false
    DispatchQueue.main.async {
      panel.center()
      panel.makeKeyAndOrderFront(nil)
      app.activate(ignoringOtherApps: true)
    }
    if let delay = ProcessInfo.processInfo.environment["DROP_TEST_TIMEOUT"].flatMap(Double.init) {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { app.terminate(nil) }
    }
    defer { model.discardClipboardFiles() }
    withExtendedLifetime(panel) { app.run() }
  }
}
