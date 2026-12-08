import Testing

import Core

struct HotwordLimitTests {
  @Test func checksUTF8BytesAndAggregateVocabularySize() throws {
    let phrase = String(repeating: "é", count: 64)
    try DictationSettings.validateHotwords(Array(repeating: phrase, count: 32))
    #expect(throws: DictationError.self) {
      try DictationSettings.validateHotwords([phrase + "é"])
    }
    #expect(throws: DictationError.self) {
      try DictationSettings.validateHotwords(Array(repeating: phrase, count: 33))
    }
    #expect(throws: DictationError.self) {
      try DictationSettings.validateHotwords(Array(repeating: "a", count: 65))
    }
  }
}
