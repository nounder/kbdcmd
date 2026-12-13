import SwiftUI

enum WorkspaceDocumentStyle {
  static let cardContentInset: CGFloat = 14
  static let sectionHeaderHeight: CGFloat = 28

  static var rowDivider: some View {
    WorkspaceDivider(isRow: true).padding(.leading, cardContentInset)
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

  var background: Color {
    Color(nsColor: colorScheme == .dark ? .windowBackgroundColor : .controlBackgroundColor)
  }

  var insetFill: Color {
    Color.primary.opacity(colorScheme == .dark ? 0.045 : 0.035)
  }

  var secondaryText: Color {
    Color.primary.opacity(colorScheme == .dark ? 0.72 : 0.73)
  }

  var destructiveText: Color {
    colorScheme == .dark
      ? Color(red: 1, green: 0.75, blue: 0.74)
      : Color(red: 0.70, green: 0.12, blue: 0.15)
  }

  static let separator = Color(nsColor: .separatorColor)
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
  var isRow = false
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    Rectangle()
      .fill(DesktopWindowPalette.separator)
      .opacity(isRow && colorScheme == .light && contrast == .standard ? 0.5 : 1)
      .frame(height: 1 / displayScale)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}

struct WorkspaceBackButton: View {
  let title: String
  let destination: String
  let action: () -> Void
  @State private var hovered = false
  @Environment(\.colorScheme) private var colorScheme
  @ScaledMetric(relativeTo: .body) private var height = MeetingTranscriptStyle.toolbarContentHeight

  var body: some View {
    Button(action: action) {
      Label(title, systemImage: "chevron.left")
        .foregroundStyle(hovered ? Color.primary : DesktopWindowPalette(colorScheme: colorScheme).secondaryText)
        .frame(height: height)
        .background {
          RoundedRectangle(cornerRadius: 6)
            .fill(hovered ? Color.primary.opacity(0.06) : Color.clear)
            .padding(.horizontal, -4)
        }
        .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .onHover { hovered = $0 }
    .keyboardShortcut(.cancelAction)
    .accessibilityLabel("Back to \(destination)")
    .help("Back to \(destination)")
  }
}

struct WorkspaceOptionsButton<Content: View>: View {
  @Binding var isPresented: Bool
  @ViewBuilder var content: () -> Content

  var body: some View {
    Button {
      isPresented.toggle()
    } label: {
      HStack(spacing: 5) {
        Text("Options")
        Image(systemName: "chevron.down")
          .font(.caption2.weight(.semibold))
          .accessibilityHidden(true)
      }
    }
    .fixedSize(horizontal: true, vertical: false)
    .popover(isPresented: $isPresented, arrowEdge: .top) {
      VStack(alignment: .leading, spacing: 10, content: content)
        .font(.body)
        .toggleStyle(.switch)
        .controlSize(.regular)
        .padding(12)
        .frame(width: 320)
    }
  }
}

struct WorkspaceOptionRow<Control: View>: View {
  var title: LocalizedStringKey?
  let detail: Text
  @ViewBuilder var control: () -> Control
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        if let title { Text(title) }
        detail
          .font(.caption)
          .foregroundStyle(DesktopWindowPalette(colorScheme: colorScheme).secondaryText)
          .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityHidden(true)
      control()
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityHint(detail)
    }
  }
}

struct WorkspaceFieldStyle: ViewModifier {
  @FocusState.Binding var focused: Bool
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var contrast

  func body(content: Content) -> some View {
    let palette = DesktopWindowPalette(colorScheme: colorScheme)
    let border = contrast == .increased ? palette.secondaryText : DesktopWindowPalette.separator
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

  var body: some View {
    DesktopWindowPalette(colorScheme: colorScheme).background
  }
}
