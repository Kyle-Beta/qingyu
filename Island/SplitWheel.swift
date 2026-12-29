import SwiftUI
import ApplicationServices

/// A closing ring keeps its last selection while the next gesture can start.
@MainActor
final class SplitRingState: ObservableObject {
  @Published var selection: WindowLayout?
  @Published var closing = false
  static let exitDuration = 0.15
}

struct SplitRing: View {
  @ObservedObject var state: SplitRingState
  let animated: Bool
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorScheme) private var scheme
  @State private var shown = false
  @State private var angle = 0.0
  private let tint = ButtonTheme.current.color

  @ViewBuilder private var glass: some View {
    if #available(macOS 26.0, *), !reduceTransparency {
      Color.clear.glassEffect(.regular.tint(tint.opacity(0.025)), in: Circle())
        .mask(Circle().strokeBorder(lineWidth: 22))
        .overlay(Circle().inset(by: 21.5).strokeBorder(
          .white.opacity(scheme == .dark ? 0.25 : 0.8), lineWidth: 0.5))
    } else {
      Circle().strokeBorder(.regularMaterial, lineWidth: 22)
    }
  }

  var body: some View {
    let selected = state.selection
    let direction = selected?.directionOnRing
    let directional = direction.map(WindowLayout.ring.contains) ?? false
    let filled = selected != nil && !directional
    ZStack {
      glass
      Circle().trim(from: 0, to: 0.125).stroke(tint, lineWidth: 22)
        .frame(width: 78, height: 78)
        .rotationEffect(.degrees(angle - 22.5))
        .opacity(directional ? 1 : 0)
        .animation(animated ? .easeOut(duration: 0.1) : nil, value: directional)
      Circle().strokeBorder(tint, lineWidth: 22).opacity(filled ? 1 : 0)
    }
    .frame(width: 100, height: 100)
    .scaleEffect(filled ? 0.85 : 1)
    .animation(animated ? .easeOut(duration: 0.2) : nil, value: filled)
    .shadow(color: .black.opacity(shown ? 0.2 : 0), radius: 10)
    .scaleEffect(shown ? 1 : 1.25)
    .opacity(shown ? 1 : 0)
    .frame(width: 180, height: 180)
    .onAppear {
      withAnimation(animated ? .smooth(duration: 0.1) : nil) { shown = !state.closing }
    }
    .onChange(of: state.closing) {
      withAnimation(.smooth(duration: SplitRingState.exitDuration)) { shown = false }
    }
    .onChange(of: direction, initial: true) { old, new in
      guard let next = new?.ringAngle(near: angle) else { return }
      let rotate = animated && old?.ringAngle(near: angle) != nil && abs(next - angle) < 180
      withAnimation(rotate ? .timingCurve(0.22, 1, 0.36, 1, duration: 0.2) : nil) { angle = next }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(selected?.rawValue ?? "选择分屏方向")
  }
}

