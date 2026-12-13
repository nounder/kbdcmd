import Foundation
import CoreML
import Testing

@testable import Core

struct MeetingSpeakerDiarizerTests {
  @Test func aReusedLocalSlotDoesNotOverrideANewVoice() {
    let variance = [Float](repeating: 1, count: 128)
    var labels = MeetingVoiceTracker(variance: variance)
    let frames = Array(0..<CommunitySpeakerModels.frames)
    func observe(_ vector: [Float], at start: Int) {
      let voice = CommunitySpeakerModels.Voice(mask: 1, frames: frames, vector: vector, rho: variance)
      labels.observe(.init(activity: frames.map { _ in 1 }, voices: [voice]), startingAt: start)
    }

    observe([1, 0], at: 0)
    observe([0, 1], at: 32_000)
    guard case .speaker(let speaker) = labels.activity(at: 180_000) else {
      Issue.record("Expected a second speaker after the voice changed")
      return
    }
    #expect(speaker == 1)
  }

  @Test(arguments: [false, true])
  func aVoiceCanChangeLocalSlotsUnlessTheyOverlap(_ overlap: Bool) {
    let variance = [Float](repeating: 1, count: 128)
    var labels = MeetingVoiceTracker(variance: variance)
    var activity = [UInt8](repeating: 0, count: CommunitySpeakerModels.frames)
    func speech(_ frames: Range<Int>, mask: UInt8) -> CommunitySpeakerModels.Voice {
      for i in frames { activity[i] = mask }
      return .init(mask: mask, frames: Array(frames), vector: [1], rho: variance)
    }
    let first = speech(0..<130, mask: 1)
    labels.observe(.init(activity: activity, voices: [first]), startingAt: 0)
    let second = speech(140..<280, mask: 2)
    if overlap {
      for i in 130..<140 { activity[i] = 3 }
    }
    labels.observe(.init(activity: activity, voices: [first, second]), startingAt: 0)
    guard case .speaker(let a) = labels.activity(at: 16_000),
      case .speaker(let b) = labels.activity(at: 48_000)
    else {
      Issue.record("Both utterances should have a speaker")
      return
    }
    #expect((a != b) == overlap)
  }

