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

  public var citedSourceIDs: Set<Int> {
    Set((highlights + decisions + actionItems + openQuestions).flatMap(\.sourceIDs))
  }

  public func mergePrompt(with later: Self) -> String {
    """
    Combine the earlier and later notes into a short summary.
    Replace superseded plans with later confirmed changes. Record cancellations in decisions, and remove canceled
    and completed tasks from action items. Remove resolved questions and duplicates. Keep the original turn numbers.
    <earlier_notes>
    \(evidenceText)
    </earlier_notes>
    <later_notes>
    \(later.evidenceText)
    </later_notes>
    """
  }

  private var evidenceText: String {
    let groups = [
      ("Highlight", highlights), ("Decision", decisions),
      ("Action", actionItems), ("Open question", openQuestions),
    ]
    return groups.flatMap { kind, items in
      items.map { item in
        let references = item.sourceIDs.map(String.init).joined(separator: ",")
        let text = item.text.split(whereSeparator: \.isNewline).joined(separator: " ")
        let owner = item.owner.map { " Owner: \($0)." } ?? ""
        let deadline = item.deadline.map { " Deadline: \($0)." } ?? ""
        return "[\(references)] \(kind): \(text)\(owner)\(deadline)"
      }
    }.joined(separator: "\n")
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

  /// Decode the complete response so prose refusals and truncated JSON never appear as notes.
  public static func decodeTextNotes(_ response: String, sourceIDs: Set<Int>) -> Self? {
    let fence = "```"
    let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
    let lines = trimmed.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    let json: String
    if lines.count > 2, let opening = lines.first, let closing = lines.last,
      closing == fence, opening == fence + "json" || opening == fence
    {
      json = lines.dropFirst().dropLast().joined(separator: "\n")
    } else {
      json = trimmed
    }

    guard let decoded = try? JSONDecoder().decode([TextNote].self, from: Data(json.utf8)),
      decoded.count <= 8
    else { return nil }
    let cited = decoded.filter { note in
      (1...3).contains(note.sourceIDs.count) && note.sourceIDs.allSatisfy(sourceIDs.contains)
    }
    let groups = Dictionary(grouping: cited, by: \.kind)
    func items(_ kind: TextNote.Kind) -> [Item] {
      (groups[kind] ?? []).map { Item(text: $0.text, sourceIDs: $0.sourceIDs) }
    }
    let summary = Self(highlights: items(.highlight), decisions: items(.decision),
      actionItems: items(.action), openQuestions: items(.question)).validatingSources(sourceIDs)
    return summary.isEmpty ? nil : summary
  }

  private struct TextNote: Decodable {
    enum Kind: String, Decodable { case highlight, decision, action, question }
    let kind: Kind
    let text: String
    let sourceIDs: [Int]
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
