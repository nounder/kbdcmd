import Testing

import Core

struct KeystrokeParserTests {
  @Test func literalInputKeepsEveryOperandAsText() throws {
    let inputs = ["--example", "<b>", "<0.5>", "Zażółć 👩🏽‍💻", ""]
    let items = try KeystrokeParser.parseMultiple(inputs, literal: true)
    let literalTexts = items.compactMap { item in
      if case .literalText(let text) = item { return text }
      return nil
    }
    #expect(literalTexts == inputs)

    guard case .wait(let seconds) = try KeystrokeParser.parse("<0.5>") else {
      Issue.record("Chord mode should still recognize waits")
      return
    }
    #expect(seconds == 0.5)
  }
}
