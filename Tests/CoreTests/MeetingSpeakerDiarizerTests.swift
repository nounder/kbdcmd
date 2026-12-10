import Testing

@testable import Core

struct MeetingSpeakerDiarizerTests {
  @Test func requiresFinalizedFramesAndSufficientSingleSpeakerCoverage() {
    var timeline = MeetingSpeakerTimeline()
    let frame = MeetingSpeakerTimeline.frameSamples
    timeline.append(active: [0])
    #expect(timeline.speaker(in: 0, through: frame) == 0)
    #expect(timeline.speaker(in: frame / 4, through: frame + 1) == nil)

    timeline.append(active: [])
    #expect(timeline.speaker(in: 0, through: frame + frame / 2) == 0)
    #expect(timeline.speaker(in: 0, through: 2 * frame) == nil)
    #expect(timeline.speaker(in: frame, through: 2 * frame) == nil)
  }

  @Test func avoidsAttributionAcrossOverlapAndSpeakerChanges() {
    var timeline = MeetingSpeakerTimeline()
    let frame = MeetingSpeakerTimeline.frameSamples
    timeline.append(active: [0])
    timeline.append(active: [1])
    timeline.append(active: [1, 2])
    timeline.append(active: [1])
    #expect(timeline.speaker(in: frame / 2, through: frame + frame / 2) == nil)
    #expect(timeline.speaker(in: frame, through: 2 * frame) == 1)
    #expect(timeline.speaker(in: frame, through: 2 * frame + 1) == nil)
    #expect(timeline.speaker(in: 3 * frame, through: 4 * frame) == 1)
  }

  @Test func forgetsOldFramesWithoutChangingRecentOffsets() {
    var timeline = MeetingSpeakerTimeline()
    let frame = MeetingSpeakerTimeline.frameSamples
    for _ in 0..<650 {
      timeline.append(active: [2])
    }
    #expect(timeline.producedThroughSample == 650 * frame)
    #expect(timeline.speaker(in: 0, through: frame) == nil)
    #expect(timeline.speaker(in: 649 * frame, through: 650 * frame) == 2)
  }
}
