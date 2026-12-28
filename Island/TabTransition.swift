import SwiftUI

extension SettingsStore {
  var pageDuration: TimeInterval { motion ? 0.22 / speed : 0 }
}

// Animate only the incoming content. Replacing an editor with an outgoing
// copy would retain its first responder and marked text during a fast switch.
private struct TabTransition: ViewModifier {
  let index: Int
  let duration: TimeInterval
  let vertical: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.layoutDirection) private var layout
  @State private var direction: CGFloat = 1

  func body(content: Content) -> some View {
    let enabled = !reduceMotion && duration > 0
    let travel = (vertical ? 8 : 12) * direction
    content
      .onChange(of: index) { old, new in
        direction = (new > old) == (vertical || layout == .leftToRight) ? 1 : -1
      }
      .keyframeAnimator(initialValue: CGFloat.zero, trigger: index) { view, phase in
        let amount = enabled ? phase : 0
        view.opacity(1 - 0.66 * amount)
          .offset(x: vertical ? 0 : travel * amount, y: vertical ? travel * amount : 0)
      } keyframes: { _ in
        MoveKeyframe(enabled ? 1 : 0)
        CubicKeyframe(0, duration: max(duration, 0.01), startVelocity: enabled ? -2 : 0, endVelocity: 0)
      }
  }
}

extension View {
  func tabTransition(_ index: Int, duration: TimeInterval, vertical: Bool = false) -> some View {
    modifier(TabTransition(index: index, duration: duration, vertical: vertical))
  }
}

/// The same geometry drives the mask, pointer hit testing and keyboard movement.
/// Offsets are measured from the center of the track in physical screen points.
struct SlidingTrack {
  let width: CGFloat
  let count: Int
  let rightToLeft: Bool
  var segment: CGFloat { max(1, (width - 4) / CGFloat(count)) }
  private var edge: CGFloat { CGFloat(count - 1) * segment / 2 }

  private func mirrored(_ index: Int) -> Int { rightToLeft ? count - 1 - index : index }
  func offset(for index: Int) -> CGFloat { CGFloat(mirrored(index)) * segment - edge }
  func offset(at x: CGFloat) -> CGFloat { min(edge, max(-edge, x - width / 2)) }
  func index(at x: CGFloat) -> Int {
    mirrored(min(count - 1, max(0, Int((x - 2) / segment))))
  }
}

/// Only the thumb tracks the drag. Editors, timers and searches update once on release.
struct SlidingPicker<Value: Hashable>: View {
  let title: String
  let options: [Value]
  let label: (Value) -> String
  let selection: Value
  let duration: TimeInterval
  var segmentWidth: CGFloat? = nil
  var showsFocusEffect = true
  let onSelect: (Value) -> Void

  @Environment(\.controlSize) private var size
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.layoutDirection) private var layout
  @GestureState private var dragX: CGFloat?

  private var height: CGFloat { size == .small ? 24 : 28 }
  private var width: CGFloat? {
    if let segmentWidth { return segmentWidth * CGFloat(options.count) + 4 }
    return options.count == 2 ? (size == .small ? 96 : 108) : nil
  }

  private func select(_ next: Value) {
    if next != selection { onSelect(next) }
  }

  private func step(_ delta: Int, from index: Int) -> KeyPress.Result {
    let next = index + (layout == .rightToLeft ? -delta : delta)
    if options.indices.contains(next) { select(options[next]) }
    return .handled
  }

  private func titles(_ track: SlidingTrack) -> some View {
    HStack(spacing: 0) {
      ForEach(options, id: \.self) { value in
        Text(label(value)).padding(.horizontal, 5).frame(width: track.segment)
      }
    }
    .font(.system(size: size == .small ? 11 : 12, weight: .medium)).lineLimit(1)
    .monospacedDigit().minimumScaleFactor(0.8)
    .frame(width: track.width, height: height)
  }

  var body: some View {
    if let index = options.firstIndex(of: selection) {
      GeometryReader { bounds in
        let track = SlidingTrack(width: bounds.size.width, count: options.count,
                                 rightToLeft: layout == .rightToLeft)
        control(track, index: index)
      }
      .frame(width: width, height: height)
      .focusable(true, interactions: .activate)
      .focusEffectDisabled(!showsFocusEffect)
      .onKeyPress(.leftArrow) { step(-1, from: index) }
      .onKeyPress(.rightArrow) { step(1, from: index) }
      .accessibilityRepresentation {
        Picker(title, selection: Binding(get: { selection }, set: { select($0) })) {
          ForEach(options, id: \.self) { value in Text(label(value)).tag(value) }
        }.pickerStyle(.segmented)
      }
    }
  }

  private func control(_ track: SlidingTrack, index: Int) -> some View {
    let theme = ButtonTheme.current
    let x = dragX.map { track.offset(at: $0) } ?? track.offset(for: index)
    let animate = dragX == nil && !reduceMotion && duration > 0
    return titles(track)
      .foregroundStyle(.primary)
      .background { Capsule().fill(.primary.opacity(0.08)).frame(height: height - 2) }
      .overlay {
        // The labels stay put and change color only under the moving mask.
        titles(track).foregroundStyle(theme.selectedText)
          .background(theme.color.gradient)
          .mask {
            Capsule().frame(width: track.segment, height: height - 6)
              .offset(x: x)
              .environment(\.layoutDirection, .leftToRight)
              .animation(animate ? .smooth(duration: duration) : nil, value: x)
          }
          .shadow(color: .black.opacity(0.14), radius: 1, y: 0.5)
      }
      .contentShape(Rectangle())
      .gesture(DragGesture(minimumDistance: 0)
        .updating($dragX) { value, position, _ in
          guard abs(value.translation.width) > 3 || position != nil else { return }
          position = value.location.x
        }
        .onEnded { value in
          guard (-8...(height + 8)).contains(value.location.y) else { return }
          select(options[track.index(at: value.location.x)])
        })
  }
}

extension SlidingPicker where Value == Bool {
  init(title: String, first: String, second: String, isSecond: Bool, duration: TimeInterval,
       segmentWidth: CGFloat? = nil, showsFocusEffect: Bool = true, onSelect: @escaping (Bool) -> Void) {
    self.init(title: title, options: [false, true], label: { $0 ? second : first },
              selection: isSecond, duration: duration, segmentWidth: segmentWidth, showsFocusEffect: showsFocusEffect, onSelect: onSelect)
  }
}
