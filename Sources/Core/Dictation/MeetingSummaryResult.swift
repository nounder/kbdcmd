public struct MeetingSummaryResult: Sendable, Equatable {
  public struct Section: Sendable, Equatable {
    public let parts: ClosedRange<Int>
    public let summary: MeetingSummary
  }

  public let sections: [Section]
  public let partCount: Int
  public let skippedPartCount: Int

  /// A nil response means the model declined that request. An empty summary means it accepted the
  /// request and found no usable notes. After a declined merge, keep further notes in separate sections.
  public static func generate(
    chunks: [[MeetingSummarySource]],
    extract: ([MeetingSummarySource], Int) async throws -> MeetingSummary?,
    merge: (MeetingSummary, MeetingSummary, Int) async throws -> MeetingSummary?
  ) async throws -> Self {
    var sections: [Section] = []
    var skippedPartCount = 0
    for (index, chunk) in chunks.enumerated() {
      try Task.checkCancellation()
      let part = index + 1
      let extracted = try await extract(chunk, part)
      try Task.checkCancellation()
      guard let section = extracted else {
        skippedPartCount += 1
        continue
      }
      guard !section.isEmpty else { continue }

      if sections.count == 1, let earlier = sections.first,
        let merged = try await merge(earlier.summary, section, part)
      {
        sections[0] = Section(parts: earlier.parts.lowerBound...part, summary: merged)
      } else {
        sections.append(Section(parts: part...part, summary: section))
      }
    }
    try Task.checkCancellation()
    return Self(sections: sections, partCount: chunks.count, skippedPartCount: skippedPartCount)
  }
}
