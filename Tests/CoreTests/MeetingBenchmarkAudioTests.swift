import Testing

@testable import Core

struct MeetingBenchmarkAudioTests {
  @Test func buildsAlignedPlaybackAndMicrophoneWithDistinctSpeechIntervals() throws {
    let rate = ParakeetConstants.sampleRate
    let fixture = try MeetingBenchmarkAudio.makeFixture(
      playback: [Float](repeating: 0.25, count: 4 * rate),
      overlappingSpeech: [Float](repeating: 0.3, count: rate),
      isolatedSpeech: [Float](repeating: -0.2, count: rate))

    #expect((8 * rate...10 * rate).contains(fixture.playback.count))
    #expect(fixture.delaySamples == 1_024)
    #expect(fixture.nearSpeech.count == fixture.playback.count)
    let echo = Array(repeating: Float.zero, count: fixture.delaySamples)
      + fixture.playback.dropLast(fixture.delaySamples).map { $0 * MeetingBenchmarkAudio.echoGain }
    let tracks = zip(echo, fixture.nearSpeech)
    #expect(tracks.contains { $0.0 != 0 && $0.1 == 0 })
    #expect(tracks.contains { $0.0 != 0 && $0.1 != 0 })
    #expect(tracks.contains { $0.0 == 0 && $0.1 != 0 })
    #expect(fixture.microphone == tracks.map { $0.0 + $0.1 })
  }
}
