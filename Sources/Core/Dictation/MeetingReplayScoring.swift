import Foundation

/// Scores committed words by capture source. Annotation timings select the
/// diagnostic slices and speaker IDs are deliberately absent from the scoring input.
public enum MeetingReplayScoring {
  public struct Segment: Codable, Sendable {
    public let source: String
    public let start: Double
    public let end: Double
    public let text: String

    public init(source: String, start: Double, end: Double, text: String) {
      self.source = source
      self.start = start
      self.end = end
      self.text = text
    }
  }

  public struct WordErrors: Encodable, Sendable {
    public let referenceWords: Int
    public let hypothesisWords: Int
    public let correctWords: Int
    public let substitutions: Int
    public let insertions: Int
    public let deletions: Int
    public let wordErrorRate: Double?
    public let recall: Double?
  }

  public struct ReferenceWords: Encodable, Sendable {
    public let referenceWords: Int
    public let correctWords: Int
    public let recall: Double?
  }

  public struct Score: Encodable, Sendable {
    public let durationSeconds: Double
    public let bySource: [String: WordErrors]
    public let boundaryReferenceWords: ReferenceWords
    public let overlappingMicrophoneWords: ReferenceWords
    public let shortOverlappingMicrophoneWords: ReferenceWords
    public let falseYouWords: Int?
    public let falseYouWordsPerMinute: Double?
  }

  private enum Source: String, CaseIterable {
    case call, microphone
  }

  private struct Slices: OptionSet {
    let rawValue: UInt8
    static let boundary = Self(rawValue: 1 << 0)
    static let overlap = Self(rawValue: 1 << 1)
    static let shortReply = Self(rawValue: 1 << 2)
  }

  private struct TimedWord {
    let spelling: String
    let start: Double
    let end: Double
    let slices: Slices

    func isNear(_ candidate: TimedWord) -> Bool {
      start <= candidate.end + sliceTimingAllowance && candidate.start <= end + sliceTimingAllowance
    }
  }

  private struct SliceCounts {
    var boundary = 0
    var overlap = 0
    var shortReply = 0

    mutating func count(_ slices: Slices) {
      if slices.contains(.boundary) { boundary += 1 }
      if slices.contains(.overlap) { overlap += 1 }
      if slices.contains(.shortReply) { shortReply += 1 }
    }
  }

  private struct Alignment {
    var substitutions = 0
    var insertions = 0
    var deletions = 0
    var timedMatches = 0
    var correct = SliceCounts()

    var cost: Int { substitutions + insertions + deletions }

    func improves(on other: Alignment) -> Bool {
      cost < other.cost || (cost == other.cost && timedMatches > other.timedMatches)
    }
  }

  private enum ScoringError: LocalizedError {
    case invalidDuration
    case invalidCommit
    case invalidSegment(String)
    case tooManyWords
    case comparisonTooLarge

    var errorDescription: String? {
      switch self {
      case .invalidDuration: return "Use a finite replay duration of at least one audio sample."
      case .invalidCommit: return "Each commit time must fall within the replay duration."
      case .invalidSegment(let source):
        return "Invalid \(source) segment. Use call or microphone with ordered times inside the recording."
      case .tooManyWords: return "Split the recording to keep each source under 25,001 words."
      case .comparisonTooLarge: return "Split the recording into shorter annotated clips for exact word-error scoring."
      }
    }
  }

  private static let maximumWordsPerSource = 25_000
  private static let maximumComparisonCells = 100_000_000
  private static let sliceTimingAllowance = 0.5

  /// Word error rate is the usual per-source edit distance divided by reference
  /// words. Slice recall uses exact matches in that alignment within half a
  /// second of their annotated speech interval.
  public static func score(
    reference: [Segment], hypothesis: [Segment], durationSeconds: Double, commitSeconds: [Double]
  ) throws -> Score {
    guard durationSeconds.isFinite, durationSeconds >= 1.0 / 16_000 else { throw ScoringError.invalidDuration }
    guard commitSeconds.allSatisfy({ $0.isFinite && (0...durationSeconds).contains($0) }) else {
      throw ScoringError.invalidCommit
    }
    let references = try segmentsBySource(reference, durationSeconds: durationSeconds)
    let hypotheses = try segmentsBySource(hypothesis, durationSeconds: durationSeconds)
    let remoteSpeech = (references[.call] ?? []).filter { !words($0.text).isEmpty && $0.start < $0.end }
    let commits = commitSeconds.sorted()
    var bySource: [String: WordErrors] = [:]
    var expected = SliceCounts()
    var correct = SliceCounts()
    for source in Source.allCases {
      let annotated = try annotate(references[source] ?? [], commits: commits,
        remoteSpeech: source == .microphone ? remoteSpeech : [])
      let decoded = try hypothesisWords(hypotheses[source] ?? [])
      let result = try align(annotated, decoded)
      let referenceCount = annotated.count
      let correctCount = referenceCount - result.deletions - result.substitutions
      bySource[source.rawValue] = WordErrors(
        referenceWords: referenceCount, hypothesisWords: decoded.count, correctWords: correctCount,
        substitutions: result.substitutions, insertions: result.insertions, deletions: result.deletions,
        wordErrorRate: ratio(result.cost, referenceCount), recall: ratio(correctCount, referenceCount))
      for word in annotated { expected.count(word.slices) }
      correct.boundary += result.correct.boundary
      correct.overlap += result.correct.overlap
      correct.shortReply += result.correct.shortReply
    }
    let local = bySource[Source.microphone.rawValue]
    let falseYouWords = local.flatMap { $0.referenceWords == 0 ? $0.hypothesisWords : nil }
    return Score(
      durationSeconds: durationSeconds, bySource: bySource,
      boundaryReferenceWords: recall(correct.boundary, expected.boundary),
      overlappingMicrophoneWords: recall(correct.overlap, expected.overlap),
      shortOverlappingMicrophoneWords: recall(correct.shortReply, expected.shortReply),
      falseYouWords: falseYouWords, falseYouWordsPerMinute: falseYouWords.map { Double($0) * 60 / durationSeconds })
  }

