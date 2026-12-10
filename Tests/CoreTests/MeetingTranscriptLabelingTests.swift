import Testing

@testable import Core

struct MeetingTranscriptLabelingTests {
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

  private func line(_ source: MeetingAudioSource, _ words: [String], at sample: Int) -> MeetingTranscriptLine {
    let timed = words.enumerated().map { index, text in
      MeetingTranscriptLine.TimedWord(text: text, startSample: sample + 1_600 * index,
        endSample: sample + 1_600 * (index + 1))
    }
    return MeetingTranscriptLine(source: source, text: words.joined(separator: " "),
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
