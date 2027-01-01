import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class IslandHotkey {
  private var key: EventHotKeyRef?
  private var handler: EventHandlerRef?
  private let signature: OSType = 0x4449_736c  // DIsl
  private let code: UInt32
  private let modifiers: UInt32
  private let token: UInt32
  var pressed: () -> Void = {}
  var released: (() -> Void)?

  init(clipboard: Bool = false, capture: Bool = false, extra: UInt32? = nil) {
    precondition(!(clipboard && capture))
    token = extra ?? (capture ? 3 : clipboard ? 2 : 1)
    code = UInt32(capture ? kVK_ANSI_S : clipboard ? kVK_ANSI_V : kVK_ANSI_D)
    modifiers = UInt32(clipboard ? cmdKey | shiftKey : controlKey | optionKey)
  }

  func register(_ enabled: Bool, shortcut: Shortcut? = nil) -> Bool {
    if let key {
      UnregisterEventHotKey(key)
      self.key = nil
    }
    guard enabled else { return true }
    if handler == nil {
      var types = [EventTypeSpec(
        eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))]
      if released != nil {
        types.append(EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)))
      }
      let result = InstallEventHandler(
        GetApplicationEventTarget(),
        { _, event, context in
          guard let event, let context else { return OSStatus(eventNotHandledErr) }
          var id = EventHotKeyID()
          guard
            GetEventParameter(
              event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
              nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr
          else { return OSStatus(eventNotHandledErr) }
          let listener = Unmanaged<IslandHotkey>.fromOpaque(context).takeUnretainedValue()
          return MainActor.assumeIsolated {
            guard id.signature == listener.signature && id.id == listener.token else {
              return OSStatus(eventNotHandledErr)
            }
            if GetEventKind(event) == UInt32(kEventHotKeyReleased) {
              listener.released?()
            } else {
              listener.pressed()
            }
            return noErr
          }
        }, types.count, &types, Unmanaged.passUnretained(self).toOpaque(), &handler)
      if result != noErr { return false }
    }
    let id = EventHotKeyID(signature: signature, id: token)
    return RegisterEventHotKey(
      shortcut.map { UInt32($0.code) } ?? code, shortcut?.carbon ?? modifiers, id, GetApplicationEventTarget(),
      token == 2 ? UInt32(kEventHotKeyExclusive) : 0, &key)
      == noErr
  }

  func stop() {
    _ = register(false)
    if let handler {
      RemoveEventHandler(handler)
      self.handler = nil
    }
  }
}

extension Model {
  private var showShelfBadge: Bool {
    guard !entries.isEmpty || !draft.isEmpty || outcome != nil else { return false }
    return !minimalCapsule || (badgeUntil ?? .distantPast) > Date()
  }

  var badgeShowsLive: Bool {
    guard live.active, (!busy || live.attention != nil), error.isEmpty else { return false }
    return live.attention != nil || live.webFlash != nil || !live.failures.isEmpty || !showShelfBadge
  }

  // A progress indicator and the shelf remain at the user's chosen position.
  // Only actionable results and alerts take the notification slot.
  var badgeNotice: (title: String, message: String)? {
    if !busy && !error.isEmpty { return ("Islet · 暂存", "点按查看提示") }
    guard badgeShowsLive else { return nil }
    let title: String
    if live.attention != nil { title = "待处理" }
    else if !live.failures.isEmpty { title = "任务异常" }
    else if let message = live.webFlash {
      return ("Islet · 网页提醒", String(message.dropFirst(IslandLive.webPrefix.count)))
    } else if live.jobs.isEmpty { title = "任务完成" }
    else { return nil }
    return ("Islet · " + title, live.badge)
  }

  var hasBadgeContent: Bool {
    busy || !error.isEmpty || live.active || showShelfBadge
  }

  fileprivate var badgeSize: NSSize {
    NSSize(width: (minimalCapsule ? 154 : 174) + CGFloat(profile.badgeWidth),
           height: (minimalCapsule ? 34 : 40) + CGFloat(profile.badgeHeight))
  }
}

struct ShelfBadge: View {
  @ObservedObject var live: IslandLive
  init(model: Model) { self.model = model; self.live = model.live }
  @ObservedObject var model: Model
  var body: some View {
    let showsLive = model.badgeShowsLive
    let page = showsLive ? live.badgePage : nil
    let activate: () -> Void = {
      if let page { model.openWebReminder(page) } else { model.present() }
    }
    let batch = model.transferURLs
    let draggable = !model.busy && !showsLive && model.error.isEmpty && !batch.isEmpty
    let scope = model.outcome == nil ? model.activeFileScope : "\(batch.count) 项处理结果"
    Group {
      if let notice = model.badgeNotice {
        NoticeBanner(title: notice.title, message: notice.message)
          .background(GlassBackdrop(radius: 20))
      } else {
        capsule(showsLive: showsLive)
          .background(GlassBackdrop(radius: .greatestFiniteMagnitude))
      }
    }
    .overlay(
      DragSource(
        urls: draggable ? batch : [], onClick: activate, onSuccess: model.finishDrag)
    )
    .help(page != nil ? "打开提醒网页" : draggable ? "点按展开，拖动取出\(scope)" : "点击展开轻屿")
    .accessibilityElement(children: .combine)
    .accessibilityAction { activate() }
  }