  @Test func oneVoiceFirstHeardTwiceInTheSameWindowKeepsOneNumber() {
    // Two short utterances become long enough to identify in the same update.
    // The local slots then swap when another voice joins.
    let variance = [Float](repeating: 1, count: 128)
    var labels = MeetingVoiceTracker(variance: variance)
    let first = 60..<122, second = 171..<233, reply = 245..<316
    func observe(_ stretches: [(Range<Int>, UInt8, Float)]) {
      var activity = [UInt8](repeating: 0, count: CommunitySpeakerModels.frames)
      let voices = stretches.map { frames, mask, sign in
        for i in frames { activity[i] = mask }
        return CommunitySpeakerModels.Voice(mask: mask, frames: Array(frames), vector: [sign],
          rho: [Float](repeating: sign, count: variance.count))
      }
      labels.observe(.init(activity: activity, voices: voices), startingAt: 0)
    }
    func speaker(at second: Int) -> Int? {
      if case .speaker(let id) = labels.activity(at: second * 16_000) { return id }
      return nil
    }
    observe([(first, 1, 1), (second, 1, 1)])
    #expect(speaker(at: 2) == 0)
    #expect(speaker(at: 3) == 0)
    observe([(first, 2, 1), (second, 2, 1), (reply, 1, -1)])
    #expect(speaker(at: 2) == 0)
    #expect(speaker(at: 3) == 0)
    #expect(speaker(at: 5) == 1)
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["KBDCMD_SPEAKER_FIXTURES"] != nil))
  func lastPartialFrameCannotExceedTheRecordingClock() async throws {
    let url = try #require(try await MeetingOptionalModel.speakerDiarization.cachedURL())
    let configuration = MLModelConfiguration()
    configuration.computeUnits = .cpuOnly
    let models = try await CommunitySpeakerModels(directory: url, configuration: configuration)
    let labels = MeetingSpeakerDiarizer(model: models)
    try labels.append([0], at: .max - 1)
    try labels.finish()
    #expect(labels.producedThroughSample == .max)
    #expect(labels.speaker(at: .max - 1, through: .min) == nil)
    #expect(labels.speaker(at: .max - 1, through: .max) == nil)
  }

  @Test func trailingQuietInAWordTimestampDoesNotHideTheOnlyVoice() {
    let frame = MeetingSpeakerTimeline.frameSamples
    var timeline = MeetingSpeakerTimeline()
    for _ in 0..<12 { timeline.append(.speaker(1)) }
    for _ in 0..<20 { timeline.append(.silence) }
    #expect(timeline.speaker(in: 0, through: 32 * frame) == 1)
    #expect(timeline.speaker(in: 20 * frame, through: 32 * frame) == nil)

    timeline.append(.speaker(2))
    #expect(timeline.speaker(in: 0, through: 33 * frame) == nil)
    #expect(timeline.speaker(in: 12 * frame, through: 28 * frame) == nil)
    timeline.append(.ambiguous)
    #expect(timeline.speaker(in: 31 * frame, through: 33 * frame) == nil)
  }

  @Test func finalWordWithASeveralSecondPauseKeepsTheVoiceAtItsOnset() {
    let frame = MeetingSpeakerTimeline.frameSamples
    var timeline = MeetingSpeakerTimeline()
    for _ in 0..<50 { timeline.append(.speaker(2)) }
    for _ in 0..<300 { timeline.append(.silence) }
    // The recognizer placed the end of “meeting” at the end of the pause.
    #expect(timeline.speaker(in: 35 * frame, through: 350 * frame) == 2)
    // Ultra's final “this” started 50 ms before the voice fell silent.
    #expect(timeline.speaker(in: 47 * frame + frame / 2, through: 350 * frame) == 2)
    #expect(timeline.speaker(in: 49 * frame, through: 350 * frame) == nil)
    #expect(timeline.speaker(in: 50 * frame, through: 350 * frame) == nil)
    timeline.append(.speaker(1))
    #expect(timeline.speaker(in: 35 * frame, through: 351 * frame) == nil)
  }

  @Test func aWordThatStartsEarlyStillBelongsToTheVoiceAtItsEnd() {
    // Parakeet marked “Please” from 16.95 to 17.51, with speech starting at 17.38.
    let frame = MeetingSpeakerTimeline.frameSamples
    for interruption in [MeetingSpeakerTimeline.Activity.silence, .speaker(1), .ambiguous] {
      var timeline = MeetingSpeakerTimeline()
      for _ in 0..<12 { timeline.append(.silence) }
      timeline.append(interruption)
      for _ in 0..<9 { timeline.append(.silence) }
      for _ in 0..<20 { timeline.append(.speaker(0)) }
      let firstWord = timeline.speaker(in: frame / 2, through: 28 * frame + frame / 2)
      #expect(firstWord == (interruption == .silence ? 0 : nil))
    }
  }

  @Test(arguments: [12, 20, 26])
  func firstWordMayLeadTheVoiceButCannotReachAcrossAnInterruption(quietFrames: Int) {
    let frame = MeetingSpeakerTimeline.frameSamples
    for interruption in [MeetingSpeakerTimeline.Activity.silence, .speaker(1), .ambiguous] {
      var timeline = MeetingSpeakerTimeline()
      for i in 0..<(4 + quietFrames) { timeline.append(i == 12 ? interruption : .silence) }
      for _ in 0..<10 { timeline.append(.speaker(0)) }
      let firstWord = timeline.speaker(in: 0, through: 4 * frame)
      #expect(firstWord == (interruption == .silence && quietFrames <= 20 ? 0 : nil))
    }
  }

  @Test func requiresFinalizedFramesAndSufficientSingleSpeakerCoverage() {
    var timeline = MeetingSpeakerTimeline()
    let frame = MeetingSpeakerTimeline.frameSamples
    timeline.append(.speaker(0))
    #expect(timeline.speaker(in: 0, through: frame) == 0)
    #expect(timeline.speaker(in: frame / 4, through: frame + 1) == nil)

    timeline.append(.silence)
    #expect(timeline.speaker(in: 0, through: frame + frame / 2) == 0)
    #expect(timeline.speaker(in: 0, through: 2 * frame) == nil)
    #expect(timeline.speaker(in: frame, through: 2 * frame) == nil)
  }

  @Test func avoidsAttributionAcrossOverlapAndSpeakerChanges() {
    var timeline = MeetingSpeakerTimeline()
    let frame = MeetingSpeakerTimeline.frameSamples
    timeline.append(.speaker(0))
    timeline.append(.speaker(1))
    timeline.append(.ambiguous)
    timeline.append(.speaker(1))
    #expect(timeline.speaker(in: frame / 2, through: frame + frame / 2) == nil)
    #expect(timeline.speaker(in: frame, through: 2 * frame) == 1)
    #expect(timeline.speaker(in: frame, through: 2 * frame + 1) == nil)
    #expect(timeline.speaker(in: 3 * frame, through: 4 * frame) == 1)
  }

  @Test func forgetsOldFramesWithoutChangingRecentOffsets() {
    var timeline = MeetingSpeakerTimeline()
    let frame = MeetingSpeakerTimeline.frameSamples
    for _ in 0..<3050 {
      timeline.append(.speaker(2))
    }
    #expect(timeline.producedThroughSample == 3050 * frame)
    #expect(timeline.speaker(in: 0, through: frame) == nil)
    #expect(timeline.speaker(in: 3049 * frame, through: 3050 * frame) == 2)
  }
}
