import SwiftUI

/// Size the native switch without shrinking adjacent buttons or form labels.
struct CompactSwitchStyle: ToggleStyle {
  func makeBody(configuration: Configuration) -> some View {
    Toggle(configuration).toggleStyle(.switch).controlSize(.mini)
  }
}

/// The selection is local to this app. Use dynamic AppKit colors so changing
/// the system appearance or contrast doesn't require reloading the profile.
enum ButtonTheme: String, Codable, CaseIterable {
  case system, graphite

  var title: String { self == .system ? "跟随系统" : "石墨灰" }
  // Resolve in the drawing appearance of each window, including floating
  // AppKit panels. Use the same opaque swatch for segments and active icons.
  private static let graphiteFill = NSColor(name: nil) { appearance in
    let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    let contrast = appearance.bestMatch(from: [.accessibilityHighContrastAqua,
      .accessibilityHighContrastDarkAqua, .aqua, .darkAqua])
    let high = contrast == .accessibilityHighContrastAqua || contrast == .accessibilityHighContrastDarkAqua
    return NSColor(white: dark ? (high ? 0.90 : 0.76) : (high ? 0.27 : 0.40), alpha: 1)
  }
  var nsColor: NSColor { self == .system ? .controlAccentColor : Self.graphiteFill }
  var color: Color { Color(nsColor: nsColor) }
  var selectedInk: NSColor {
    guard let rgb = nsColor.usingColorSpace(.sRGB) else { return .white }
    let brightness = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
    return brightness > 0.58 ? .black : .white
  }

  // SwiftUI may evaluate body before the panel's drawing appearance is active.
  // Resolve the ink together with the fill, including during a drag.
  var selectedText: Color {
    Color(nsColor: NSColor(name: nil) { appearance in
      var ink = NSColor.white
      appearance.performAsCurrentDrawingAppearance { ink = self.selectedInk }
      return ink
    })
  }

  // AppKit drawing and independent SwiftUI hosting views share one choice.
  // Observe only this value, not the entire desktop model.
  @Observable fileprivate final class Selection { var theme = ButtonTheme.system }
  @MainActor private static let selection = Selection()
  @MainActor static var current: ButtonTheme {
    get { selection.theme }
    set { selection.theme = newValue }
  }
}

private struct IsletButtonTheme: ViewModifier {
  func body(content: Content) -> some View {
    let choice = ButtonTheme.current
    content.tint(choice == .system ? nil : choice.color)
  }
}

extension View {
  func isletButtonTheme() -> some View { modifier(IsletButtonTheme()) }

  // LinkButtonStyle reads the system link color even inside a tinted window.
  func isletLink() -> some View {
    buttonStyle(.link).foregroundStyle(ButtonTheme.current.color)
  }
}
