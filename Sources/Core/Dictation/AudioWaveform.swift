import SwiftUI

public struct AudioWaveformHistory {
  public private(set) var levels: [Float]

  public init(capacity: Int = 28) {
    levels = [Float](repeating: 0, count: max(capacity, 1))
  }

  public mutating func pushLevel(_ level: Float) {
    levels.removeFirst()
    levels.append(level.isFinite ? min(max(level * 12, 0), 1) : 0)
  }
}

public struct WaveformBars: View {
  public static let height: CGFloat = 22

  public static func microphoneTint(in colorScheme: ColorScheme) -> Color {
    colorScheme == .dark
      ? Color(red: 0.60, green: 0.89, blue: 0.80)
      : Color(red: 0.07, green: 0.41, blue: 0.31)
  }

  private let levels: [Float]
  private let frozen: Bool
  private let tint: Color
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  public init(levels: [Float], frozen: Bool, tint: Color = .accentColor) {
    self.levels = levels
    self.frozen = frozen
    self.tint = tint
  }

  public var body: some View {
    GeometryReader { geo in
      let barWidth: CGFloat = 4
      let spacing: CGFloat = 2
      let width = geo.size.width.isFinite ? max(geo.size.width, 0) : 0
      let count = Int((width + spacing) / (barWidth + spacing))
      let firstLevelIndex = levels.count - count
      let minHeight = min(barWidth, geo.size.height)

      HStack(alignment: .center, spacing: spacing) {
        ForEach(0..<count, id: \.self) { position in
          let index = firstLevelIndex + position
          let level = index < 0 ? 0 : levels[index]
          Capsule()
            .fill(frozen ? Color.secondary.opacity(0.4) : tint)
            .frame(
              width: barWidth,
              height: minHeight + CGFloat(level) * (geo.size.height - minHeight))
        }
      }
      .frame(width: geo.size.width, height: geo.size.height)
    }
    .frame(height: Self.height)
    .animation(reduceMotion ? nil : .linear(duration: 0.08), value: levels)
    .accessibilityHidden(true)
  }
}

public extension View {
  func dictationOverlaySurface() -> some View {
    let shape = RoundedRectangle(cornerRadius: 14)
    return self
      .clipShape(shape)
      .background {
        shape.fill(.ultraThinMaterial)
          .shadow(color: .black.opacity(0.32), radius: 18, y: 6)
          .shadow(color: .black.opacity(0.16), radius: 3, y: 1)
      }
      .overlay {
        shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
  }
}
