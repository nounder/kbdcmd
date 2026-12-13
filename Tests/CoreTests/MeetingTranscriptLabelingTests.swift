import Foundation
import Testing

@testable import Core

struct MeetingTranscriptLabelingTests {
  @Test func onlyVoicesInCommittedSpeechUseUpSpeakerNumbers() {
    var labels = MeetingTranscriptLabeling()
    let evidence = MeetingTranscriptLabeling.Evidence(producedThrough: 8_000, observedThrough: 8_000,
      finished: false) { start, _ in
      switch start {
      case 0: return 5
      case 3_200: return 0
      default: return 3
      }
    }
    _ = labels.render([line(.call, ["Noise"], at: 0)], committed: false, evidence: evidence, normalize: { $0 })
    let turns = labels.render([line(.call, ["Hello.", "Hi!", "Welcome."], at: 1_600)],
      committed: true, evidence: evidence, normalize: { $0 })
    #expect(turns.map(\.formattedText) == ["Speaker 1: Hello.", "Speaker 2: Hi!", "Speaker 1: Welcome."])
    let reply = labels.render([line(.call, ["Thanks."], at: 6_400)], committed: true,
      evidence: evidence, normalize: { $0 })
    #expect(reply.first?.timedWords.first?.speakerID == 0)
  }

  @Test func aShortTimingGapDoesNotSplitTheSameVoiceLiveOrInTheArchive() async throws {
    let talk = line(.call, ["You", "got", "to", "inflate."], at: 0)
    var labels = MeetingTranscriptLabeling()
    var timeline = MeetingSpeakerTimeline()
    for _ in 0..<5 { timeline.append(.speaker(0)) }
    let initial = MeetingTranscriptLabeling.Evidence(producedThrough: 1_600, observedThrough: 6_400,
      finished: false, speaker: timeline.speaker(in:through:))
    var live = LiveMeetingTranscript { AttributedString($0.formattedText) }
    live.append(labels.render([talk], committed: true, evidence: initial, normalize: { $0 }))
    #expect(live.committed.last?.speakerLabelStatus == .pending)

    for _ in 0..<5 { timeline.append(.silence) }
    for _ in 0..<10 { timeline.append(.speaker(0)) }
    let complete = MeetingTranscriptLabeling.Evidence(producedThrough: 6_400, observedThrough: 6_400,
      finished: true, speaker: timeline.speaker(in:through:))
    live.apply(labels.resolve(evidence: complete, normalize: { $0 }))
    #expect(String(live.committedText.characters) == "Speaker 1: You got to inflate.")

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let text = live.committed.map { $0.plainText(includingTimestamp: true) }.joined(separator: "\n\n")
    let saved = try await archive.save(id: UUID(), applicationName: "Browser", startedAt: Date(),
      duration: 1, text: text, turns: live.committed)
    let entry = try #require(saved)
    let turns = try #require(try await archive.timedTurns(for: entry))
    #expect(turns.map(\.speakerID) == [0])
    #expect(turns.flatMap(\.words).map(\.speakerID) == [0, 0, 0, 0])
    #expect(turns.flatMap(\.words).map(\.startSample) == [0, 1_600, 3_200, 4_800])
  }

  @Test func timedWordsUseTheCaptureClockAndCommitLimit() throws {
    let audio = MeetingAudioWindow(tracks: [:], playbackHistory: [], microphoneHistory: [],
      coverage: [:], captureStartSample: 8_000, bufferStartSample: 4_000, frameCount: 12_000, revision: 1)
    let relative = MeetingTranscriptLine(source: .call, text: "One two.", encoderFrame: 3, lastEncoderFrame: 6,
      words: [.init(text: "One", frame: 3, lastFrame: 4), .init(text: "two.", frame: 5, lastFrame: 6)])

    let timed = relative.timed(in: audio, through: 11_000)

    #expect(timed.startSample == 8_000)
    #expect(timed.endSample == 11_000)
    #expect(timed.words.isEmpty)
    #expect(timed.timedWords.map(\.startSample) == [8_000, 10_400])
    #expect(timed.timedWords.map(\.endSample) == [10_400, 11_000])
  }

