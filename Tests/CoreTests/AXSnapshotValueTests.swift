import Foundation
import Testing

@testable import Core

struct AXSnapshotValueTests {
  @Test func rangeComponentsRoundTripAtIntegerLimits() throws {
    let data = try JSONEncoder().encode(AXSnapshotValue.cfRange(location: Int.min, length: Int.max))
    guard case .cfRange(let location, let length) = try JSONDecoder().decode(AXSnapshotValue.self, from: data)
    else {
      Issue.record("Expected a decoded CFRange")
      return
    }
    #expect(location == Int.min)
    #expect(length == Int.max)
  }

  @Test(arguments: ["0.5", "1e25"]) func invalidRangeComponentsThrow(number: String) {
    let input = Data("{\"@type\":\"CFRange\",\"location\":0,\"length\":\(number)}".utf8)
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(AXSnapshotValue.self, from: input)
    }
  }
}
