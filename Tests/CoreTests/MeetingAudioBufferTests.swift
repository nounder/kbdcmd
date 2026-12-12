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
    #expect(snapshot.coverage.isEmpty)

    append([0.5], from: .call, to: &buffer, at: 10_000 + Int64(MeetingAudioBuffer.maximumFrames))
    #expect(buffer.exceededCapacity)
    #expect(buffer.snapshot(finishing: true).tracks == snapshot.tracks)
  }

  @Test func aFullStartupBufferRetainsItsFirstAudioForDraining() {
    let start: Int64 = 100_000
    let padding = MeetingAudioBuffer.sampleRate / 4
    let bufferedFrames = MeetingAudioBuffer.maximumFrames - padding
    var buffer = MeetingAudioBuffer()
    var playback = Array(repeating: Float(0.25), count: bufferedFrames)
    playback[0] = 0.75
    append(playback, from: .call, to: &buffer, at: start)
    append(Array(repeating: 0.5, count: bufferedFrames), from: .microphone, to: &buffer, at: start)
    append([1], from: .call, to: &buffer, at: start + Int64(bufferedFrames))

    #expect(buffer.exceededCapacity)
    #expect(buffer.endSample == bufferedFrames)
    let first = buffer.snapshot(finishing: true)
    #expect(first.tracks[.call]?[padding] == 0.75)
    #expect(first.tracks[.microphone]?[padding] == 0.5)
    buffer.consume(first.frameCount)

    let rest = buffer.snapshot(finishing: true)
    #expect(first.frameCount + rest.frameCount - padding == bufferedFrames)
    #expect(rest.tracks[.call]?.last == 0.25)
    #expect(rest.tracks[.microphone]?.last == 0.5)
    buffer.consume(rest.frameCount)
    #expect(buffer.snapshot(finishing: true).frameCount == 0)
  }

  @Test func measuresInteriorCaptureGapsUsingPacketTimestamps() {
    var buffer = MeetingAudioBuffer(measuresCoverage: true)
    append(Array(repeating: 0.1, count: 160), from: .call, to: &buffer, at: 10_000)
    append(Array(repeating: 0.1, count: 80), from: .call, to: &buffer, at: 10_320)
    append(Array(repeating: 0.1, count: 40), from: .call, to: &buffer, at: 10_160)
    append(Array(repeating: 0, count: 100), from: .microphone, to: &buffer, at: 10_100)
    let first = buffer.snapshot(finishing: true)
    #expect(first.coverage[.call]?.packetCount == 3)
    #expect(first.coverage[.call]?.gapFrames == 120)
    #expect(first.coverage[.microphone]?.packetCount == 1)
    #expect(first.coverage[.microphone]?.gapFrames == 300)

    buffer.consume(first.frameCount)
    append(Array(repeating: 0.25, count: 160), from: .microphone, to: &buffer, at: 10_400)
    let second = buffer.snapshot(finishing: true)
    #expect(second.coverage[.call]?.packetCount == 0)
    #expect(second.coverage[.call]?.gapFrames == 160)
    #expect(second.coverage[.microphone]?.packetCount == 1)
    #expect(second.coverage[.microphone]?.gapFrames == 0)
  }

  @Test func reportsLateMicrophoneAndMissingTailWithoutCountingAlignmentPadding() {
    let rate = MeetingAudioBuffer.sampleRate
    var buffer = MeetingAudioBuffer(measuresCoverage: true)
    append(Array(repeating: 0.1, count: 2 * rate), from: .call, to: &buffer, at: 100_000)
    append(Array(repeating: 0, count: rate), from: .microphone, to: &buffer, at: 100_000 + Int64(rate / 2))

    let window = buffer.snapshot(finishing: true)

    #expect(window.coverage[.call]?.gapFrames == 0)
    #expect(window.coverage[.microphone]?.packetCount == 1)
    #expect(window.coverage[.microphone]?.gapFrames == rate)
    #expect(window.coverage[.microphone]?.missingRanges == [rate / 4..<3 * rate / 4, 7 * rate / 4..<9 * rate / 4])
  }

  @Test func aTrailingGapOnlyDisqualifiesThePrefixThatReachesIt() {
    let rate = MeetingAudioBuffer.sampleRate
    var buffer = MeetingAudioBuffer(measuresCoverage: true)
    append(Array(repeating: 0.1, count: 2 * rate), from: .call, to: &buffer, at: 100_000)
    append(Array(repeating: 0, count: 3 * rate / 2), from: .microphone, to: &buffer, at: 100_000)

    let live = buffer.snapshot(finishing: false)
    let finishing = buffer.snapshot(finishing: true)

    #expect(live.coverage[.microphone]?.gapFrames == rate / 4)
    #expect(finishing.coverage[.microphone]?.gapFrames == rate / 2)
    #expect(finishing.coverage[.microphone]?.gapFrames(through: 7 * rate / 4) == 0)
    #expect(finishing.coverage[.microphone]?.gapFrames(through: 2 * rate) == rate / 4)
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
