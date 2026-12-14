import Foundation
import Testing

@testable import Core

struct MeetingReplayScoringTests {
  @Test func scoresTheCaptureSourcesWithoutSwappingTheirLabels() throws {
    let utterance = "We finished the review."
    let result = try score(
      reference: [segment("call", utterance, 1, 3)],
      hypothesis: [segment("microphone", utterance, 1, 3)],
      duration: 30)
    let call = try #require(result.bySource["call"])
    let microphone = try #require(result.bySource["microphone"])

    #expect(call.referenceWords == 4)
    #expect(call.deletions == 4)
    #expect(call.wordErrorRate == 1)
    #expect(microphone.insertions == 4)
    #expect(microphone.wordErrorRate == nil)
    #expect(result.falseYouWords == 4)
    #expect(result.falseYouWordsPerMinute == 8)
  }

  @Test func keepsPolishDiacriticsAndNormalizesCanonicalFormsAndApostrophes() throws {
    let result = try score(
      reference: [segment("call", "Żółć, zażółć! I’ll go.", 1, 5)],
      hypothesis: [segment("call", "Z\u{0307}ÓŁĆ zazolc I'll go.", 1, 5)])
    let call = try #require(result.bySource["call"])

    #expect(call.referenceWords == 4)
    #expect(call.hypothesisWords == 4)
    #expect(call.substitutions == 1)
    #expect(call.correctWords == 3)
    #expect(call.wordErrorRate == 0.25)
    #expect(call.recall == 0.75)
  }

  @Test func attributesCorrectWordCountsToSpanningAndOverlappingReferenceSegments() throws {
    let result = try score(reference: [
      segment("call", "Our next topic is the launch.", 5, 9),
      segment("microphone", "Yes exactly.", 7, 8),
      segment("microphone", "We can start tomorrow.", 8, 10),
      segment("microphone", "Good morning.", 10, 11),
    ], hypothesis: [
      segment("microphone", "Yes.", 7, 8),
      segment("microphone", "We can start tomorrow.", 8, 10),
      segment("microphone", "Good morning.", 10, 11),
      segment("call", "Our next subject is the launch.", 5, 9),
    ], commits: [8, 12])
    let microphone = try #require(result.bySource["microphone"])

    #expect(microphone.correctWords == 7)
    #expect(microphone.deletions == 1)
    #expect(result.boundaryReferenceWords.referenceWords == 6)
    #expect(result.boundaryReferenceWords.correctWords == 5)
    #expect(result.overlappingMicrophoneWords.referenceWords == 6)
    #expect(result.overlappingMicrophoneWords.correctWords == 5)
    #expect(result.shortOverlappingMicrophoneWords.referenceWords == 2)
    #expect(result.shortOverlappingMicrophoneWords.correctWords == 1)
    #expect(result.shortOverlappingMicrophoneWords.recall == 0.5)
    #expect(result.falseYouWords == nil)
    #expect(result.falseYouWordsPerMinute == nil)
  }

  @Test func treatsTouchingIntervalsAsSeparateAndReportsUnscoredSlices() throws {
    let result = try score(
      reference: [segment("call", "Stop.", 4, 5), segment("microphone", "Go.", 5, 6)],
      hypothesis: [segment("microphone", "Go now.", 5, 6)],
      commits: [5, 6])
    let microphone = try #require(result.bySource["microphone"])

    #expect(microphone.insertions == 1)
    #expect(microphone.correctWords == 1)
    #expect(result.overlappingMicrophoneWords.referenceWords == 0)
    #expect(result.overlappingMicrophoneWords.recall == nil)
    #expect(result.boundaryReferenceWords.recall == nil)
  }

  @Test func excludesARepeatedWordFarFromTheOverlapAndCommit() throws {
    let remote = segment("call", "Can you see it?", 1, 4)
    let result = try score(
      reference: [remote, segment("microphone", "Yes.", 2, 3)],
      hypothesis: [remote, segment("microphone", "Yes.", 8, 9)],
      commits: [2.5])
    let microphone = try #require(result.bySource["microphone"])

    #expect(microphone.wordErrorRate == 0)
    #expect(microphone.correctWords == 1)
    #expect(result.overlappingMicrophoneWords.referenceWords == 1)
    #expect(result.overlappingMicrophoneWords.correctWords == 0)
    #expect(result.shortOverlappingMicrophoneWords.correctWords == 0)
    #expect(result.boundaryReferenceWords.correctWords == 4)
  }

  @Test func prefersTheTimeCompatibleRepeatAtEqualEditCost() throws {
    let remote = segment("call", "Can you see it?", 1, 4)
    let result = try score(
      reference: [remote, segment("microphone", "Yes.", 2, 3), segment("microphone", "Yes.", 8, 9)],
      hypothesis: [remote, segment("microphone", "Yes.", 3.5, 3.7)])
    let microphone = try #require(result.bySource["microphone"])

    #expect(microphone.deletions == 1)
    #expect(microphone.wordErrorRate == 0.5)
    #expect(result.shortOverlappingMicrophoneWords.referenceWords == 1)
    #expect(result.shortOverlappingMicrophoneWords.correctWords == 1)
  }

  @Test func boundsTheWorkOfExactWordErrorScoring() throws {
    let longTrack = segment("call", String(repeating: "alpha ", count: 10_001), 0, 10)
    #expect(throws: (any Error).self) {
      _ = try score(reference: [longTrack], hypothesis: [longTrack])
    }
  }

  @Test func rejectsInvalidSourcesAndTimes() throws {
    #expect(throws: (any Error).self) {
      _ = try score(reference: [segment("speaker", "Start.", 0, 1)], hypothesis: [])
    }
    #expect(throws: (any Error).self) {
      _ = try score(reference: [segment("call", "Stop.", 2, 1)], hypothesis: [])
    }
    #expect(throws: (any Error).self) {
      _ = try score(reference: [], hypothesis: [], commits: [.infinity])
    }
  }

  private func segment(_ source: String, _ text: String, _ start: Double, _ end: Double)
    -> MeetingReplayScoring.Segment
  {
    .init(source: source, start: start, end: end, text: text)
  }

  private func score(
    reference: [MeetingReplayScoring.Segment], hypothesis: [MeetingReplayScoring.Segment],
    duration: Double = 12, commits: [Double] = []
  ) throws -> MeetingReplayScoring.Score {
    try MeetingReplayScoring.score(
      reference: reference, hypothesis: hypothesis, durationSeconds: duration, commitSeconds: commits)
  }
}
