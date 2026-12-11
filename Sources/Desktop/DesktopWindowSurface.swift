import SwiftUI

enum WorkspaceDocumentStyle {
  static let cardContentInset: CGFloat = 14

  static func sectionHeading(_ title: Text) -> some View {
    title
      .font(.title2.weight(.semibold))
      .accessibilityAddTraits(.isHeader)
      .padding(.leading, cardContentInset)
  }

  static func groupHeading(_ title: Text) -> some View {
    title
      .fontWeight(.semibold)
      .accessibilityAddTraits(.isHeader)
      .padding(.leading, cardContentInset)
  }
}

struct DesktopWindowPalette {
  let colorScheme: ColorScheme

  var opaqueFill: Color {
    colorScheme == .dark
      ? Color(nsColor: .windowBackgroundColor)
      : Color(red: 0.97, green: 0.98, blue: 0.995)
  }

  var insetFill: Color {
    colorScheme == .dark
      ? Color.primary.opacity(0.045)
      : Color(red: 0.86, green: 0.90, blue: 0.95).opacity(0.44)
  }

  var secondaryText: Color {
    colorScheme == .dark
      ? Color.primary.opacity(0.72)
      : Color(red: 0.28, green: 0.33, blue: 0.41)
  }

  var separator: Color {
    colorScheme == .dark ? Color(nsColor: .separatorColor) : Color.primary.opacity(0.14)
  }
}

struct DesktopWindowSurface: View {
  var tintsLightMode = true
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  private var tintOpacity: Double {
    if colorScheme == .light && !tintsLightMode { return 0 }
    if colorScheme == .dark || reduceTransparency || contrast == .increased { return 1 }
    return 0.89
  }

  var body: some View {
    let palette = DesktopWindowPalette(colorScheme: colorScheme)
    let opacity = tintOpacity
    if opacity == 1 {
      Rectangle().fill(palette.opaqueFill)
    } else {
      Rectangle()
        .fill(.ultraThinMaterial)
        .overlay { palette.opaqueFill.opacity(opacity) }
    }
  }
}
