import CoreMedia
import Testing

@testable import Core

struct MeetingAudioBufferTests {
  @Test func extremeResumeOffsetsKeepTimelineArithmeticRepresentable() {
    let negative = MeetingAudioCapture(startingAtSample: .min)
    #expect(negative.endSample == 0)

    var upper = MeetingAudioBuffer(startingAtSample: .max)
    append([0.25], from: .call, to: &upper, at: 10_000)
    let snapshot = upper.snapshot(finishing: true)
    #expect(snapshot.elapsedSample(atEncoderFrame: .max) == .max)
    #expect(upper.endSample == .max)
    upper.consume(snapshot.frameCount)
    #expect(upper.endSample == .max)
  }

  @Test func keepsOverlappingSourcesSeparateOnTheSameTimeline() {
    var buffer = MeetingAudioBuffer()
    let origin: Int64 = 10_000
    append([0.25, 0.5], from: .call, to: &buffer, at: origin + 1)
    let beforeMicrophone = buffer.snapshot(finishing: true)
    append([0.75, 0.75], from: .microphone, to: &buffer, at: origin)
    let initialPadding = MeetingAudioBuffer.sampleRate / 4
    let snapshot = buffer.snapshot(finishing: true)
    #expect(snapshot.frameCount == beforeMicrophone.frameCount)
    #expect(snapshot.revision != beforeMicrophone.revision)
    #expect(snapshot.tracks[.call]?.suffix(3).elementsEqual([0, 0.25, 0.5]) == true)
    #expect(snapshot.tracks[.microphone]?.suffix(3).elementsEqual([0.75, 0.75, 0]) == true)
    #expect(buffer.snapshot(finishing: false).frameCount == 2)

    buffer.consume(initialPadding + 1)
    append([0.75, 0.75, 0.25], from: .microphone, to: &buffer, at: origin + 1)
    let tail = buffer.snapshot(finishing: true)
    #expect(tail.tracks[.call] == [0.5, 0])
    #expect(tail.tracks[.microphone] == [0.75, 0.25])
  }

  @Test func leavesSilenceAcrossGapsAndReportsWhenTheBufferIsFull() {
    var buffer = MeetingAudioBuffer()
    append([0.25], from: .call, to: &buffer, at: 10_000)
    append([0.5], from: .call, to: &buffer, at: 10_003)
    let snapshot = buffer.snapshot(finishing: true)
    #expect(snapshot.tracks[.call]?.suffix(4).elementsEqual([0.25, 0, 0, 0.5]) == true)
    #expect(snapshot.tracks[.microphone] == nil)

    append([0.5], from: .call, to: &buffer, at: 10_000 + Int64(MeetingAudioBuffer.maximumFrames))
    #expect(buffer.exceededCapacity)
    #expect(buffer.snapshot(finishing: true).tracks == snapshot.tracks)
  }

  @Test func keepsElapsedTimeAcrossCommitsAndResumedCapture() {
    let rate = MeetingAudioBuffer.sampleRate
    var buffer = MeetingAudioBuffer()
    append(Array(repeating: 0.25, count: 2 * rate), from: .call, to: &buffer, at: 100_000)
    #expect(buffer.snapshot(finishing: false).elapsedSample(atEncoderFrame: 0) == 0)
    #expect(buffer.endSample == 2 * rate)

    buffer.consume(rate + rate / 4)
    #expect(buffer.snapshot(finishing: false).elapsedSample(atEncoderFrame: 0) == rate)
    #expect(buffer.endSample == 2 * rate)

    var resumed = MeetingAudioBuffer(startingAtSample: buffer.endSample)
    #expect(resumed.endSample == 2 * rate)
    append(Array(repeating: 0.25, count: rate), from: .microphone, to: &resumed, at: 900_000)
    let window = resumed.snapshot(finishing: true)
    #expect(window.elapsedSample(atEncoderFrame: 0) == 2 * rate)
    #expect(window.elapsedSample(atEncoderFrame: 5) == 2 * rate - rate / 4 + 5 * ParakeetConstants.samplesPerEncoderFrame)
    #expect(resumed.endSample == 3 * rate)
  }

  private func append(
    _ samples: [Float], from source: MeetingAudioSource, to buffer: inout MeetingAudioBuffer, at frame: Int64
  ) {
    samples.withUnsafeBufferPointer {
      buffer.append($0, from: source, at: CMTime(value: frame, timescale: Int32(MeetingAudioBuffer.sampleRate)))
    }
  }
}
