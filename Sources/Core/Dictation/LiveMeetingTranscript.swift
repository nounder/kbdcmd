import Foundation

/// Keeps the selectable text and timestamped rows in step with transcript edits.
/// A new preview only formats the uncommitted turns.
public struct LiveMeetingTranscript {
  public struct Row: Identifiable {
    fileprivate struct Start: Hashable {
      let source: MeetingAudioSource
      let sample: Int
    }

    public struct ID: Hashable {
      fileprivate let start: Start
      fileprivate let occurrence: Int
    }

    public fileprivate(set) var id: ID
    public let isPreview: Bool
    public let timestamp: String
    public let text: AttributedString
    fileprivate let displayedLine: MeetingTranscriptLine
  }

  /// A single row identity survives the transition from preview to committed,
  /// without copying the committed rows into an array on each preview.
  public struct Rows: RandomAccessCollection {
    fileprivate let committed: [Row]
    fileprivate let preview: [Row]

    public var startIndex: Int { 0 }
    public var endIndex: Int { committed.count + preview.count }
    public subscript(_ index: Int) -> Row {
      index < committed.count ? committed[index] : preview[index - committed.count]
    }
  }

  public private(set) var committed: [MeetingTranscriptLine] = []
  public private(set) var preview: [MeetingTranscriptLine] = []
  public private(set) var committedText = AttributedString()
  public private(set) var previewText = AttributedString()

  private var committedRows: [Row] = []
  private var previewRows: [Row] = []
  private var occurrences: [Row.Start: Int] = [:]
  private let replacements: WordReplacements
  private let formatLine: (MeetingTranscriptLine) -> AttributedString

  public init(replacements: WordReplacements = .empty,
    formatLine: @escaping (MeetingTranscriptLine) -> AttributedString
  ) {
    self.replacements = replacements
    self.formatLine = formatLine
  }

  public var rows: Rows { Rows(committed: committedRows, preview: previewRows) }
  public var archiveTurns: [MeetingTranscriptLine] { committedRows.map(\.displayedLine) }

  public func plainText(includingTimestamps: Bool, includingPreview: Bool = false) -> String {
    rows.prefix(includingPreview ? rows.count : committedRows.count)
      .map { $0.displayedLine.plainText(includingTimestamp: includingTimestamps) }
      .joined(separator: "\n\n")
  }

  public mutating func setPreview(_ lines: [MeetingTranscriptLine]) {
    preview = lines
    previewRows = lines.map { row(for: $0, isPreview: true) }
    updatePreviewIdentities()
    previewText = AttributedString()
    for (index, row) in previewRows.enumerated() {
      if index > 0 { previewText += AttributedString("\n\n") }
      previewText += row.text
    }
  }

  public mutating func append(_ lines: [MeetingTranscriptLine]) {
    guard !lines.isEmpty else { return }
    committed.append(contentsOf: lines)
    for line in lines {
      appendRow(row(for: line))
    }
    updatePreviewIdentities()
  }

  public mutating func setCommitted(_ lines: [MeetingTranscriptLine]) {
    committed = []
    committedRows = []
    committedText = AttributedString()
    occurrences = [:]
    append(lines)
    if lines.isEmpty { updatePreviewIdentities() }
  }

  public mutating func apply(_ revisions: [MeetingTranscriptRevision]) {
    for revision in revisions {
      guard let range = revision.replacementRange(in: committed) else { continue }
      committed.replaceSubrange(range, with: revision.lines)

      let updated = revision.lines.map { row(for: $0) }
      replaceText(in: range, with: updated)
      replaceRows(in: range, with: updated)
    }
    updatePreviewIdentities()
  }

  // The separator preceding a row belongs to that row. Keep the rest of the
  // attributed string intact, with its existing attributes and paragraph breaks.
  private mutating func replaceText(in range: Range<Int>, with rows: [Row]) {
    let lower = textIndex(before: range.lowerBound)
    var upper = textIndex(before: range.upperBound)
    var replacement = AttributedString()
    for (offset, row) in rows.enumerated() {
      if range.lowerBound + offset > 0 { replacement += AttributedString("\n\n") }
      replacement += row.text
    }
    if rows.isEmpty && range.lowerBound == 0 && upper < committedText.endIndex {
      upper = committedText.unicodeScalars.index(upper, offsetBy: 2)
    }
    committedText.replaceSubrange(lower..<upper, with: replacement)
  }

