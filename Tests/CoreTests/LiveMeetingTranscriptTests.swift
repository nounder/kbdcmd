import Foundation
import Testing

@testable import Core

struct LiveMeetingTranscriptTests {
  @Test func lateSpeakerCorrectionPreservesEarlierReadingPosition() {
    var formatted: [String] = []
    var transcript = LiveMeetingTranscript { line in
      formatted.append(line.formattedText)
      return AttributedString(line.formattedText)
    }
    let pendingID = UUID()
    let earlier = turn("Earlier 👩🏽‍💻", at: 0)
    var pending = turn("Two speakers", at: 16_000)
    pending.chunkID = pendingID
    let later = turn("Later reply", at: 48_000)
    transcript.append([earlier, pending, later])
    let originalIDs = transcript.rows.map(\.id)

    var followsLive = true
    let bottom = viewport(offset: 800, contentHeight: 1_000)
    let reading = viewport(offset: 250, contentHeight: 1_000)
    #expect(!reading.shouldScrollToEnd(from: bottom, userIsScrolling: true, followsLive: &followsLive))
    #expect(!followsLive)

    let labels = [turn("Two", at: 16_000, speaker: 0), turn("speakers", at: 32_000, speaker: 1)]
    formatted.removeAll()
    transcript.apply([MeetingTranscriptRevision(chunkID: pendingID, lines: labels)])
    #expect(formatted == labels.map(\.formattedText))
    #expect(transcript.rows.map(\.id)[0] == originalIDs[0])
    #expect(transcript.rows.map(\.id)[1] == originalIDs[1])
    #expect(transcript.rows.map(\.id)[3] == originalIDs[2])
    let turns = [earlier] + labels + [later]
    #expect(transcript.committed == turns)
    #expect(transcript.rows.map { String($0.text.characters) } == turns.map(\.formattedText))
    #expect(String(transcript.committedText.characters) == turns.map(\.formattedText).joined(separator: "\n\n"))

    let afterCorrection = viewport(offset: 250, contentHeight: 1_030)
    #expect(!afterCorrection.shouldScrollToEnd(from: reading, userIsScrolling: false, followsLive: &followsLive))
    #expect(!followsLive)
    let backAtEnd = viewport(offset: 830, contentHeight: 1_030)
    #expect(!backAtEnd.shouldScrollToEnd(from: afterCorrection, userIsScrolling: true, followsLive: &followsLive))
    #expect(followsLive)
    #expect(viewport(offset: 830, contentHeight: 1_060)
      .shouldScrollToEnd(from: backAtEnd, userIsScrolling: false, followsLive: &followsLive))
  }

  @Test func previewEditsReuseCommittedTextAndPreserveRowIdentityWhenCommitted() {
    var calls = 0
    var transcript = LiveMeetingTranscript { line in
      calls += 1
      return AttributedString(line.formattedText)
    }
    let earlier = turn("First", at: 0)
    let tentative = turn("Secon", at: 0)
    let final = turn("Second", at: 0)
    transcript.append([earlier])
    transcript.setPreview([tentative])
    let ids = transcript.rows.map(\.id)
    #expect(Set(ids).count == 2)
    transcript.setPreview([final])
    #expect(calls == 3)
    #expect(transcript.rows.map(\.id) == ids)
    #expect(String(transcript.previewText.characters) == final.formattedText)
    #expect(String(transcript.committedText.characters) == earlier.formattedText)

    transcript.append([final])
    transcript.setPreview([])
    #expect(transcript.rows.map(\.id) == ids)
    #expect(transcript.rows.allSatisfy { !$0.isPreview })
    #expect(String(transcript.committedText.characters) == "Speaker: First\n\nSpeaker: Second")

    // A replacement after stop, or restoring the previous capture, clears old row keys.
    transcript.setCommitted([earlier])
    transcript.setPreview([final])
    #expect(transcript.rows.map(\.id) == ids)
    #expect(transcript.rows[1].isPreview)
  }

  @Test func applyingCorrectionsToEitherEndPreservesParagraphsAndDuplicateRowKeys() {
    var transcript = LiveMeetingTranscript { AttributedString($0.formattedText) }
    let headID = UUID(), tailID = UUID()
    var head = turn("👨‍👩‍👧‍👦 Cafe\u{301}", at: 0)
    head.chunkID = headID
    let middle = turn("Middle", at: 0)
    var tail = turn("Żółć ✈️", at: 32_000)
    tail.chunkID = tailID
    transcript.setCommitted([head, middle, tail])
    let previous = transcript
    let ids = transcript.rows.map(\.id)
    transcript.setPreview([turn("Preview", at: 0)])

    // A label-only change retains its existing timestamped row.
    var relabeled = head
    relabeled.playbackSpeaker = 1
    transcript.apply([.init(chunkID: headID, lines: [relabeled])])
    #expect(transcript.rows.prefix(3).map(\.id) == ids)
    #expect(String(transcript.committedText.characters) ==
      [relabeled, middle, tail].map(\.formattedText).joined(separator: "\n\n"))

    transcript.apply([.init(chunkID: headID, lines: []), .init(chunkID: tailID, lines: [])])
    #expect(String(transcript.committedText.characters) == middle.formattedText)
    #expect(transcript.rows.map(\.id) == Array(ids.prefix(2)))
    #expect(transcript.rows.map(\.isPreview) == [false, true])

    transcript.setPreview([])
    transcript.setCommitted([])
    transcript = previous
    #expect(transcript.rows.map(\.id) == ids)
    #expect(String(transcript.committedText.characters) == [head, middle, tail].map(\.formattedText).joined(separator: "\n\n"))
  }

  private func turn(_ text: String, at sample: Int, speaker: Int? = nil) -> MeetingTranscriptLine {
    MeetingTranscriptLine(source: .call, text: text, encoderFrame: 0, lastEncoderFrame: 0,
      elapsedSample: sample, playbackSpeaker: speaker)
  }

  private func viewport(offset: CGFloat, contentHeight: CGFloat) -> LiveTranscriptViewport {
    LiveTranscriptViewport(contentSize: CGSize(width: 600, height: contentHeight),
      viewportSize: CGSize(width: 600, height: 200), offset: offset, visibleBottom: offset + 200)
  }
}
