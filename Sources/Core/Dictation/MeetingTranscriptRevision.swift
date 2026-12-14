import Foundation

/// Replaces a previously displayed chunk after additional speaker evidence.
public struct MeetingTranscriptRevision: Sendable {
  public let chunkID: UUID
  public let lines: [MeetingTranscriptLine]

  public init(chunkID: UUID, lines: [MeetingTranscriptLine]) {
    self.chunkID = chunkID
    self.lines = lines
  }

  public static func apply(_ revisions: [Self], to lines: inout [MeetingTranscriptLine]) {
    for revision in revisions {
      if let range = revision.replacementRange(in: lines) {
        lines.replaceSubrange(range, with: revision.lines)
      }
    }
  }

  func replacementRange(in lines: [MeetingTranscriptLine]) -> Range<Int>? {
    guard let last = lines.lastIndex(where: { $0.chunkID == chunkID }) else { return nil }
    var first = last
    while first > lines.startIndex && lines[first - 1].chunkID == chunkID { first -= 1 }
    return first..<(last + 1)
  }
}

/// Holds only recent chunks with words whose diarization frames are pending.
struct MeetingTranscriptLabeling {
  struct Evidence {
    let producedThrough: Int
    let observedThrough: Int
    let finished: Bool
    let speaker: (Int, Int) -> Int?

    func isPending(through end: Int) -> Bool {
      !finished && end > producedThrough && observedThrough - end < maximumDelay
    }
  }

  private struct Pending {
    let id: UUID
    let original: [MeetingTranscriptLine]
    var displayed: [MeetingTranscriptLine]
    var nextEndSample: Int
  }

  private static let maximumPendingChunks = 4
  private static let maximumDelay = ParakeetConstants.sampleRate * 3
  private var pending: [Pending] = []
  // The model can detect voices without any words (including background audio).
  // Assign display numbers as transcript words settle, ignoring transient previews.
  private var speakerNumbers: [Int: Int] = [:]

  mutating func render(
    _ lines: [MeetingTranscriptLine], committed: Bool, evidence: Evidence?, normalize: (String) -> String
  ) -> [MeetingTranscriptLine] {
    let canDefer = committed && pending.count < Self.maximumPendingChunks
    var numbers = speakerNumbers
    let rendered = Self.render(lines, evidence: evidence, canDefer: canDefer, numbers: &numbers, normalize: normalize)
    if committed { speakerNumbers = numbers }
    guard let nextEndSample = Self.earliestPendingEnd(in: rendered) else { return rendered }
    let id = UUID()
    let displayed = Self.tag(rendered, with: id)
    pending.append(Pending(id: id, original: lines, displayed: displayed, nextEndSample: nextEndSample))
    return displayed
  }

  mutating func resolve(evidence: Evidence?, normalize: (String) -> String) -> [MeetingTranscriptRevision] {
    var retained: [Pending] = []
    var revisions: [MeetingTranscriptRevision] = []
    for var chunk in pending {
      let updated: [MeetingTranscriptLine]
      if let evidence {
        if evidence.isPending(through: chunk.nextEndSample) {
          retained.append(chunk)
          continue
        }
        updated = Self.render(chunk.original, evidence: evidence, canDefer: true,
          numbers: &speakerNumbers, normalize: normalize)
      } else {
        // A model failure is terminal for this session. Keep assignments
        // already delivered and finalize the still-pending words as generic.
        updated = chunk.displayed.map { line in
          var line = line
          line.chunkID = nil
          for index in line.timedWords.indices where line.timedWords[index].speakerLabelStatus == .pending {
            line.timedWords[index].speakerLabelStatus = .unknown
          }
          return line
        }
      }
      if let nextEndSample = Self.earliestPendingEnd(in: updated) {
        chunk.displayed = Self.tag(updated, with: chunk.id)
        chunk.nextEndSample = nextEndSample
        retained.append(chunk)
        revisions.append(MeetingTranscriptRevision(chunkID: chunk.id, lines: chunk.displayed))
      } else {
        revisions.append(MeetingTranscriptRevision(chunkID: chunk.id, lines: updated))
      }
    }
    pending = retained
    return revisions
  }

  private static func render(
    _ lines: [MeetingTranscriptLine], evidence: Evidence?, canDefer: Bool, numbers: inout [Int: Int],
    normalize: (String) -> String
  ) -> [MeetingTranscriptLine] {
    guard let evidence else { return MeetingTranscriptLine.chronological(lines) }
    let labeled = lines.flatMap { line in
      line.labelingTimedWords(normalize: normalize) { word in
        guard word.endSample > word.startSample else { return (.unknown, nil) }
        if word.endSample > evidence.producedThrough {
          return (canDefer && evidence.isPending(through: word.endSample) ? .pending : .unknown, nil)
        }
        if let speaker = evidence.speaker(word.startSample, word.endSample) {
          if numbers[speaker] == nil { numbers[speaker] = numbers.count }
          return (.assigned, numbers[speaker])
        }
        return (.unknown, nil)
      }
    }
    return MeetingTranscriptLine.chronological(labeled)
  }

  private static func earliestPendingEnd(in lines: [MeetingTranscriptLine]) -> Int? {
    lines.lazy.flatMap(\.timedWords).filter { $0.speakerLabelStatus == .pending }.map(\.endSample).min()
  }

  private static func tag(_ lines: [MeetingTranscriptLine], with id: UUID) -> [MeetingTranscriptLine] {
    lines.map { line in
      var line = line
      line.chunkID = id
      return line
    }
  }
}
