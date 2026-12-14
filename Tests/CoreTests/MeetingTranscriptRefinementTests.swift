import Foundation
import Testing

@testable import Core

struct MeetingTranscriptRefinementTests {
  private let boundary = 10 * ParakeetConstants.sampleRate
  private let frame = ParakeetConstants.samplesPerEncoderFrame

  @Test func deletesAJoinDuplicateWhenBothPassesAgree() async throws {
    let source = MeetingAudioSource.call
    let left = line(["send", "the", "results", "to"], endingAt: boundary, speaker: 1)
    let right = line(["to", "the", "manager."], startingAt: boundary, speaker: 1)
    let firstPass = line(["send", "the", "results", "to"], endingAt: boundary, speaker: 1)
    let secondPass = line(["the", "manager."], startingAt: boundary + frame, speaker: 1)
    var windows: [Range<Int>] = []

    let result = try await MeetingTranscriptRefinement.refine([left, right], boundaries: [boundary, 2 * boundary],
      read: { readSource, range in
        #expect(readSource == source)
        windows.append(range)
        return self.voiced(range)
      }, decode: { decodedSource, _, _ in
        #expect(decodedSource == source)
        return [firstPass, secondPass]
      }, normalize: identity)

    #expect(result.map(\.text) == ["send the results to", "the manager."])
    #expect(result.map(\.speakerID) == [1, 1])
    #expect(result[1].timedWords == Array(right.timedWords.dropFirst()))
    #expect(result[1].startSample == right.startSample)
    #expect(windows.count == 2 && windows[0] != windows[1])
    #expect(windows.allSatisfy { $0.count <= ParakeetConstants.maxModelSamples })
  }

  @Test func refinesAJoinInTheRetainedPortionOfALongMeeting() async throws {
    let rate = ParakeetConstants.sampleRate
    let limit = MeetingRefinementAudio.maximumSamples
    let seam = limit - 4 * rate
    let audio = try MeetingRefinementAudio()
    try audio.append(tracks: [.call: voiced((seam - 5 * rate)..<seam)], startSample: seam - 5 * rate,
      frameCount: 5 * rate)
    try audio.append(tracks: [.call: voiced(seam..<(seam + 6 * rate))], startSample: seam, frameCount: 6 * rate)
    try audio.append(tracks: [.call: [0.03]], startSample: limit + 2 * rate, frameCount: 1)

    let left = line(["send", "the", "results", "to"], endingAt: seam)
    let right = line(["to", "the", "manager."], startingAt: seam)
    let later = line(["We", "can", "continue."], startingAt: limit + rate)
    let corrected = line(["the", "manager."], startingAt: seam + frame)
    var windows: [Range<Int>] = []

    let result = try await MeetingTranscriptRefinement.refine([left, right, later], boundaries: audio.boundaries(),
      read: { source, range in
        windows.append(range)
        return try audio.read(source: source, range: range)
      }, decode: { _, _, _ in [left, corrected] }, normalize: identity)

    #expect(windows.count == 2)
    #expect(windows.allSatisfy { $0.upperBound == limit })
    #expect(result.map(\.text) == ["send the results to", "the manager.", "We can continue."])
    #expect(result.last == later)
  }

  @Test func repairsOneWordWithTimedAnchorsAndPreservesPunctuationAndSpeaker() async throws {
    let left = line(["open", "the", "model", "seem,"], endingAt: boundary, speaker: 2)
    let right = line(["before", "the", "next", "test."], startingAt: boundary, speaker: 2)
    let correction = line(["open", "the", "model", "seam"], endingAt: boundary, speaker: 2)

    let result = try await MeetingTranscriptRefinement.refine([left, right], boundaries: [boundary, 2 * boundary],
      read: { _, range in self.voiced(range) }, decode: { _, _, _ in [correction, right] }, normalize: identity)

    #expect(result[0].text == "open the model seam,")
    #expect(result[0].timedWords.last?.text == "seam,")
    #expect(result[0].timedWords.last?.startSample == left.timedWords.last?.startSample)
    #expect(result[0].timedWords.last?.endSample == left.timedWords.last?.endSample)
    #expect(result[0].timedWords.last?.speakerID == 2)
    #expect(result[0].timedWords.dropLast() == left.timedWords.dropLast())
    #expect(result[1] == right)
  }

