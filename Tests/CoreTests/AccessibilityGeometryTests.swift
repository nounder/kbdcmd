import CoreGraphics
import Testing

import Core

struct AccessibilityGeometryTests {
  @Test func omitsInvalidBoundsAndPreservesValidCoordinates() throws {
    let bounds = try #require(CGRect(x: -12.9, y: 3.5, width: 45.8, height: 12.5).integerBounds)
    #expect(bounds.x == -12 && bounds.y == 3 && bounds.width == 45 && bounds.height == 12)

    for invalid in [CGFloat.nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
      #expect(CGRect(x: invalid, y: 0, width: 1, height: 1).integerBounds == nil)
      #expect(CGRect(x: 0, y: 0, width: invalid, height: 1).integerBounds == nil)
    }
    #expect(CGRect(x: 0, y: 0, width: 1, height: -1).integerBounds == nil)
  }
}