  private func capsule(showsLive: Bool) -> some View {
    let compact = model.minimalCapsule
    return HStack(spacing: compact ? 6 : 9) {
      if model.busy && !showsLive {
        ZStack {
          Circle().stroke(Color(nsColor: .separatorColor), lineWidth: 3)
          Circle().trim(from: 0, to: model.progress).stroke(
            ButtonTheme.current.color, style: StrokeStyle(lineWidth: 3, lineCap: .round)
          ).rotationEffect(.degrees(-90))
        }.frame(width: 20, height: 20)
        Text(model.operation?.info.0 ?? "处理中")
        Spacer()
        Text("\(Int(model.progress*100))%").monospacedDigit()
      } else if showsLive {
        Image(systemName: "terminal").foregroundStyle(ButtonTheme.current.color)
        Text(live.badge).monospacedDigit().minimumScaleFactor(0.8)
        Spacer(minLength: 0)
      } else if model.transferURLs.isEmpty {
        Image(systemName: "note.text").foregroundStyle(ButtonTheme.current.color)
        Text("文字草稿")
        Spacer()
        Image(systemName: "chevron.down").foregroundStyle(.secondary)
      } else {
        ZStack {
          if model.outcome != nil {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 22)).foregroundStyle(
              .green)
          } else {
            let small = Array(model.activeEntries.prefix(3))
            ForEach(Array(small.enumerated()), id: \.element.id) { offset, entry in
              Image(nsImage: model.previews[entry.id] ?? entry.icon).resizable().scaledToFit()
                .frame(width: 23, height: 23).clipShape(RoundedRectangle(cornerRadius: 4))
                .rotationEffect(.degrees(Double(offset - (small.count - 1) / 2) * 9))
                .offset(x: CGFloat(offset) * 8 - CGFloat(small.count - 1) * 4)
                .shadow(color: Color(nsColor: .shadowColor).opacity(0.14), radius: 1, y: 1)
            }
          }
        }.frame(width: 37)
        let selected = model.outcome == nil && !model.selectionIDs.isEmpty
        Text((selected ? "已选 " : "") + "\(model.transferURLs.count) 项")
          .monospacedDigit().minimumScaleFactor(0.8).layoutPriority(1)
        Spacer(minLength: 1)
        ViewThatFits(in: .horizontal) {
          Label("拖出", systemImage: "arrow.up.right").fixedSize()
          Image(systemName: "arrow.up.right").accessibilityLabel("拖出")
        }.font(.system(size: 11, weight: .medium)).foregroundStyle(ButtonTheme.current.color)
      }
    }
    .lineLimit(1)
    .font(.system(size: compact ? 12 : 13, weight: .medium)).padding(.horizontal, compact ? 11 : 14)
    .frame(width: model.badgeSize.width, height: model.badgeSize.height)
    .foregroundStyle(Color(nsColor: .labelColor))
  }
}