  private static func segmentsBySource(_ segments: [Segment], durationSeconds: Double) throws -> [Source: [Segment]] {
    var result: [Source: [Segment]] = [:]
    for segment in segments {
      guard let source = Source(rawValue: segment.source), segment.start.isFinite, segment.end.isFinite,
        segment.start >= 0, segment.end >= segment.start, segment.end <= durationSeconds
      else { throw ScoringError.invalidSegment(segment.source) }
      result[source, default: []].append(segment)
    }
    return result.mapValues { $0.sorted { $0.start < $1.start } }
  }

  private static func annotate(
    _ segments: [Segment], commits: [Double], remoteSpeech: [Segment]
  ) throws -> [TimedWord] {
    var result: [TimedWord] = []
    var checkpoint = 0
    var remote = 0
    for segment in segments {
      try Task.checkCancellation()
      let spellings = words(segment.text)
      guard spellings.count <= maximumWordsPerSource - result.count else { throw ScoringError.tooManyWords }
      while checkpoint < commits.count, commits[checkpoint] <= segment.start { checkpoint += 1 }
      while remote < remoteSpeech.count, remoteSpeech[remote].end <= segment.start { remote += 1 }
      var slices: Slices = []
      if checkpoint < commits.count, commits[checkpoint] < segment.end { slices.insert(.boundary) }
      if remote < remoteSpeech.count, segment.start < segment.end, remoteSpeech[remote].start < segment.end {
        slices.insert(.overlap)
        if spellings.count <= 3 { slices.insert(.shortReply) }
      }
      result.append(contentsOf: spellings.map {
        TimedWord(spelling: $0, start: segment.start, end: segment.end, slices: slices)
      })
    }
    return result
  }

  private static func hypothesisWords(_ segments: [Segment]) throws -> [TimedWord] {
    var result: [TimedWord] = []
    for segment in segments {
      try Task.checkCancellation()
      let decoded = words(segment.text)
      guard decoded.count <= maximumWordsPerSource - result.count else { throw ScoringError.tooManyWords }
      result.append(contentsOf: decoded.map {
        TimedWord(spelling: $0, start: segment.start, end: segment.end, slices: [])
      })
    }
    return result
  }

  private static func align(_ reference: [TimedWord], _ hypothesis: [TimedWord]) throws -> Alignment {
    if reference.isEmpty { return Alignment(insertions: hypothesis.count) }
    if hypothesis.isEmpty { return Alignment(deletions: reference.count) }
    guard reference.count <= maximumComparisonCells / hypothesis.count else { throw ScoringError.comparisonTooLarge }

    // Only the two rows bordering this position are needed for the score.
    // At the same edit cost, favor time-compatible exact matches. Break
    // remaining ties with diagonal, deletion, then insertion.
    var previous = (0...hypothesis.count).map { Alignment(insertions: $0) }
    var current = previous
    for (row, word) in reference.enumerated() {
      try Task.checkCancellation()
      current[0] = Alignment(deletions: row + 1)
      for (index, candidate) in hypothesis.enumerated() {
        let column = index + 1
        var best = previous[index]
        if word.spelling != candidate.spelling {
          best.substitutions += 1
        } else if word.isNear(candidate) {
          best.timedMatches += 1
          best.correct.count(word.slices)
        }
        var deletion = previous[column]
        deletion.deletions += 1
        if deletion.improves(on: best) { best = deletion }
        var insertion = current[index]
        insertion.insertions += 1
        if insertion.improves(on: best) { best = insertion }
        current[column] = best
      }
      swap(&previous, &current)
    }
    return previous[hypothesis.count]
  }

  private static func words(_ text: String) -> [String] {
    let normalized = text.lowercased().precomposedStringWithCanonicalMapping
    var result: [String] = []
    var word = ""
    for index in normalized.indices {
      let character = normalized[index]
      if character.isLetter || character.isNumber {
        word.append(character)
      } else {
        let next = normalized.index(after: index)
        if (character == "'" || character == "’"), !word.isEmpty, next < normalized.endIndex,
          normalized[next].isLetter || normalized[next].isNumber
        {
          word.append("'")
        } else if !word.isEmpty {
          result.append(word)
          word = ""
        }
      }
    }
    if !word.isEmpty { result.append(word) }
    return result
  }

  private static func recall(_ correct: Int, _ total: Int) -> ReferenceWords {
    ReferenceWords(referenceWords: total, correctWords: correct, recall: ratio(correct, total))
  }

  private static func ratio(_ numerator: Int, _ denominator: Int) -> Double? {
    guard denominator > 0 else { return nil }
    return Double(numerator) / Double(denominator)
  }
}
