import Foundation

public struct MeetingSummary: Sendable, Equatable {
  public struct Item: Sendable, Equatable {
    public let text: String
    public let owner: String?
    public let deadline: String?
    public let sourceIDs: [Int]

    public init(text: String, owner: String? = nil, deadline: String? = nil, sourceIDs: [Int]) {
      self.text = text
      self.owner = owner
      self.deadline = deadline
      self.sourceIDs = sourceIDs
    }
  }

  public let highlights: [Item]
  public let decisions: [Item]
  public let actionItems: [Item]
  public let openQuestions: [Item]

  public init(
    highlights: [Item] = [], decisions: [Item] = [], actionItems: [Item] = [], openQuestions: [Item] = []
  ) {
    self.highlights = highlights
    self.decisions = decisions
    self.actionItems = actionItems
    self.openQuestions = openQuestions
  }

  public var isEmpty: Bool {
    highlights.isEmpty && decisions.isEmpty && actionItems.isEmpty && openQuestions.isEmpty
  }

  public func validatingSources(_ allowed: Set<Int>) -> Self {
    func validated(_ items: [Item]) -> [Item] {
      items.compactMap { item in
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<Int>()
        let sources = item.sourceIDs.filter { allowed.contains($0) && seen.insert($0).inserted }
        guard !text.isEmpty, !sources.isEmpty else { return nil }
        return Item(text: text, owner: item.owner, deadline: item.deadline, sourceIDs: sources)
      }
    }
    return Self(highlights: validated(highlights), decisions: validated(decisions),
      actionItems: validated(actionItems), openQuestions: validated(openQuestions))
  }
}

public struct MeetingSummarySource: Sendable, Equatable {
  private static let timestampPrefix = #/^((?:[0-9]{1,12}:)?[0-5][0-9]:[0-5][0-9])[ \t]+/#

  private enum ChunkError: LocalizedError {
    case contextTooSmall

    var errorDescription: String? { "There is too little model context for a transcript excerpt." }
  }

  public let id: Int
  public let text: String
  public let timestamp: String?
  /// UTF-16 range of the original line, excluding its line terminator.
  public let range: NSRange

  public var promptLine: String { "[\(id)] \(text)" }

  public static func parse(_ transcript: String) -> [Self] {
    let document = transcript as NSString
    var sources: [Self] = []
    var start = 0
    while start < document.length {
      var end = 0
      var contentsEnd = 0
      document.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
      let range = NSRange(location: start, length: contentsEnd - start)
      start = end
      let line = document.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !line.isEmpty else { continue }
      if let match = line.prefixMatch(of: timestampPrefix) {
        sources.append(Self(id: sources.count + 1, text: String(line[match.range.upperBound...]),
          timestamp: String(match.output.1), range: range))
      } else {
        sources.append(Self(id: sources.count + 1, text: line, timestamp: nil, range: range))
      }
    }
    return sources
  }

  public static func chunks(
    _ sources: [Self], maximumTokens: Int, tokenCount: (String) async throws -> Int
  ) async throws -> [[Self]] {
    try Task.checkCancellation()
    var result: [[Self]] = []
    var start = 0
    while start < sources.count {
      let count = try await fittingPrefix(upTo: sources.count - start, maximumTokens: maximumTokens) { count in
        try await tokenCount(sources[start..<(start + count)].map(\.promptLine).joined(separator: "\n"))
      }
      if count == 0 {
        let pieces = try await sources[start].split(maximumTokens: maximumTokens, tokenCount: tokenCount)
        result.append(contentsOf: pieces.map { [$0] })
        start += 1
      } else {
        result.append(Array(sources[start..<(start + count)]))
        start += count
      }
    }
    return result
  }

  private func split(maximumTokens: Int, tokenCount: (String) async throws -> Int) async throws -> [Self] {
    let characters = Array(text)
    var result: [Self] = []
    var start = 0
    while start < characters.count {
      func piece(_ count: Int) -> Self {
        Self(id: id, text: String(characters[start..<(start + count)]), timestamp: timestamp, range: range)
      }
      let count = try await Self.fittingPrefix(upTo: characters.count - start, maximumTokens: maximumTokens) { count in
        try await tokenCount(piece(count).promptLine)
      }
      guard count > 0 else { throw ChunkError.contextTooSmall }
      let end = start + count
      if end < characters.count, let whitespace = characters[(start + count / 2)..<end].lastIndex(where: \.isWhitespace) {
        let wordCount = whitespace + 1 - start
        let candidate = piece(wordCount)
        let tokens = try await tokenCount(candidate.promptLine)
        try Task.checkCancellation()
        if tokens <= maximumTokens {
          result.append(candidate)
          start += wordCount
          continue
        }
      }
      result.append(piece(count))
      start = end
    }
    return result
  }

  // Find a fitting prefix without tokenizing a whole long transcript for each chunk.
  private static func fittingPrefix(
    upTo limit: Int, maximumTokens: Int, tokenCount: (Int) async throws -> Int
  ) async throws -> Int {
    func fits(_ count: Int) async throws -> Bool {
      try Task.checkCancellation()
      let tokens = try await tokenCount(count)
      try Task.checkCancellation()
      return tokens <= maximumTokens
    }
    var lower = 0
    var upper = 1
    while try await fits(upper) {
      lower = upper
      if upper == limit { return upper }
      upper += min(upper, limit - upper)
    }
    while upper - lower > 1 {
      let middle = lower + (upper - lower) / 2
      if try await fits(middle) {
        lower = middle
      } else {
        upper = middle
      }
    }
    return lower
  }
}
