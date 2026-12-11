import SwiftUI

enum WorkspaceDocumentStyle {
  static let cardContentInset: CGFloat = 14
  static let sectionHeaderHeight: CGFloat = 28

  static var rowDivider: some View {
    WorkspaceDivider().padding(.leading, cardContentInset)
  }

  static func sectionHeading(_ title: Text) -> some View {
    title
      .font(.title2.weight(.semibold))
      .accessibilityAddTraits(.isHeader)
      .frame(minHeight: sectionHeaderHeight)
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

  var destructiveText: Color {
    colorScheme == .dark
      ? Color(red: 1, green: 0.75, blue: 0.74)
      : Color(red: 0.70, green: 0.12, blue: 0.15)
  }

  var separator: Color {
    colorScheme == .dark ? Color(nsColor: .separatorColor) : Color.primary.opacity(0.14)
  }
}

struct WorkspaceStatusMessage: View {
  let title: LocalizedStringKey
  let detail: Text
  var alignment: HorizontalAlignment = .leading
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    VStack(alignment: alignment, spacing: 5) {
      Text(title).fontWeight(.medium)
      detail
        .font(.caption)
        .foregroundStyle(DesktopWindowPalette(colorScheme: colorScheme).secondaryText)
    }
    .accessibilityElement(children: .combine)
  }
}

struct WorkspaceDivider: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    Rectangle()
      .fill(DesktopWindowPalette(colorScheme: colorScheme).separator)
      .frame(height: 1 / displayScale)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}

struct WorkspaceFieldStyle: ViewModifier {
  @FocusState.Binding var focused: Bool
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var contrast

  func body(content: Content) -> some View {
    let palette = DesktopWindowPalette(colorScheme: colorScheme)
    let border = contrast == .increased ? palette.secondaryText : palette.separator
    let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
    content
      .background {
        shape.fill(palette.insetFill)
          .onTapGesture { focused = true }
      }
      .overlay {
        shape.strokeBorder(focused ? Color.accentColor : border, lineWidth: focused ? 2 : 1)
          .allowsHitTesting(false)
      }
  }
}

struct DesktopWindowSurface: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  private var tintOpacity: Double {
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