extension Desktop {
  func installBadge() {
    let frame = NSRect(origin: .zero, size: model.badgeSize)
    let badge = NSPanel(
      contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    badge.level = .floating
    badge.collectionBehavior = [
      .canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary,
    ]
    badge.isOpaque = false
    badge.backgroundColor = .clear
    badge.hasShadow = true
    badge.hidesOnDeactivate = false
    badge.isReleasedWhenClosed = false
    badge.title = "Islet · 暂存"
    let area = DropArea(model: model, sensor: true)
    area.compact = true
    area.frame = frame
    area.didDrop = { [weak self] in self?.dropCommitted = true }
    let host = NSHostingView(rootView: ShelfBadge(model: model).isletButtonTheme())
    host.sizingOptions = []
    host.frame = area.bounds
    host.autoresizingMask = [.width, .height]
    area.addSubview(host)
    badge.contentView = area
    badge.setFrame(frame, display: true)
    capsule = badge
  }

  func bounce(_ window: NSWindow, from scale: CGFloat, content: NSView? = nil) {
    guard model.motion, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
      let view = content ?? window.contentView
    else { return }
    view.wantsLayer = true
    guard let layer = view.layer else { return }
    let animation = CASpringAnimation(keyPath: "transform")
    let delta = (1 - scale) * layer.bounds.width / 2
    let offset = (1 - scale) * layer.bounds.height
    animation.fromValue = CATransform3DScale(
      CATransform3DMakeTranslation(delta, offset, 0), scale, scale, 1)
    animation.toValue = CATransform3DIdentity
    animation.mass = 0.55
    animation.stiffness = 350
    animation.damping = 26
    animation.duration = min(0.38, animation.settlingDuration)
    animation.speed = Float(model.profile.speed)
    layer.add(animation, forKey: "islandSpring")
  }

  func refreshBadge() {
    guard let capsule else { return }
    defer {
      model.notice.reposition()
      setInteractionRate(fast: panel.isVisible || capsule.isVisible)
    }
    guard !panel.isVisible, model.capsuleEnabled, model.allowBadge, !model.sharing, !model.capture.selecting,
      model.hasBadgeContent,
      let display = model.preferredScreen ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? lastScreen ?? NSScreen.main, !obscured(display)
    else {
      if capsule.isVisible { capsule.orderOut(nil) }
      return
    }
    if model.badgeNotice != nil {
      guard !model.notice.suspended else { capsule.orderOut(nil); return }
      let rect = BriefNotice.frame(in: BriefNotice.area(on: display))
      let entering = !capsule.isVisible || capsule.frame.size != rect.size
      if capsule.frame != rect { capsule.setFrame(rect, display: true) }
      if entering {
        capsule.contentView?.layer?.removeAnimation(forKey: "islandSpring")
        BriefNotice.animateIn(capsule, model: model)
      }
      if !capsule.isVisible { capsule.orderFrontRegardless() }
      return
    }
    let top = display.frame.maxY
    let gap = max(display.safeAreaInsets.top, top - display.visibleFrame.maxY) + 6
    let size = model.badgeSize
    let space = display.visibleFrame.width - size.width - 24
    let x = display.visibleFrame.minX + 12 + space * CGFloat(model.profile.position + 100) / 200
    let origin = NSPoint(x: floor(x), y: top - gap - size.height)
    if capsule.frame.size != size {
      capsule.contentView?.layer?.removeAnimation(forKey: "noticeIn")
      capsule.setFrame(NSRect(origin: origin, size: size), display: true)
    } else {
      capsule.setFrameOrigin(origin)
    }
    if !capsule.isVisible {
      capsule.orderFrontRegardless()
      bounce(capsule, from: model.minimalCapsule ? 0.93 : 0.83)
    }
  }

  func updateHover() {
    // Mouse-up can precede AppKit's drop callbacks. A previous auto-fold
    // must not hide the destination while the new drop is pending.
    guard tracking == nil, let capsule, !DragSource.Source.draggingOut, NSEvent.pressedMouseButtons == 0,
      !model.isChoosing, !model.translating, !model.sharing, !preferences.isVisible,
      !clips.isVisible,
      !quickLook.isVisible
    else {
      hoverSince = nil
      return
    }
    let point = NSEvent.mouseLocation
    let now = ProcessInfo.processInfo.systemUptime
    if capsule.isVisible && capsule.frame.contains(point) && model.hoverExpand && model.badgeNotice == nil {
      if let since = hoverSince {
        if now - since > 0.32 { show(on: capsule.screen, peek: true) }
      } else {
        hoverSince = now
      }
    } else {
      hoverSince = nil
    }
    if let deadline = foldResultAt {
      if model.outcome == nil || model.pinned || !model.capsuleEnabled || !model.error.isEmpty {
        foldResultAt = nil
      } else if panel.frame.insetBy(dx: -12, dy: -12).contains(point) {
        foldResultAt = now + 4
      } else if now >= deadline {
        hide()
        return
      }
    }
    if foldAfterDrop && model.capsuleEnabled && !model.pinned && !model.busy && !model.files.isEmpty
    {
      if panel.frame.insetBy(dx: -16, dy: -16).contains(point) {
        lastInsidePanel = now
      } else if now - lastInsidePanel > 1.4 {
        hide()
        return
      }
    }
    if peeking {
      if panel.isKeyWindow || model.pinned {
        peeking = false
        return
      }
      if panel.frame.insetBy(dx: -10, dy: -10).contains(point) {
        lastInsidePanel = now
      } else if now - lastInsidePanel > 0.45 {
        hide()
      }
    }
  }

  func preview(_ index: Int) {
    guard !model.busy, model.archiveScreen == nil, !model.files.isEmpty else { return }
    peeking = false
    quickLook.toggle(urls: model.files, index: index, relativeTo: panel)
  }
}
