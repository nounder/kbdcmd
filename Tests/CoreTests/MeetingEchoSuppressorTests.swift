import CoreMedia
import Foundation
import Testing

@testable import Core

struct MeetingEchoSuppressorTests {
  @Test func reducesTwoDelayedCopiesAndPreservesConcurrentMicrophoneSpeech() {
    let rate = ParakeetConstants.sampleRate
    let playback = signal(count: rate, seed: 1)
    let local = signal(count: rate, seed: 2)
    let split = rate / 2
    let delayedEcho = 957
    let reflection = 1_093
    let microphone = playback.indices.map { index in
      let direct = index >= delayedEcho ? playback[index - delayedEcho] * 0.4 : 0
      let reflected = index >= reflection ? playback[index - reflection] * 0.08 : 0
      return direct + reflected + (index >= split ? local[index] * 0.6 : 0)
    }

    let cleaned = MeetingEchoSuppressor.suppress(microphone[...], playback: playback, history: [])
    #expect(energy(cleaned[..<(split - rate / 10)]) < energy(microphone[..<(split - rate / 10)]) * 0.03)
    let localCorrelation = zip(cleaned[split...], local[split...]).reduce(Float(0)) {
      $0 + $1.0 * $1.1
    } / energy(local[split...])
    #expect(localCorrelation > 0.55)
    let residualWhileSpeaking = (split..<rate).map { cleaned[$0] - local[$0] * 0.6 }
    let originalWhileSpeaking = (split..<rate).map { microphone[$0] - local[$0] * 0.6 }
    #expect(energy(residualWhileSpeaking[...]) < energy(originalWhileSpeaking[...]) * 0.1)
  }

  @Test func leavesUnrelatedAudioUnchanged() {
    let rate = ParakeetConstants.sampleRate
    let playback = signal(count: rate, seed: 10)
    let microphone = signal(count: rate, seed: 20)
    let cleaned = MeetingEchoSuppressor.suppress(microphone[...], playback: playback, history: [])
    #expect(cleaned == microphone)
  }

  @Test func suppressesRoomReflectionsWhileKeepingOverlappingSpeech() {
    let rate = ParakeetConstants.sampleRate
    let count = 6 * rate
    let noise = signal(count: count, seed: 47)
    var lowpass: Float = 0
    let playback = noise.enumerated().map { index, sample in
      lowpass = 0.7 * lowpass + 0.3 * sample
      let time = Float(index) / Float(rate)
      return index < rate / 3 ? 0 : lowpass * (0.25 + 0.6 * abs(sin(9 * time)))
    }
    let speaker = playback.map { tanh($0 * 1.6) }
    let reflections: [(Int, Float)] = [
      (749, 0.22), (750, 0.13), (751, 0.08), (759, -0.07), (813, 0.12),
      (864, -0.09), (970, 0.07), (1_102, 0.06), (1_436, 0.03), (1_930, 0.03),
    ]
    let localStart = 4 * rate
    let openingEnd = rate / 4
    let local = (0..<count).map { index -> Float in
      guard index < openingEnd || index >= localStart else { return 0 }
      let time = Float(index < openingEnd ? index : index - localStart) / Float(rate)
      let phase = time * 1200 + time * time * 90
      let envelope = abs(sin(13 * time)) * 0.28
      return (sin(phase) + 0.35 * sin(2 * phase)) * envelope
    }
    let microphone = playback.indices.map { index in
      reflections.reduce(local[index]) { sum, path in
        let (delay, gain) = path
        return index >= delay ? sum + speaker[index - delay] * gain : sum
      }
    }

    let cleaned = MeetingEchoSuppressor.suppress(microphone[...], playback: playback, history: [])
    #expect(cleaned[..<openingEnd] == microphone[..<openingEnd])
    let early = rate / 2..<3 * rate
    #expect(energy(cleaned[early]) < energy(microphone[early]) * 0.03)
    let actualLocal = zip(cleaned[localStart...], local[localStart...]).reduce(Float(0)) {
      $0 + $1.0 * $1.1
    } / energy(local[localStart...])
    #expect(actualLocal > 0.55)
  }

  @Test func usesPlaybackFromBeforeACommitToRemoveEchoAfterIt() throws {
    let rate = ParakeetConstants.sampleRate
    let playback = signal(count: rate, seed: 30)
    let delay = 1_380
    var buffer = MeetingAudioBuffer()
    playback.withUnsafeBufferPointer {
      buffer.append($0, from: .call, at: CMTime(value: 10_000, timescale: Int32(rate)))
    }
    buffer.consume(rate + rate / 4)

    let microphone = playback.suffix(delay).map { $0 * 0.25 } + [Float](repeating: 0, count: rate / 5)
    microphone.withUnsafeBufferPointer {
      buffer.append($0, from: .microphone, at: CMTime(value: Int64(10_000 + rate), timescale: Int32(rate)))
    }
    let window = buffer.snapshot(finishing: true)
    let captured = try #require(window.tracks[.microphone])
    let call = try #require(window.tracks[.call])
    let cleaned = MeetingEchoSuppressor.suppress(captured[...], playback: call, history: window.playbackHistory)
    #expect(energy(cleaned[...]) < 0.001)
  }

  private func signal(count: Int, seed: UInt32) -> [Float] {
    var state = seed
    return (0..<count).map { _ in
      state = 1_664_525 &* state &+ 1_013_904_223
      return Float(state >> 8) / Float(1 << 23) - 1
    }
  }

  private func energy(_ samples: ArraySlice<Float>) -> Float {
    samples.reduce(0) { $0 + $1 * $1 }
  }
}