  @Test func resolvesNewlyAvailableLabelsWithoutDuplicatingText() throws {
    let talk = line(.call, ["First", "reply", "online."], at: 0)
    let later = line(.microphone, ["Yes."], at: 4_800)
    var labels = MeetingTranscriptLabeling()
    let firstEvidence = evidence(through: 1_600)
    let preview = labels.render([talk], committed: false, evidence: firstEvidence, normalize: { $0 })
    #expect(preview.map(\.speakerLabelStatus) == [.assigned, .unknown])
    #expect(preview.allSatisfy { $0.chunkID == nil })
    #expect(labels.resolve(evidence: firstEvidence, normalize: { $0 }).isEmpty)

    var displayed = labels.render([talk], committed: true, evidence: firstEvidence, normalize: { $0 })
    displayed.append(later)
    let chunkID = try #require(displayed.first?.chunkID)
    #expect(displayed.map(\.speakerLabelStatus) == [.assigned, .pending, .unknown])

    let secondEvidence = evidence(through: 3_200)
    let firstRevision = labels.resolve(evidence: secondEvidence, normalize: { $0 })
    #expect(firstRevision.first?.chunkID == chunkID)
    MeetingTranscriptRevision.apply(firstRevision, to: &displayed)
    #expect(displayed.map(\.speakerID) == [0, 1, nil, nil])
    #expect(displayed.map(\.text) == ["First", "reply", "online.", "Yes."])
    #expect(displayed.dropLast().allSatisfy { $0.chunkID == chunkID })

    let completed = evidence(through: 4_800)
    let finalRevision = labels.resolve(evidence: completed, normalize: { $0 })
    MeetingTranscriptRevision.apply(finalRevision, to: &displayed)
    #expect(displayed.map(\.speakerLabelStatus) == [.assigned, .assigned, .unknown, .unknown])
    #expect(displayed.allSatisfy { $0.chunkID == nil })
    #expect(displayed.map(\.text) == ["First", "reply", "online.", "Yes."])
    #expect(labels.resolve(evidence: completed, normalize: { $0 }).isEmpty)
  }

  @Test func aDelayedFirstWordDoesNotExpireNewerWordsInTheSameChunk() {
    let opening = line(.call, ["First."], at: 16_000)
    let reply = line(.call, ["Reply."], at: 56_000)
    var labels = MeetingTranscriptLabeling()
    let first = MeetingTranscriptLabeling.Evidence(producedThrough: 16_000, observedThrough: 60_800,
      finished: false) { _, _ in nil }
    var shown = labels.render([opening, reply], committed: true, evidence: first, normalize: { $0 })
    let resumed = MeetingTranscriptLabeling.Evidence(producedThrough: 48_000, observedThrough: 67_200,
      finished: false) { _, _ in 0 }
    MeetingTranscriptRevision.apply(labels.resolve(evidence: resumed, normalize: { $0 }), to: &shown)
    #expect(shown.map(\.speakerLabelStatus) == [.assigned, .pending])

    let stop = MeetingTranscriptLabeling.Evidence(producedThrough: 67_200, observedThrough: 67_200,
      finished: true) { start, _ in start < 48_000 ? 0 : 1 }
    MeetingTranscriptRevision.apply(labels.resolve(evidence: stop, normalize: { $0 }), to: &shown)
    #expect(shown.map(\.formattedText) == ["Speaker 1: First.", "Speaker 2: Reply."])
    #expect(shown.allSatisfy { $0.chunkID == nil })
  }

