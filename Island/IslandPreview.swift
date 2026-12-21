import AppKit
import QuickLookUI

@MainActor
final class IslandPreview: NSObject, NSWindowDelegate {
  private var panel: PreviewPanel?
  var isVisible: Bool { panel?.isVisible == true }

  func toggle(urls: [URL], index: Int, relativeTo owner: NSWindow) {
    guard !urls.isEmpty else {
      close()
      return
    }
    let requested = min(max(0, index), urls.count - 1)
    let local = urls.filter(\.isFileURL)
    guard !local.isEmpty else {
      close()
      return
    }
    let selected = min(urls.prefix(requested).filter(\.isFileURL).count, local.count - 1)

    if let panel, panel.isVisible, panel.parent === owner, panel.files == local {
      if panel.index == selected {
        close()
      } else {
        panel.show(selected)
        panel.makeKeyAndOrderFront(nil)
      }
      return
    }
    close()
    guard let screen = owner.screen ?? NSScreen.main,
      let preview = PreviewPanel(files: local, screen: screen)
    else { return }

    panel = preview
    preview.delegate = self
    preview.level = owner.level
    owner.addChildWindow(preview, ordered: .above)
    preview.show(selected)
    preview.makeKeyAndOrderFront(nil)
  }

  func close() {
    panel?.close()
  }

  func windowWillClose(_ notification: Notification) {
    guard let panel, notification.object as? NSWindow === panel else { return }
    let owner = panel.parent
    owner?.removeChildWindow(panel)
    panel.delegate = nil
    self.panel = nil
    if NSApp.isActive, owner?.isVisible == true, panel.isKeyWindow {
      owner?.makeKey()
    }
  }

  private final class PreviewPanel: NSPanel {
    let files: [URL]
    private(set) var index = 0
    private let preview: QLPreviewView
    private let position = NSTextField(labelWithString: "")
    private let arrows = NSSegmentedControl()

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init?(files: [URL], screen: NSScreen) {
      let visible = screen.visibleFrame
      let size = NSSize(
        width: min(840, floor(visible.width * 0.84)),
        height: min(600, floor(visible.height * 0.78)))
      let rect = NSRect(origin: .zero, size: size)
      guard let view = QLPreviewView(frame: rect, style: .normal) else { return nil }
      self.files = files
      preview = view
      super.init(
        contentRect: rect, styleMask: [.titled, .closable, .resizable],
        backing: .buffered, defer: false)
      isReleasedWhenClosed = false
      isRestorable = false
      hidesOnDeactivate = false
      collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
      contentMinSize = NSSize(width: min(340, size.width), height: min(180, size.height))
      setFrameOrigin(
        NSPoint(
          x: floor(visible.midX - frame.width / 2),
          y: floor(visible.midY - frame.height / 2)))
      // A closed Quick Look view cannot be reused. Each new panel owns a fresh one.
      preview.shouldCloseWithWindow = true
      preview.autostarts = false
      contentView = preview
      if files.count > 1 { installNavigation() }
    }

    private func installNavigation() {
      position.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
      position.textColor = .secondaryLabelColor
      position.alignment = .center
      position.stringValue = "\(files.count) / \(files.count)"
      position.sizeToFit()
      position.widthAnchor.constraint(equalToConstant: ceil(position.frame.width) + 4).isActive =
        true

      arrows.segmentCount = 2
      arrows.trackingMode = .momentary
      arrows.segmentStyle = .texturedRounded
      arrows.target = self
      arrows.action = #selector(navigate)
      for (i, name) in ["chevron.left", "chevron.right"].enumerated() {
        let desc = i == 0 ? "上一个文件（←）" : "下一个文件（→）"
        arrows.setImage(
          NSImage(systemSymbolName: name, accessibilityDescription: desc), forSegment: i)
        arrows.setToolTip(desc, forSegment: i)
        arrows.setWidth(28, forSegment: i)
      }
      let stack = NSStackView(views: [position, arrows])
      stack.orientation = .horizontal
      stack.alignment = .centerY
      stack.spacing = 8
      stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 10)
      stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
      let accessory = NSTitlebarAccessoryViewController()
      accessory.layoutAttribute = .right
      accessory.view = stack
      addTitlebarAccessoryViewController(accessory)
    }

    func show(_ selection: Int) {
      guard files.indices.contains(selection) else { return }
      index = selection
      let file = files[selection]
      title = file.lastPathComponent
      if files.count > 1 {
        position.stringValue = "\(index + 1) / \(files.count)"
        arrows.setEnabled(index > 0, forSegment: 0)
        arrows.setEnabled(index + 1 < files.count, forSegment: 1)
      }
      preview.previewItem = file as NSURL
    }

    @objc private func navigate(_ sender: NSSegmentedControl) {
      show(index + (sender.selectedSegment == 0 ? -1 : 1))
    }

    // Handle only events sent to this preview, even when Quick Look has keyboard focus.
    override func sendEvent(_ event: NSEvent) {
      if event.type == .keyDown {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods == .command, event.charactersIgnoringModifiers == "w" {
          close()
          return
        }
        if mods.isEmpty {
          switch event.keyCode {
          case 49, 53:
            if !event.isARepeat { close() }
            return
          case 123...124 where files.count > 1:
            show(index + (event.keyCode == 123 ? -1 : 1))
            return
          default: break
          }
        }
      }
      super.sendEvent(event)
    }
  }
}
