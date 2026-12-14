import Foundation
import Testing

@testable import Core

struct MeetingSummaryTests {
  @Test func parsesArchivedAndLegacyLinesWithOriginalUTF16Ranges() {
    let transcript = "  \r\n00:04 Speaker 2: Café 👩🏽‍💻\r\n\r\n12:03:09 You: Åsa agreed.\nA plain text line.\n"
    let document = transcript as NSString
    let sources = MeetingSummarySource.parse(transcript)

    #expect(sources.map(\.id) == [1, 2, 3])
    #expect(sources.map(\.timestamp) == ["00:04", "12:03:09", nil])
    #expect(sources.map(\.promptLine) == [
      "[1] Speaker 2: Café 👩🏽‍💻", "[2] You: Åsa agreed.", "[3] A plain text line.",
    ])
    #expect(sources.map { document.substring(with: $0.range) } == [
      "00:04 Speaker 2: Café 👩🏽‍💻", "12:03:09 You: Åsa agreed.", "A plain text line.",
    ])
    #expect(MeetingSummarySource.parse("\r\n  \t\n").isEmpty)
    #expect(MeetingSummarySource.parse("60:02 plain text").first?.text == "60:02 plain text")
  }

  @Test func fitsWholeTurnsInOrderUsingTheFormattedPrompt() async throws {
    let sources = MeetingSummarySource.parse("A\nB\nC\nD\nE")
    let chunks = try await MeetingSummarySource.chunks(sources, maximumTokens: 11) { $0.count }

    #expect(chunks.map { $0.map(\.id) } == [[1, 2], [3, 4], [5]])
    #expect(chunks.flatMap { $0 } == sources)
  }

  @Test func splitsAnOversizedUnicodeTurnWithoutLosingOriginalTextOrCitation() async throws {
    let sources = MeetingSummarySource.parse("00:21 You: 👩🏽‍💻 one two 👩🏽‍💻 three four five\nNext")
    let first = try #require(sources.first)
    let chunks = try await MeetingSummarySource.chunks(sources, maximumTokens: 21) { $0.utf8.count }
    let pieces = chunks.flatMap { $0 }.filter { $0.id == first.id }

    #expect(pieces.count > 1)
    #expect(pieces.map(\.text).joined() == first.text)
    #expect(pieces.allSatisfy { $0.range == first.range && $0.timestamp == first.timestamp })
    #expect(chunks.allSatisfy { $0.map(\.promptLine).joined(separator: "\n").utf8.count <= 21 })
    #expect(chunks.last?.last == sources.last)
  }

  @Test func reportsAnImpossibleBudgetAndHonorsCancellation() async throws {
    let sources = MeetingSummarySource.parse("Something to summarize")
    await #expect(throws: (any Error).self) {
      try await MeetingSummarySource.chunks(sources, maximumTokens: 4) { $0.count }
    }

    let canceled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await MeetingSummarySource.chunks(sources, maximumTokens: 80) { $0.count }
    }
    await #expect(throws: CancellationError.self) { try await canceled.value }
  }

  @Test func keepsOnlyUsableItemsAndTheirValidUniqueCitations() {
    let summary = MeetingSummary(
      highlights: [.init(text: "Uncited highlight", sourceIDs: [])],
      decisions: [
        .init(text: "  Keep the existing vendor. ", sourceIDs: [3, 99, 1, 3]),
        .init(text: "  \n", sourceIDs: [1]),
      ],
      actionItems: [.init(text: "Send the report.", owner: "Mia", deadline: "Friday", sourceIDs: [3])],
      openQuestions: [.init(text: "Invented question", sourceIDs: [99])])

    let filtered = summary.validatingSources([1, 3])
    #expect(filtered.highlights.isEmpty)
    #expect(filtered.decisions == [.init(text: "Keep the existing vendor.", sourceIDs: [3, 1])])
    #expect(filtered.actionItems == summary.actionItems)
    #expect(filtered.openQuestions.isEmpty)
    #expect(summary.validatingSources([]).isEmpty)
  }

  @Test func preservesNotesBeforeAndAfterADeclinedPart() async throws {
    let first = MeetingSummary.Item(text: "Reviewed the budget.", sourceIDs: [1])
    let last = MeetingSummary.Item(text: "Approved the launch plan.", sourceIDs: [3])
    let chunks = MeetingSummarySource.parse("First\nDeclined\nLast").map { [$0] }
    var processed = [Int]()

    let result = try await MeetingSummaryResult.generate(chunks: chunks) { _, part in
      processed.append(part)
      switch part {
      case 1: return MeetingSummary(highlights: [first])
      case 2: return nil
      default: return MeetingSummary(highlights: [last])
      }
    } merge: { earlier, later, _ in
      MeetingSummary(highlights: earlier.highlights + later.highlights)
    }

    #expect(processed == [1, 2, 3])
    #expect(result.partCount == 3)
    #expect(result.skippedPartCount == 1)
    #expect(result.sections.map(\.parts) == [1...3])
    #expect(result.sections.map(\.summary.highlights) == [[first, last]])
  }

  @Test func keepsSectionsInOrderAndStopsMergingAfterADecline() async throws {
    let chunks = MeetingSummarySource.parse("First\nSecond\nThird\nFourth").map { [$0] }
    var mergeAttempts = [Int]()

    let result = try await MeetingSummaryResult.generate(chunks: chunks) { chunk, part in
      MeetingSummary(highlights: [.init(text: "Note \(part)", sourceIDs: chunk.map(\.id))])
    } merge: { earlier, later, part in
      mergeAttempts.append(part)
      return part == 2 ? MeetingSummary(highlights: earlier.highlights + later.highlights) : nil
    }

    #expect(mergeAttempts == [2, 3])
    #expect(result.skippedPartCount == 0)
    #expect(result.sections.map(\.parts) == [1...2, 3...3, 4...4])
    #expect(result.sections.map { $0.summary.highlights.flatMap(\.sourceIDs) } == [[1, 2], [3], [4]])
  }

  @Test func distinguishesDeclinedPartsFromAcceptedPartsWithNoNotes() async throws {
    let chunks = MeetingSummarySource.parse("Empty notes\nDeclined").map { [$0] }

    let result = try await MeetingSummaryResult.generate(chunks: chunks) { _, part in
      part == 1 ? MeetingSummary() : nil
    } merge: { _, _, _ in
      Issue.record("Merging requires two sections containing notes.")
      return nil
    }

    #expect(result.sections.isEmpty)
    #expect(result.skippedPartCount == 1)
    #expect(result.partCount == 2)
  }

  @Test func propagatesFailuresOtherThanDeclines() async throws {
    let chunks = MeetingSummarySource.parse("First\nSecond").map { [$0] }
    var processed = [Int]()

    await #expect(throws: CancellationError.self) {
      try await MeetingSummaryResult.generate(chunks: chunks) { _, part in
        processed.append(part)
        throw CancellationError()
      } merge: { _, _, _ in
        Issue.record("No notes were extracted.")
        return nil
      }
    }
    #expect(processed == [1])
  }

  @Test func decodesPlainModelNotesWithValidCitations() throws {
    let response = """
      ```json
      [
        {"kind":"highlight","text":" Reviewed the draft. ","sourceIDs":[2,2]},
        {"kind":"decision","text":"Keep the date.","sourceIDs":[3]},
        {"kind":"action","text":"Send the revision.","sourceIDs":[2,999]},
        {"kind":"question","text":"Which team will attend?","sourceIDs":[2,3]}
      ]
      ```
      """

    let summary = try #require(MeetingSummary.decodeTextNotes(response, sourceIDs: [2, 3]))

    #expect(summary.highlights == [.init(text: "Reviewed the draft.", sourceIDs: [2])])
    #expect(summary.decisions == [.init(text: "Keep the date.", sourceIDs: [3])])
    #expect(summary.actionItems.isEmpty)
    #expect(summary.openQuestions == [.init(text: "Which team will attend?", sourceIDs: [2, 3])])
  }

  @Test func rejectsRefusalsAndUnusablePlainModelResponses() {
    let responses = [
      "I can't provide a summary.",
      "[]",
      #"[{"kind":"highlight","text":"Incomplete","sourceIDs":[1]"#,
      #"[{"kind":"other","text":"Unsupported category.","sourceIDs":[1]}]"#,
      #"[{"kind":"highlight","text":"Unsupported citation.","sourceIDs":[2]}]"#,
    ]

    for response in responses {
      #expect(MeetingSummary.decodeTextNotes(response, sourceIDs: [1]) == nil)
    }
  }
}
