import Testing

@testable import Core

struct WindowFinderTests {
  @Test func exactNamesAndBundleIDsBeatPartialMatches() throws {
    let apps: [(name: String?, bundleID: String?)] = [
      ("TextEdit Helpers", "example.TextEdit.Helpers"),
      ("TextEdit", "com.apple.TextEdit"),
      ("com.apple.TextEdit", "example.Editor"),
    ]

    #expect(try WindowFinder.applicationIndex(matching: "textedit.app", in: apps, allowingPartialMatch: true) == 1)
    #expect(try WindowFinder.applicationIndex(matching: "COM.APPLE.TEXTEDIT", in: apps, allowingPartialMatch: false) == 1)
    #expect(try WindowFinder.applicationIndex(matching: "Helpers", in: apps, allowingPartialMatch: false) == nil)
    #expect(try WindowFinder.applicationIndex(matching: "Helpers", in: apps, allowingPartialMatch: true) == 0)
  }

  @Test func ambiguousMatchesAreRejected() {
    let apps: [(name: String?, bundleID: String?)] = [
      ("Editor", "example.first"), ("Editor", "example.second"),
    ]
    #expect(throws: (any Error).self) {
      try WindowFinder.applicationIndex(matching: "Editor", in: apps, allowingPartialMatch: false)
    }
    #expect(throws: (any Error).self) {
      try WindowFinder.applicationIndex(matching: "Edit", in: apps, allowingPartialMatch: true)
    }
  }
}
