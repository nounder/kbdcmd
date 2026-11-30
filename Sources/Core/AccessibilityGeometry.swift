import CoreGraphics

public extension CGRect {
  /// Coordinates suitable for CLI output or automation.
  var integerBounds: (x: Int, y: Int, width: Int, height: Int)? {
    guard size.width >= 0, size.height >= 0,
      let x = Int(exactly: origin.x.rounded(.towardZero)),
      let y = Int(exactly: origin.y.rounded(.towardZero)),
      let width = Int(exactly: size.width.rounded(.towardZero)),
      let height = Int(exactly: size.height.rounded(.towardZero))
    else { return nil }
    return (x, y, width, height)
  }
}