struct SplitWheel: View {
  @ObservedObject var controller: SplitController
  private var tint: ButtonTheme { ButtonTheme.current }
  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text(controller.appName).lineLimit(1).foregroundStyle(.secondary)
        Spacer()
        Text(controller.selection?.rawValue ?? "窗口分屏").fontWeight(.medium)
      }.font(.system(size: 12)).padding(.horizontal, 20).frame(height: 36)
      ZStack {
        Circle().stroke(.primary.opacity(0.10), lineWidth: 1).frame(width: 154, height: 154)
        ForEach(Array(WindowLayout.ring.enumerated()), id: \.element) { index, layout in
          let angle = Double(index) * .pi / 4
          tile(layout).offset(x: cos(angle) * 77, y: -sin(angle) * 77)
        }
        tile(.maximize)
      }.frame(width: 212, height: 208)
      Divider().padding(.horizontal, 15)
      HStack(spacing: 8) {
        tile(.center, label: true)
        tile(.restore, label: true).disabled(!controller.canRestore)
      }.frame(height: 49)
    }
    .frame(width: 248, height: 294)
  }

  private func tile(_ layout: WindowLayout, label: Bool = false) -> some View {
    let active = controller.selection?.directionOnRing == layout
    let middle = layout == .maximize
    let side: CGFloat = middle ? 58 : 45
    return Button {
      controller.commit(layout)
    } label: {
      HStack(spacing: 6) {
        Image(systemName: layout.symbol).font(.system(size: label ? 13 : 18, weight: .medium))
        if label { Text(layout.rawValue).font(.system(size: 13)) }
      }
      .foregroundStyle(active ? tint.selectedText : Color.primary)
      .frame(width: label ? 100 : side, height: label ? 30 : side)
      .background(active ? tint.color : Color.primary.opacity(label ? 0 : 0.07), in: Capsule())
      .contentShape(Capsule())
    }.buttonStyle(.plain)
      .help(layout.rawValue).accessibilityLabel(layout.rawValue)
      .onHover { inside in
        if layout != .restore || controller.canRestore { controller.hover(layout, inside: inside) }
      }
  }
}

struct SplitSettings: View {
  @ObservedObject var model: Model
  let shortcuts: () -> Void
  @State private var trusted = AXIsProcessTrusted()

  var body: some View {
    Section {
      HStack {
        Label("分屏轮盘", systemImage: "rectangle.split.2x1")
        Spacer()
        if model.failedExtras.contains(.split) { Text("已被占用").foregroundStyle(.orange) }
        Button(model.profile.shortcuts.extra[.split]?.title ?? "设置快捷键", action: shortcuts)
          .help("前往快捷键设置")
        Button("试用当前窗口") { model.runStatusAction(.split) }
      }
      Toggle("按住 Option（⌥）打开轮盘", isOn: $model.profile.splitWithOption)
        .help("左右 Option 均可。等轮盘出现后再按方向键，快速组合键仍交给当前应用。")
      DisclosureGroup("轮盘操作与快捷键") {
        Text("按住触发键，等轮盘出现后移动指针，松键应用。移回起点或按 Esc 取消。轻按组合键或在屏幕边缘唤出时，可直接点选布局。")
          .foregroundStyle(.secondary)
        LabeledContent("半屏、三分之一、三分之二", value: "重复按方向键，⇧ 反向")
        LabeledContent("四分屏", value: "两个方向键同时按，或 Q E Z C")
        LabeledContent("最大化、居中、还原", value: "空格 / 回车 / R")
      }
    } header: { Text("窗口布局") }
    Section {
      Toggle("拖动窗口贴边", isOn: $model.profile.edgeSnap)
      if model.profile.edgeSnap {
        Toggle("不按 ⇧ 也能贴边", isOn: $model.profile.snapWithoutShift)
          .help("直接拖至屏幕边缘。Loop 运行时仅保留 ⇧ 拖动。")
      }
      DisclosureGroup("高级分屏设置") {
        Stepper("窗口间距  \(model.profile.splitGap) pt", value: $model.profile.splitGap, in: 0...24, step: 2)
        Text("拖到左右边缘分半屏，四角分四屏，顶部中央最大化。底边两侧分三分之一，再滑向中间扩至三分之二。按住 ⇧ 拖动时，提前松开 ⇧ 可取消。")
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
    } header: { Text("贴边与间距") }
    Section {
      HStack {
        Label(trusted ? "辅助功能已允许" : "调整其他应用需要辅助功能权限",
              systemImage: trusted ? "checkmark.circle" : "hand.raised")
        Spacer()
        if !trusted {
          Button("打开系统设置") {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
              NSWorkspace.shared.open(url)
            }
          }
        }
      }
    } footer: {
      Text("分屏不会进入系统全屏。还原会回到本次分屏前的位置，退出轻屿后清除记录。")
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      trusted = AXIsProcessTrusted()
    }
  }
}