  @Test func keepsGenuineRepeatedRepliesAndGuardedWords() async throws {
    let left = line(["my", "answer", "is", "yes."], endingAt: boundary)
    let right = line(["Yes,", "this", "works."], startingAt: boundary)
    let hypothesisRight = line(["this", "works."], startingAt: boundary + frame)

    let repeated = try await MeetingTranscriptRefinement.refine([left, right], boundaries: [boundary, 2 * boundary],
      read: { _, range in self.voiced(range) }, decode: { _, _, _ in [left, hypothesisRight] }, normalize: identity)
    #expect(repeated == [left, right])

    let numbered = line(["keep", "the", "value", "13"], endingAt: boundary)
    let hypothesis = line(["keep", "the", "value", "30"], endingAt: boundary)
    let preserved = try await MeetingTranscriptRefinement.refine([numbered, right], boundaries: [boundary, 2 * boundary],
      read: { _, range in self.voiced(range) }, decode: { _, _, _ in [hypothesis, right] }, normalize: identity)
    #expect(preserved == [numbered, right])
  }

  @Test func disagreementOrMisalignedWordsLeaveTheTranscriptUnchanged() async throws {
    let left = line(["open", "the", "audio", "seem"], endingAt: boundary)
    let right = line(["before", "the", "next", "test."], startingAt: boundary)
    let correction = line(["open", "the", "audio", "seam"], endingAt: boundary)
    var decoded = 0

    let disagreement = try await MeetingTranscriptRefinement.refine([left, right], boundaries: [boundary, 2 * boundary],
      read: { _, range in self.voiced(range) }, decode: { _, _, _ in
        decoded += 1
        return decoded == 1 ? [correction, right] : [left, right]
      }, normalize: identity)
    #expect(decoded == 2)
    #expect(disagreement == [left, right])

    let shifted = line(["open", "the", "audio", "seam"], endingAt: boundary - 9 * frame)
    let misaligned = try await MeetingTranscriptRefinement.refine([left, right], boundaries: [boundary, 2 * boundary],
      read: { _, range in self.voiced(range) }, decode: { _, _, _ in [shifted, right] }, normalize: identity)
    #expect(misaligned == [left, right])
  }

  @Test func keepsNumbersProducedByTextNormalization() async throws {
    func normalize(_ text: String) -> String {
      text.replacingOccurrences(of: "thirteen", with: "13")
        .replacingOccurrences(of: "thirty", with: "30")
    }

    let spoken = line(["leave", "it", "at", "thirteen"], endingAt: boundary)
    let formatted = MeetingTranscriptLine(source: spoken.source, text: normalize(spoken.text),
      encoderFrame: 0, lastEncoderFrame: 0, elapsedSample: spoken.startSample, pastEndSample: spoken.endSample,
      timedWords: spoken.timedWords)
    let corrected = line(["leave", "it", "at", "thirty"], endingAt: boundary)
    let right = line(["before", "the", "next", "test."], startingAt: boundary)
    let result = try await MeetingTranscriptRefinement.refine([formatted, right], boundaries: [boundary, 2 * boundary],
      read: { _, range in self.voiced(range) }, decode: { _, _, _ in [corrected, right] }, normalize: normalize)
    #expect(result == [formatted, right])
  }

  @Test func skipsQuietPausesAndUnknownOrDifferentSources() async throws {
    let left = line(["open", "the", "audio", "file"], endingAt: boundary, speaker: 1)
    let matching = line(["before", "the", "next", "test."], startingAt: boundary, speaker: 1)
    let otherSpeaker = line(["before", "the", "next", "test."], startingAt: boundary, speaker: 2)
    let microphone = line(["before", "the", "next", "test."], startingAt: boundary, source: .microphone)

    for original in [[left, matching], [left, otherSpeaker], [left, microphone]] {
      let result = try await MeetingTranscriptRefinement.refine(original, boundaries: [boundary, 2 * boundary],
        read: { _, range in Array(repeating: 0, count: range.count) },
        decode: { _, _, _ in
          Issue.record("A quiet pause or unmatched turn should not be decoded.")
          return []
        }, normalize: identity)
      #expect(result == original)
    }
  }

  private func voiced(_ range: Range<Int>) -> [Float] {
    Array(repeating: 0.03, count: range.count)
  }

  private func line(
    _ text: [String], endingAt end: Int, source: MeetingAudioSource = .call, speaker: Int? = nil
  ) -> MeetingTranscriptLine {
    line(text, startingAt: end - text.count * frame, source: source, speaker: speaker)
  }

  private func line(
    _ text: [String], startingAt start: Int, source: MeetingAudioSource = .call, speaker: Int? = nil
  ) -> MeetingTranscriptLine {
    let words = text.enumerated().map { index, text in
      MeetingTranscriptLine.TimedWord(text: text, startSample: start + index * frame,
        endSample: start + (index + 1) * frame, speakerID: speaker,
        speakerLabelStatus: speaker == nil ? .unknown : .assigned)
    }
    return MeetingTranscriptLine(source: source, text: text.joined(separator: " "),
      encoderFrame: 0, lastEncoderFrame: 0, elapsedSample: start, pastEndSample: start + text.count * frame,
      playbackSpeaker: speaker, timedWords: words)
  }

  private func identity(_ text: String) -> String { text }
}
