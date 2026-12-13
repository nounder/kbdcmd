import Foundation

public struct WordReplacement: Codable, Equatable, Identifiable, Sendable {
  public let id: UUID
  public var variants: [String]
  public var replacement: String
  public var dictation: Bool
  public var liveTranscribe: Bool

  public init(id: UUID = UUID(), variants: [String] = [], replacement: String = "",
    dictation: Bool = true, liveTranscribe: Bool = false
  ) {
    self.id = id
    self.variants = variants
    self.replacement = replacement
    self.dictation = dictation
    self.liveTranscribe = liveTranscribe
  }

  public func applies(to use: SpeechUse) -> Bool {
    use == .dictation ? dictation : liveTranscribe
  }

  public var normalized: Self {
    var rule = self
    var seen = Set<String>()
    rule.variants = variants.flatMap { $0.split { $0 == "," || $0.isNewline } }
      .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
      .filter { !$0.isEmpty && seen.insert($0.folding(options: .caseInsensitive, locale: nil)).inserted }
    rule.replacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
    return rule
  }
}

/// One immutable snapshot per recording. Walk the original words once, taking
/// the longest matching phrase at each position. Never rescan inserted text.
public struct WordReplacements: Sendable {
  private struct Node: Sendable {
    var next: [String: Int] = [:]
    var rule: WordReplacement?
  }

  public struct Result {
    public let text: String
    public let replacementRanges: [NSRange]
  }

  public static let empty = WordReplacements([], for: .dictation)
  private var nodes = [Node()]

  public init(_ rules: [WordReplacement], for use: SpeechUse) {
    for rule in rules where rule.applies(to: use) && !rule.replacement.isEmpty {
      for variant in rule.variants {
        var index = 0
        for token in Self.tokens(in: variant) {
          if let next = nodes[index].next[token.key] {
            index = next
          } else {
            nodes[index].next[token.key] = nodes.count
            index = nodes.count
            nodes.append(Node())
          }
        }
        if index != 0 { nodes[index].rule = rule }
      }
    }
  }

  func rule(for variant: String) -> WordReplacement? {
    var index = 0
    for token in Self.tokens(in: variant) {
      guard let next = nodes[index].next[token.key] else { return nil }
      index = next
    }
    return nodes[index].rule
  }

  public func applying(to text: String) -> Result {
    guard nodes.count > 1, !text.isEmpty else { return Result(text: text, replacementRanges: []) }
    let tokens = Self.tokens(in: text)
    var start = 0
    var copiedThrough = text.startIndex
    var output = ""
    var ranges: [NSRange] = []
    while start < tokens.count {
      var index = 0
      var end = start
      var match: (end: Int, replacement: String)?
      while end < tokens.count, let next = nodes[index].next[tokens[end].key] {
        index = next
        end += 1
        if let rule = nodes[index].rule { match = (end, rule.replacement) }
      }
      guard let match else {
        start += 1
        continue
      }
      output += text[copiedThrough..<tokens[start].range.lowerBound]
      ranges.append(NSRange(location: output.utf16.count, length: match.replacement.utf16.count))
      output += match.replacement
      start = match.end
      copiedThrough = tokens[start - 1].range.upperBound
    }
    return Result(text: output + text[copiedThrough...], replacementRanges: ranges)
  }

  // ICU's \w keeps combining marks and join controls inside a word. Scripts
  // commonly written without spaces match one grapheme at a time.
  private static let tokenPattern = try! NSRegularExpression(
    pattern: #"[\w\p{N}&&[^\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}\p{Thai}ー]]+|\h+|\X"#)

  private static func tokens(in text: String) -> [(key: String, range: Range<String.Index>)] {
    tokenPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
      guard let range = Range(match.range, in: text) else { return nil }
      let token = text[range]
      let key = token.first?.isWhitespace == true && token.first?.isNewline == false
        ? " " : token.folding(options: .caseInsensitive, locale: nil)
      return (key, range)
    }
  }
}
