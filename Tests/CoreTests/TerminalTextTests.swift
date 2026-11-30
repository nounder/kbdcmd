import Core
import Foundation
import Testing

struct TerminalTextTests {
  @Test func controlCharactersRenderAsVisibleEscapes() {
    let text = "A\u{0}\tB\r\nC\nD\rE\u{1B}\u{7F}\u{85}\u{9B}\u{9F}"
    #expect(TerminalText.escapeControls(text) == #"A\x00\tB\r\nC\nD\rE\x1B\x7F\x85\x9B\x9F"#)
  }

  @Test func printableUnicodeAndBackslashesArePreserved() {
    let text = #"Zażółć 👩🏽‍💻 日本語 \x1B "quoted""#
    #expect(TerminalText.escapeControls(text) == text)
  }

  @Test func interactiveOutputPreservesLinesAndTabs() {
    #expect(TerminalText.escapeControls("A\tB\nC\rD", preservingLayout: true) == "A\tB\nC\\rD")
  }

  @Test func quotedFieldsEscapeDelimitersAndControlCharacters() {
    let text = "Zażółć \"\u{0301}c:\\notes\"\r\n"
    #expect(TerminalText.quoteField(text) == #""Zażółć \"́c:\\notes\"\r\n""#)
  }

  @Test func bidiControlsAndUnicodeSeparatorsRenderAsVisibleEscapes() {
    let text = "مرحبا\u{061C}\u{200E}\u{2028}\u{2029}\u{202E}\u{2067}\u{2069} 👩🏽‍💻"
    let escaped = #"مرحبا\u{061C}\u{200E}\u{2028}\u{2029}\u{202E}\u{2067}\u{2069} 👩🏽‍💻"#
    #expect(TerminalText.escapeControls(text) == escaped)
    #expect(TerminalText.escapeControls(text, preservingLayout: true) == escaped)
  }

  @Test func invisibleFormattingIsEscapedAndJoinersArePreserved() {
    let readable = "می\u{200C}روم 👩🏽‍💻"
    let text = readable + "\u{00AD}\u{034F}\u{200B}\u{2060}\u{FEFF}\u{E0061}\u{E007F}"
    let escaped = readable + #"\u{00AD}\u{034F}\u{200B}\u{2060}\u{FEFF}\u{E0061}\u{E007F}"#
    #expect(Data(TerminalText.escapeControls(text).utf8) == Data(escaped.utf8))
  }

  @Test func jsonEscapingPreservesValuesAndExistingEscapes() throws {
    let key = "Title\u{200B}"
    let value = #""quoted" \u009B 👩🏽‍💻"# + "\n\u{007F}\u{0085}\u{009B}\u{009D}\u{2028}\u{202E}\u{E0061}\u{E007F}"
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted]
    let output = TerminalText.escapeJSON(try encoder.encode([key: value]))

    #expect(output.hasPrefix("{\n"))
    #expect(output.contains(#"\"quoted\" \\u009B 👩🏽‍💻\n"#))
    #expect(output.uppercased().contains(#"\u007F\u0085\u009B\u009D\u2028\u202E\uDB40\uDC61\uDB40\uDC7F"#.uppercased()))
    let decoded = try JSONDecoder().decode([String: String].self, from: Data(output.utf8))
    let decodedKey = try #require(decoded.keys.first)
    let decodedValue = try #require(decoded[key])
    #expect(Data(decodedKey.utf8) == Data(key.utf8))
    #expect(Data(decodedValue.utf8) == Data(value.utf8))
  }
}
