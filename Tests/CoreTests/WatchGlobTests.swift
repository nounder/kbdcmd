import Testing

import Core

struct WatchGlobTests {
  @Test func matchesAnchoredGlobsWithoutInterpretingRegexSyntax() {
    #expect(WatchGlob.matches("Command menu", pattern: "C* m?nu") == true)
    #expect(WatchGlob.matches("a.b", pattern: "a.b") == true)
    #expect(WatchGlob.matches("axb", pattern: "a.b") == false)
    #expect(WatchGlob.matches("XCommand menu", pattern: "C*") == false)
    #expect(WatchGlob.matches("a\nb", pattern: "a*b") == false)
    #expect(WatchGlob.matches("hé\r\n", pattern: "h?") == true)
  }

  @Test func stopsAtDeadlineOrComparisonBudget() {
    let expired = ContinuousClock.now.advanced(by: .seconds(-1))
    #expect(WatchGlob.matches("value", pattern: "*", deadline: expired) == nil)
    #expect(WatchGlob.matches(String(repeating: "a", count: 100_001), pattern: "*") == nil)
  }
}
