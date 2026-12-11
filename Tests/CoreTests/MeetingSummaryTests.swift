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
}
