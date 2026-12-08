import Foundation
import Testing

import Core

struct AXAttributeBudgetTests {
  @Test func capsIndividualTextAndPreservesUnicodeBoundaries() {
    var budget = AXAttributeBudget()
    let prefix = String(repeating: "a", count: 4_095)
    #expect(budget.text((prefix + "😀 suffix") as NSString) == prefix + "…")
    #expect(budget.isIncomplete)
  }

  @Test func sharesPayloadAndValueLimitsAcrossAttributes() {
    var budget = AXAttributeBudget(maxValues: 1, maxPayload: 4)
    let firstValue = budget.takeValue()
    #expect(firstValue)
    #expect(budget.text("abc") == "abc")
    #expect(budget.text("de") == "d…")
    #expect(budget.text("f") == nil)
    let anotherValue = budget.takeValue()
    #expect(!anotherValue)
    #expect(budget.isIncomplete)
  }
}