  private func textIndex(before row: Int) -> AttributedString.Index {
    // Live corrections usually affect the latest turns. Walk from the nearer
    // end so appending or revising the last turn costs nothing for older rows.
    let fromStart = row <= committedRows.count / 2
    let range = fromStart ? 0..<row : row..<committedRows.count
    let length = range.reduce(0) { count, index in
      count + committedRows[index].text.unicodeScalars.count + (index == 0 ? 0 : 2)
    }
    return committedText.unicodeScalars.index(fromStart ? committedText.startIndex : committedText.endIndex,
      offsetBy: fromStart ? length : -length)
  }

  private mutating func replaceRows(in range: Range<Int>, with replacement: [Row]) {
    if range.count == replacement.count
      && zip(committedRows[range], replacement).allSatisfy({ $0.id.start == $1.id.start })
    {
      for (index, var row) in zip(range, replacement) {
        row.id = committedRows[index].id
        committedRows[index] = row
      }
      return
    }

    // Splitting or joining turns can change occurrence numbers for later
    // rows sharing a source and start sample. Reuse their formatted contents.
    for row in committedRows[range.lowerBound...] {
      let start = row.id.start
      if occurrences[start] == 1 { occurrences[start] = nil }
      else { occurrences[start, default: 0] -= 1 }
    }
    committedRows.replaceSubrange(range, with: replacement)
    for index in range.lowerBound..<committedRows.count {
      let start = committedRows[index].id.start
      committedRows[index].id = Row.ID(start: start, occurrence: occurrences[start, default: 0])
      occurrences[start, default: 0] += 1
    }
  }

  private func row(for line: MeetingTranscriptLine, isPreview: Bool = false) -> Row {
    let start = Row.Start(source: line.source, sample: line.startSample)
    // Keep the recognizer's words and original lines intact for speaker
    // revisions, preview promotion and Refine after Stop.
    var displayed = line
    displayed.text = replacements.applying(to: line.text).text
    return Row(id: Row.ID(start: start, occurrence: 0), isPreview: isPreview,
      timestamp: line.timestamp, text: formatLine(displayed), displayedLine: displayed)
  }

  private mutating func appendRow(_ row: Row) {
    var row = row
    row.id = Row.ID(start: row.id.start, occurrence: occurrences[row.id.start, default: 0])
    if !committedRows.isEmpty { committedText += AttributedString("\n\n") }
    committedText += row.text
    committedRows.append(row)
    occurrences[row.id.start, default: 0] += 1
  }

  private mutating func updatePreviewIdentities() {
    var extraOccurrences: [Row.Start: Int] = [:]
    for index in previewRows.indices {
      let start = previewRows[index].id.start
      let occurrence = occurrences[start, default: 0] + extraOccurrences[start, default: 0]
      extraOccurrences[start, default: 0] += 1
      previewRows[index].id = Row.ID(start: start, occurrence: occurrence)
    }
  }
}

/// Follow the end while reading live. A speaker correction can change the
/// layout while the reader is looking at an earlier part of the transcript.
public struct LiveTranscriptViewport: Equatable {
  private let contentSize: CGSize
  private let viewportSize: CGSize
  private let offset: CGFloat
  private let distanceToEnd: CGFloat

  public init(contentSize: CGSize, viewportSize: CGSize, offset: CGFloat, visibleBottom: CGFloat) {
    self.contentSize = contentSize
    self.viewportSize = viewportSize
    self.offset = offset
    self.distanceToEnd = contentSize.height - visibleBottom
  }

  public var isNearEnd: Bool { distanceToEnd <= 32 }

  public func shouldScrollToEnd(
    from old: Self, userIsScrolling: Bool, followsLive: inout Bool
  ) -> Bool {
    let layoutChanged = old.contentSize != contentSize || old.viewportSize != viewportSize
    let bottomOffset = max(0, contentSize.height - viewportSize.height)
    let movedAboveAnchor = offset + 1 < min(old.offset, bottomOffset)
    if userIsScrolling || movedAboveAnchor || (old.offset != offset && (!layoutChanged || isNearEnd)) {
      followsLive = isNearEnd
      return false
    }
    return layoutChanged && followsLive && distanceToEnd > 1
  }
}
