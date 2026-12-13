import Foundation
import NaturalLanguage

struct DictationFormatting {
  let smartSpacing: Bool
  var smartParagraphs = false
  var smartCapitalization: Bool
  var hotwords: [String] = []
  var replacements: WordReplacements = .empty

  static var current: Self {
    Self(smartSpacing: DictationSettings.smartSpacing, smartParagraphs: DictationSettings.smartParagraphs,
      smartCapitalization: DictationSettings.smartCapitalization, hotwords: DictationSettings.hotwords)
  }

  // Keep the user's exact spelling at the cursor. A later replacement
  // shouldn't suppress smart capitalization of an unrelated first word.
  func prepare(_ text: String) -> (text: String, formatting: Self) {
    let result = replacements.applying(to: text)
    var formatting = self
    if result.replacementRanges.first?.location == 0 { formatting.smartCapitalization = false }
    return (addingParagraphs(to: result.text), formatting)
  }

  private func addingParagraphs(to text: String) -> String {
    guard smartParagraphs else { return text }
    let sentences = NLTokenizer(unit: .sentence)
    let words = NLTokenizer(unit: .word)
    sentences.string = text
    words.string = text

    var output = ""
    var start = text.startIndex
    // Keep explicit line breaks and indentation. Only replace whitespace
    // between sentences when there's another sentence on this line.
    for line in text.split(whereSeparator: \.isNewline) {
      var wordCount = 0
      var substantialSentences = 0
      for range in sentences.tokens(for: line.startIndex..<line.endIndex).dropLast() {
        let count = words.tokens(for: range).count
        wordCount += count
        if count >= 4 { substantialSentences += 1 }
        guard wordCount >= 45 || substantialSentences >= 4,
          let end = text[range].lastIndex(where: { !$0.isWhitespace }) else { continue }
        output += text[start...end] + "\n\n"
        start = range.upperBound
        wordCount = 0
        substantialSentences = 0
      }
    }
    return output.isEmpty ? text : output + text[start...]
  }

  func format(_ text: String, at range: NSRange?, in field: TextInserter.Destination) -> String {
    // Accessibility offsets count UTF-16 units. Never read the selection or
    // request the entire field value, even when replacing a long passage.
    guard let range, range.location >= 0, range.length >= 0, range.length < Int.max - range.location
    else { return format(text, before: nil, after: nil) }
    let total = smartSpacing ? field.characterCount() : nil
    if let total, total < range.upperBound { return format(text, before: nil, after: nil) }
    let left = min(64, range.location)
    // Some AX providers implement range reads without a character count.
    // Probe just the next unit in that case. At the end it can be absent.
    let right = smartSpacing ? total.map { min(8, $0 - range.upperBound) } ?? 1 : 0
    let before = left == 0 ? "" : field.read(NSRange(location: range.location - left, length: left))
    guard smartSpacing else { return format(text, before: before, after: "") }
    if right == 0 {
      // Some apps report offsets but never share text. In an empty field a
      // zero-length read distinguishes that case before the first dictation.
      let readable = left > 0 ? before != nil : field.read(NSRange(location: 0, length: 0)) != nil
      return format(text, before: before, after: readable ? "" : nil)
    }
    let after = field.read(NSRange(location: range.upperBound, length: right))
    let atEnd = total == nil && before?.isEmpty == false && after == nil
    return format(text, before: before, after: atEnd ? "" : after)
  }

  // An empty string is a known field boundary. A nil edge is unreadable.
  private func format(_ text: String, before: String?, after: String?) -> String {
    var result = smartCapitalization ? changingInitialLetter(of: text, after: before ?? "") : text
    guard smartSpacing else { return result }
    if needsSpace(between: before?.last, and: text.first) { result.insert(" ", at: result.startIndex) }
    if let after {
      if needsSpace(between: text.last, and: after.first) { result.append(" ") }
    } else if let last = text.last, !last.isWhitespace, !isCJK(last) {
      result.append(" ")
    }
    return result
  }

  private func changingInitialLetter(of text: String, after before: String) -> String {
    let word = text.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
    guard let first = word.first, first.isLetter, word != "I",
      word.dropFirst().allSatisfy(\.isLowercase), !hotwords.contains(where: { phrase in
        guard !phrase.isEmpty, text.hasPrefix(phrase) else { return false }
        return text.dropFirst(phrase.count).first?.isLetter != true
      })
    else { return text }
    // Keep dotted initials and names such as O’Reilly intact.
    if word.count == 1, let next = text.dropFirst().first, ".'’".contains(next) { return text }

    let start = before.lastIndex(where: \.isNewline).map { before.index(after: $0) } ?? before.startIndex
    let line = before[start...].trimmingCharacters(in: .whitespaces)
    let isListMarker = ["-", "*", "•", "–", "—"].contains(line)
      || (line.last == ")" && line.count > 1 && line.dropLast().allSatisfy(\.isNumber))
    let previous = line.last { !"”’\"')]}»".contains($0) }
    let startsSentence = line.isEmpty || isListMarker || previous.map { ".?!…".contains($0) } == true
    let initial = startsSentence ? first.uppercased() : first.lowercased()
    return initial + text.dropFirst()
  }

  private func needsSpace(between left: Character?, and right: Character?) -> Bool {
    guard let left, let right, !left.isWhitespace, !right.isWhitespace,
      !isCJK(left), !isCJK(right) else { return false }
    switch left.unicodeScalars.first?.properties.generalCategory {
    case .openPunctuation, .initialPunctuation: return false
    default: break
    }
    switch right.unicodeScalars.first?.properties.generalCategory {
    case .closePunctuation, .finalPunctuation: return false
    default: break
    }
    return !".,;:!?…%。，、！？：；".contains(right)
  }

  private func isCJK(_ character: Character) -> Bool {
    guard let scalar = character.unicodeScalars.first, scalar.value >= 0x1100 else { return false }
    return String(scalar).range(of: #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}\p{Bopomofo}ー]"#,
      options: .regularExpression) != nil
  }
}
