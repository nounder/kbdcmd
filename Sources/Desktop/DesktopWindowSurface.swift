import SwiftUI

struct DesktopWindowPalette {
  let colorScheme: ColorScheme

  var opaqueFill: Color {
    colorScheme == .dark
      ? Color(red: 0.10, green: 0.12, blue: 0.16)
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
    Color.primary.opacity(colorScheme == .dark ? 0.13 : 0.14)
  }
}

struct DesktopWindowSurface: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  var body: some View {
    let palette = DesktopWindowPalette(colorScheme: colorScheme)
    if reduceTransparency || contrast == .increased {
      Rectangle().fill(palette.opaqueFill)
    } else {
      Rectangle()
        .fill(.ultraThinMaterial)
        .overlay {
          if colorScheme == .light {
            // Maintain a light reading surface even when the wallpaper is dark.
            palette.opaqueFill.opacity(0.89)
          }
        }
    }
  }
}
