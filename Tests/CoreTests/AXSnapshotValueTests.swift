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

  @Test(arguments: [
    #"{"@id":"node"}"#,
    #"{"@type":"CFRange","length":"text"}"#,
    #"{"@type":"CGPoint","x":1,"y":2}"#,
    #"{"@type":"org.libred.kbdcmd.AXDictionary","value":{"@id":"node"}}"#,
  ]) func reservedDictionaryShapesRoundTripAsDictionaries(json: String) throws {
    let original = try JSONSerialization.jsonObject(with: Data(json.utf8))
    let value = try JSONDecoder().decode([String: AXSnapshotValue].self, from: Data(json.utf8))
    let encoded = try JSONEncoder().encode(AXSnapshotValue.dictionary(value))
    let decoded = try JSONDecoder().decode(AXSnapshotValue.self, from: encoded)
    guard case .dictionary(let result) = decoded else {
      Issue.record("Expected an ordinary dictionary")
      return
    }
    if json.contains("AXDictionary") {
      // The nested fixture was decoded as a legacy element reference.
      guard case .elementReference("node") = result["value"] else {
        Issue.record("Expected the nested reference to survive")
        return
      }
    }
    let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result))
    #expect((payload as? NSDictionary) == (original as? NSDictionary))
  }

  @Test func plainDictionariesAndLegacyReferencesKeepTheirEncoding() throws {
    let input = Data(#"{"label":"Example","ref":{"@id":"node"}}"#.utf8)
    let decoded = try JSONDecoder().decode(AXSnapshotValue.self, from: input)
    guard case .dictionary(let value) = decoded, case .elementReference("node") = value["ref"] else {
      Issue.record("Expected a dictionary containing a legacy reference")
      return
    }
    let encoded = try JSONEncoder().encode(decoded)
    #expect((try JSONSerialization.jsonObject(with: input) as? NSDictionary)
      == (try JSONSerialization.jsonObject(with: encoded) as? NSDictionary))
  }
}
