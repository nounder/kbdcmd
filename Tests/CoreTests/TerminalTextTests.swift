import Core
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
}
