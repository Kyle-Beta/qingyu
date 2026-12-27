// Run in a graphical session with -D INTEGRATION. Optional first argument is a PNG output path.
import AppKit
import SwiftUI

@main @MainActor struct MenuSmoke {
  static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
      do {
        try await runSmoke()
        exit(0)
      } catch { fatalError(String(describing: error)) }
    }
    app.run()
    exit(2)
  }
  static func runSmoke() async throws {
    let desktop = Desktop()
    desktop.applicationWillFinishLaunching(
      Notification(name: NSApplication.willFinishLaunchingNotification))
    desktop.status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    defer { NSStatusBar.system.removeStatusItem(desktop.status) }
    let b = desktop.status.button!
    b.image = IslandMark.template
    b.target = desktop
    b.action = #selector(Desktop.toggle)
    b.sendAction(on: [.leftMouseUp, .rightMouseUp])
    try await Task.sleep(for: .milliseconds(180))
    let panel = desktop.panel!
    b.performClick(nil)
    guard let rect = desktop.menuAnchor else { fatalError("No menu anchor") }
    print("Status frame", rect, "popup", panel.frame)
    precondition(panel.isVisible && abs(panel.frame.maxY - rect.minY) <= 6)
    if desktop.model.motion && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      let layer = panel.contentView!.subviews.first!.layer!
      var icons = Set<Data>()
      var scales: [CGFloat] = []
      var alpha: [Float] = []
      for _ in 0..<30 {
        try await Task.sleep(for: .milliseconds(16))
        if let icon = b.image {
          precondition(icon.isTemplate && icon.size == IslandMark.template.size)
          if let data = icon.tiffRepresentation { icons.insert(data) }
        }
        if let frame = layer.presentation() {
          scales.append(frame.transform.m11)
          alpha.append(frame.opacity)
        }
      }
      print("Distinct opening icon frames", icons.count)
      precondition(icons.count >= 5 && b.image !== IslandMark.template)
      precondition(scales.count > 3 && scales.min()! < 0.58 && scales.last! > 0.96)
      precondition(alpha.min()! < 0.95 && alpha.last! > 0.98)
    }
    try await Task.sleep(for: .milliseconds(300))
    b.performClick(nil)
    try await Task.sleep(for: .milliseconds(30))
    b.performClick(nil)
    try await Task.sleep(for: .milliseconds(320))
    precondition(panel.isVisible)
    // performClick itself can block while AppKit highlights the status button.
    // Dispatch its action synchronously to sample the entire closing transition.
    _ = b.sendAction(b.action!, to: b.target)
    var closingIcons = Set<Data>()
    var closing: [CGFloat] = []
    for _ in 0..<25 {
      try await Task.sleep(for: .milliseconds(16))
      if let data = b.image?.tiffRepresentation { closingIcons.insert(data) }
      if panel.isVisible, let frame = panel.contentView?.subviews.first?.layer?.presentation() {
        closing.append(frame.transform.m11)
      }
    }
    print("Distinct closing icon frames", closingIcons.count)
    fflush(stdout)
    if desktop.model.motion && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      precondition(closingIcons.count >= 5)
      precondition(closing.contains { $0 < 0.4 && $0 > 0.08 })
    }
    precondition(!panel.isVisible && desktop.menuAnchor == nil && b.image === IslandMark.template)
    print("PASS · NSStatusItem button, anchored opening, rapid close/reopen and final dismissal")
    desktop.openPanel()
    precondition(panel.isVisible && desktop.menuAnchor == nil)
    b.performClick(nil)
    precondition(panel.isVisible && desktop.menuAnchor != nil)
    try await Task.sleep(for: .milliseconds(400))
    let screen = desktop.lastScreen!
    let frame = screen.frame
    let pointer = NSPoint(x: frame.midX, y: frame.maxY - 5)
    let placeholder = NSRect(x: frame.minX + 8, y: frame.minY - 11, width: 22, height: 22)
    let fallback = Desktop.statusAnchor(placeholder, on: screen, pointer: pointer)
    precondition(fallback.contains(pointer) && fallback.maxY == frame.maxY)
    let straddling = placeholder.offsetBy(dx: 0, dy: frame.height)
    precondition(Desktop.statusAnchor(straddling, on: screen, pointer: pointer) == fallback)
    precondition(Desktop.statusAnchor(.zero, on: screen, pointer: pointer).contains(pointer))
    // Simulate a neighboring item resizing after the original menu opened.
    // Keep the live button and dispatch synchronously to exercise the reversal.
    let current = desktop.menuAnchor!
    let shifted = current.offsetBy(dx: current.midX > frame.midX ? -72 : 72, dy: 0)
    precondition(!shifted.intersects(current))
    desktop.menuAnchor = shifted
    precondition(b.sendAction(b.action!, to: b.target))
    if desktop.model.motion && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      let layer = panel.contentView!.subviews.first!.layer!
      precondition(layer.animation(forKey: "popup")?.isRemovedOnCompletion == false)
    } else {
      precondition(!panel.isVisible)
    }
    try await Task.sleep(for: .milliseconds(30))
    precondition(b.sendAction(b.action!, to: b.target))
    try await Task.sleep(for: .milliseconds(320))
    precondition(panel.isVisible && desktop.menuAnchor != nil)
    print("PASS · status placeholder, same-screen item relocation and rapid reversal")
    desktop.hide()
    let model = desktop.model
    let previous = model.profile
    defer { model.profile = previous }
    model.profile.size = .compact
    model.profile.grid = true
    model.profile.adaptive = true
    model.switchGroup("网页设计")
    model.add((1...12).map { URL(fileURLWithPath: "/tmp/设计稿-\($0).pdf") })
    desktop.show()
    try await Task.sleep(for: .milliseconds(290))
    let view = panel.contentView!
    precondition(
      panel.frame.size == model.cardSize && panel.frame.height > PanelSize.compact.size.height)
    func areas(_ view: NSView) -> [NSScrollView] {
      ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(areas)
    }
    let scrollers = areas(view)
    precondition(!scrollers.isEmpty && scrollers.allSatisfy { !$0.hasVerticalScroller })
    print("PASS · grid has no system scrollbar")
    let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: bitmap)
    if let output = CommandLine.arguments.dropFirst().first {
      try bitmap.representation(using: .png, properties: [:])!.write(
        to: URL(fileURLWithPath: output))
    }
    desktop.hide()
    print("PASS · compact adaptive grid and project switch")
  }
}