  @Test func preservesFormattedAmountAcrossSpeakerLabelBoundaries() {
    let normalize = InverseTextNormalizer.normalize
    let talk = line(.call, ["transfer", "twenty", "five", "thousand", "dollars"], at: 0, normalize: normalize)
    let expected = "Speaker: transfer $25,000"
    let speaker: (Int, Int) -> Int? = { _, end in end <= 4_800 ? 0 : nil }
    let initial = MeetingTranscriptLabeling.Evidence(producedThrough: 4_800, observedThrough: 8_000,
      finished: false, speaker: speaker)
    let stop = MeetingTranscriptLabeling.Evidence(producedThrough: 8_000, observedThrough: 8_000,
      finished: true, speaker: speaker)
    var labels = MeetingTranscriptLabeling()

    let preview = labels.render([talk], committed: false, evidence: initial, normalize: normalize)
    #expect(preview.map(\.formattedText) == [expected])

    var displayed = labels.render([talk], committed: true, evidence: initial, normalize: normalize)
    #expect(displayed.map(\.formattedText) == [expected])
    #expect(displayed.map(\.speakerLabelStatus) == [.pending])

    let revisions = labels.resolve(evidence: stop, normalize: normalize)
    #expect(revisions.count == 1)
    MeetingTranscriptRevision.apply(revisions, to: &displayed)
    #expect(displayed.map { $0.plainText(includingTimestamp: false) } == [expected])
    let words = displayed.flatMap(\.timedWords)
    #expect(words.map(\.text) == talk.timedWords.map(\.text))
    #expect(words.map(\.startSample) == talk.timedWords.map(\.startSample))
    #expect(words.map(\.endSample) == talk.timedWords.map(\.endSample))
    #expect(words.map(\.speakerID) == [0, 0, 0, nil, nil])
    #expect(words.allSatisfy { $0.speakerLabelStatus != .pending })
  }

  @Test func flushOrFailureFinalizesPendingWordsAsGeneric() {
    let opening = line(.call, ["One", "two."], at: 0)
    let initial = evidence(through: 1_600)
    let stop = MeetingTranscriptLabeling.Evidence(producedThrough: 1_600, observedThrough: 3_200,
      finished: true, speaker: initial.speaker)
    for terminalEvidence in [stop, nil] {
      var labels = MeetingTranscriptLabeling()
      var displayed = labels.render([opening], committed: true, evidence: initial, normalize: { $0 })
      MeetingTranscriptRevision.apply(labels.resolve(evidence: terminalEvidence, normalize: { $0 }), to: &displayed)

      #expect(displayed.map(\.formattedText) == ["Speaker 1: One", "Speaker: two."])
      #expect(displayed.map(\.speakerLabelStatus) == [.assigned, .unknown])
      #expect(displayed.allSatisfy { $0.chunkID == nil })
      #expect(labels.resolve(evidence: terminalEvidence, normalize: { $0 }).isEmpty)
    }
  }

  @Test func unresolvedChunksHaveAnAudioTimeLimitAndBoundedStorage() {
    var labels = MeetingTranscriptLabeling()
    let waiting = evidence(through: 0)
    var displayed: [MeetingTranscriptLine] = []
    for index in 0..<6 {
      let line = line(.call, ["Message"], at: index * 1_600)
      displayed += labels.render([line], committed: true, evidence: waiting, normalize: { $0 })
    }
    #expect(displayed.filter { $0.speakerLabelStatus == .pending }.count == 4)

    let delayed = MeetingTranscriptLabeling.Evidence(producedThrough: 0, observedThrough: 56_000,
      finished: false, speaker: waiting.speaker)
    MeetingTranscriptRevision.apply(labels.resolve(evidence: delayed, normalize: { $0 }), to: &displayed)

    #expect(displayed.count == 6)
    #expect(displayed.allSatisfy { $0.speakerLabelStatus == .unknown && $0.chunkID == nil })
    #expect(labels.resolve(evidence: delayed, normalize: { $0 }).isEmpty)
  }

  private func line(
    _ source: MeetingAudioSource, _ words: [String], at sample: Int, normalize: (String) -> String = { $0 }
  ) -> MeetingTranscriptLine {
    let timed = words.enumerated().map { index, text in
      MeetingTranscriptLine.TimedWord(text: text, startSample: sample + 1_600 * index,
        endSample: sample + 1_600 * (index + 1))
    }
    return MeetingTranscriptLine(source: source, text: normalize(words.joined(separator: " ")),
      encoderFrame: 0, lastEncoderFrame: 0, elapsedSample: sample,
      pastEndSample: timed.last!.endSample, timedWords: timed)
  }

  private func evidence(through: Int) -> MeetingTranscriptLabeling.Evidence {
    MeetingTranscriptLabeling.Evidence(producedThrough: through, observedThrough: through, finished: false) { start, _ in
      switch start {
      case 0: return 0
      case 1_600: return 1
      default: return nil
      }
    }
  }
}
