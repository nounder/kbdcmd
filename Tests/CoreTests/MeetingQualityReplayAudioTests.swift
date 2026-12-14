import AVFoundation
import Foundation
import Testing

@testable import Core

struct MeetingQualityReplayAudioTests {
  @Test func feedsAlignedTracksWithGapPauseAndStop() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let frames = 35_200
    let playback = try writeTrack("playback", in: directory, frames: frames, sample: 0.25)
    let microphone = try writeTrack("microphone", in: directory, frames: frames, sample: 0.5)
    let audio = try MeetingQualityReplayAudio(playback: playback, microphone: microphone, pauses: [1],
      gaps: [.init(source: "microphone", start: 0.2, end: 0.4)])

    var previews: [Int] = []
    var drains: [Int] = []
    var finalDrains: [Int] = []
    var pauseCount = 0
    let result = try await audio.run { window, finishing, final in
      if finishing { drains.append(window.endSample) }
      else { previews.append(window.endSample) }
      if final { finalDrains.append(window.endSample) }
      if !finishing, window.endSample == 8_000 {
        let local = try #require(window.tracks[.microphone])
        let remote = try #require(window.tracks[.call])
        // The initial 250 ms alignment padding precedes file time zero.
        let missing = 7_200..<10_400
        #expect(local[missing].allSatisfy { $0 == 0 })
        #expect(remote[missing].allSatisfy { $0 == 0.25 })
        #expect(local[missing.upperBound] == 0.5)
      }
      return MeetingTranscriptUpdate(lines: [], consumedFrames: finishing ? window.frameCount : 0)
    } onPause: {
      pauseCount += 1
    }

    #expect(previews == [8_000, 24_000])
    #expect(drains == [16_000, frames])
    #expect(finalDrains == [frames])
    #expect(pauseCount == 1)
    #expect(result.commitSeconds == [1, 2.2])
    #expect(result.durationSeconds == 2.2)
    #expect(result.coverage["call"]?.receivedSamples == frames)
    #expect(result.coverage["microphone"]?.receivedSamples == frames - 3_200)
    #expect(result.coverage["microphone"]?.missingSamples == 3_200)
  }

  @Test func leadingGapKeepsTheFileClockAndOnlyReportsCommittedTurns() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let microphone = try writeTrack("mic", in: directory, frames: 22_400, sample: 1)
    let audio = try MeetingQualityReplayAudio(playback: nil, microphone: microphone, pauses: [],
      gaps: [.init(source: "microphone", start: 0, end: 0.3)])

    let result = try await audio.run { window, finishing, _ in
      #expect(window.captureStartSample == 4_800)
      #expect(window.tracks[.call] == nil)
      let line = MeetingTranscriptLine(source: .microphone, text: finishing ? "Final" : "Preview",
        encoderFrame: 5, lastEncoderFrame: 6)
      return MeetingTranscriptUpdate(
        lines: [line.timed(in: window)], consumedFrames: finishing ? window.frameCount : 0)
    } onPause: {
      Issue.record("Replay paused without a scheduled pause.")
    }
    let turn = try #require(result.turns.first)
    #expect(result.turns.count == 1)
    #expect(turn.text == "Final")
    #expect(turn.speaker == "You")
    #expect(turn.start == 0.45)
    #expect(turn.end == 0.61)
    #expect(result.previewPasses == 1)
    #expect(result.firstTextSeconds == 1.05)
    #expect(result.coverage["microphone"]?.clippedSamples == 17_600)
    #expect(result.coverage["microphone"]?.rmsDBFS == 0)
  }

  @Test func resolvesSpeakerRevisionsOnStopWithNoLastAudioWindow() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let playback = try writeTrack("playback", in: directory, frames: 22_400, sample: 0.25)
    let audio = try MeetingQualityReplayAudio(playback: playback, microphone: nil, pauses: [1],
      gaps: [.init(source: "call", start: 1, end: 1.4)])
    let chunkID = UUID()
    var pending: MeetingTranscriptLine?

    let result = try await audio.run { window, finishing, _ in
      guard finishing else { return MeetingTranscriptUpdate(lines: [], consumedFrames: 0) }
      var line = MeetingTranscriptLine(
        source: .call, text: "Hello", encoderFrame: 5, lastEncoderFrame: 5,
        words: [.init(text: "Hello", frame: 5, lastFrame: 5)])
      line.chunkID = chunkID
      let timed = line.timed(in: window)
      pending = timed
      return MeetingTranscriptUpdate(lines: [timed], consumedFrames: window.frameCount)
    } onPause: {
    } onStop: {
      var line = try #require(pending)
      line.playbackSpeaker = 0
      return [.init(chunkID: chunkID, lines: [line])]
    }

    #expect(result.commitSeconds == [1])
    #expect(result.turns.map(\.speaker) == ["Speaker 1"])
    #expect(result.turns.first?.words.count == 1)
    #expect(result.speakerCoverage.remoteWords == 1)
    #expect(result.speakerCoverage.labeledWordsAtCommit == 0)
    #expect(result.speakerCoverage.labeledWordsAtStop == 1)
    #expect(result.speakerCoverage.revisions == 1)
  }

  @Test func rejectsUnalignedInputsAndOverlappingGaps() async throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let playback = try writeTrack("playback", in: directory, frames: 16_000, sample: 0)
    let microphone = try writeTrack("microphone", in: directory, frames: 15_000, sample: 0)
    #expect(throws: DictationError.self) {
      try MeetingQualityReplayAudio(playback: playback, microphone: microphone, pauses: [], gaps: [])
    }
    #expect(throws: DictationError.self) {
      try MeetingQualityReplayAudio(playback: playback, microphone: nil, pauses: [], gaps: [
        .init(source: "call", start: 0.2, end: 0.4),
        .init(source: "call", start: 0.3, end: 0.5),
      ])
    }
  }

  private func makeDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
  }

  private func writeTrack(_ name: String, in directory: URL, frames: Int, sample: Float) throws -> URL {
    let url = directory.appendingPathComponent("\(name).wav")
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
    pcm.frameLength = pcm.frameCapacity
    let samples = try #require(pcm.floatChannelData?[0])
    samples.initialize(repeating: sample, count: frames)
    let file = try AVAudioFile(forWriting: url, settings: format.settings,
      commonFormat: .pcmFormatFloat32, interleaved: false)
    try file.write(from: pcm)
    file.close()
    return url
  }
}
