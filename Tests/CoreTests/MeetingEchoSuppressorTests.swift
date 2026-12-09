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

  @Test func suppressesQuietPlaybackEchoWhileTheLocalSpeakerIsLouder() {
    let rate = ParakeetConstants.sampleRate
    let count = 3 * rate
    let localStart = rate
    let echoEnd = 2 * rate
    let delay = 957
    let playback = signal(count: count, seed: 70)
    let localSpeech = signal(count: count, seed: 71)
    let local = playback.indices.map { $0 >= localStart ? localSpeech[$0] * 0.65 : 0 }
    let echo = playback.indices.map { index in
      index >= delay && index < echoEnd ? playback[index - delay] * 0.12 : 0
    }
    let microphone = zip(local, echo).map(+)

    let cleaned = MeetingEchoSuppressor.suppress(microphone[...], playback: playback, history: [])
    let overlap = localStart..<echoEnd
    let residual = overlap.map { cleaned[$0] - local[$0] }
    #expect(energy(residual[...]) < energy(echo[overlap]) * 0.1)
    let retainedSpeech = zip(cleaned[overlap], local[overlap]).reduce(Float(0)) {
      $0 + $1.0 * $1.1
    } / energy(local[overlap])
    #expect(retainedSpeech > 0.98)
    #expect(cleaned[echoEnd...] == local[echoEnd...])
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

  @Test(arguments: [340, 620, 910]) func suppressesEchoDelayedBeyondAQuarterSecond(milliseconds: Int) {
    let rate = ParakeetConstants.sampleRate
    let delay = milliseconds * rate / 1_000
    let playback = signal(count: 2 * rate, seed: 72)
    let microphone = playback.indices.map { $0 >= delay ? playback[$0 - delay] * 0.35 : 0 }

    let cleaned = MeetingEchoSuppressor.suppress(microphone[...], playback: playback, history: [])
    #expect(energy(cleaned[rate...]) < 0.05 * energy(microphone[rate...]))
  }

  @Test func suppressesEchoSpreadAcrossSeveralSimilarStrengthReflections() {
    let rate = ParakeetConstants.sampleRate
    let count = 6 * rate
    let playback = signal(count: count, seed: 73)
    let localInput = signal(count: count, seed: 74)
    let local = localInput.indices.map { $0 >= 4 * rate ? localInput[$0] * 0.35 : 0 }
    let paths: [(delay: Int, gain: Float)] = [(800, 0.22), (904, 0.21), (1_024, -0.19), (1_216, 0.18)]
    let microphone = playback.indices.map { index in
      paths.reduce(local[index]) { sum, path in
        index >= path.delay ? sum + playback[index - path.delay] * path.gain : sum
      }
    }

    let cleaned = MeetingEchoSuppressor.suppress(microphone[...], playback: playback, history: [])
    let remoteOnly = rate..<3 * rate
    #expect(energy(cleaned[remoteOnly]) < 0.25 * energy(microphone[remoteOnly]))
    let overlap = 4 * rate..<count
    let retained = zip(cleaned[overlap], local[overlap]).reduce(Float(0)) {
      $0 + $1.0 * $1.1
    } / energy(local[overlap])
    #expect(retained > 0.8, "Retained speech coefficient: \(retained)")
  }

  @Test func tracksDriftingReflectionsAndPreservesQuietLocalSpeech() {
    let rate = ParakeetConstants.sampleRate
    let count = 6 * rate
    let playback = signal(count: count, seed: 80)
    let overlap = 4 * rate..<4 * rate + rate / 4
    let local = playback.indices.map { index -> Float in
      guard overlap.contains(index) else { return 0 }
      let time = Float(index - overlap.lowerBound) / Float(rate)
      let phase = time * 1200 + time * time * 120
      return (sin(phase) + 0.35 * sin(2 * phase)) * 0.08 * sin(.pi * time * 4)
    }
    let paths: [(delay: Int, gain: Float)] = [(800, 0.22), (904, 0.21), (1_024, -0.19), (1_216, 0.18)]
    let microphone = playback.indices.map { index in
      let drift = index / (rate / 5)
      return paths.reduce(local[index]) { sum, path in
        let position = index - path.delay - drift
        return position >= 0 ? sum + playback[position] * path.gain : sum
      }
    }

    let cleaned = MeetingEchoSuppressor.suppress(microphone[...], playback: playback, history: [])
    let remoteOnly = rate..<3 * rate
    #expect(energy(cleaned[remoteOnly]) < 0.25 * energy(microphone[remoteOnly]))
    let retained = zip(cleaned[overlap], local[overlap]).reduce(Float(0)) {
      $0 + $1.0 * $1.1
    } / energy(local[overlap])
    #expect(retained > 0.75, "Retained speech coefficient: \(retained)")
  }

  @Test(arguments: [-0.34 as Float, 0.34]) func aDelayHintUsesLiveGainAndPreservesQuietLocalSpeech(gain: Float) {
    let rate = ParakeetConstants.sampleRate
    let delay = 1_021
    let playback = signal(count: 4 * rate, seed: 82)
    let speaking = 2 * rate..<3 * rate
    let localInput = signal(count: playback.count, seed: 83)
    let local = localInput.indices.map { $0 >= speaking.lowerBound ? localInput[$0] * 0.05 : 0 }
    // This echo stays near the calibrated lag while stronger reflections
    // vary between blocks and compete with it in the full delay search.
    let directEcho = playback.indices.map { index in
      let block = index / (rate / 5)
      let source = index - delay - 3 * (block % 9)
      return source >= 0 && index < 3 * rate ? gain * playback[source] : 0
    }
    let microphone = playback.indices.map { index in
      guard index < 3 * rate else { return local[index] }
      let block = index / (rate / 5)
      let firstReflection = index - 1_440 - 56 * block
      let secondReflection = index - 2_720 - 64 * block
      let first: Float = firstReflection >= 0 ? 0.43 * playback[firstReflection] : 0
      let second: Float = secondReflection >= 0 ? 0.31 * playback[secondReflection] : 0
      return directEcho[index] + first + second + local[index]
    }

    let automatic = MeetingEchoSuppressor.suppress(microphone[...], playback: playback, history: [])
    let calibrated = MeetingEchoSuppressor.suppress(microphone[...], playback: playback, history: [],
      preferredDelaySamples: delay)
    let retainedEcho = zip(calibrated[speaking], directEcho[speaking]).reduce(Float(0)) {
      $0 + $1.0 * $1.1
    } / energy(directEcho[speaking])
    #expect(abs(retainedEcho) < 0.1)
    #expect(energy(calibrated[speaking]) < 0.85 * energy(automatic[speaking]))
    let retainedSpeech = zip(calibrated[speaking], local[speaking]).reduce(Float(0)) {
      $0 + $1.0 * $1.1
    } / energy(local[speaking])
    #expect(retainedSpeech > 0.8)
    #expect(calibrated[speaking.upperBound...] == automatic[speaking.upperBound...])
  }

  @Test func staleInvalidAndInconclusiveDelayHintsKeepTheAutomaticResult() {
    let rate = ParakeetConstants.sampleRate
    let playback = signal(count: 2 * rate, seed: 84)
    let delay = 1_021
    let microphone = playback.indices.map { index in
      index >= delay ? 0.3 * playback[index - delay] : 0
    }
    let automatic = MeetingEchoSuppressor.suppress(microphone[...], playback: playback, history: [])
    for hint in [rate / 2, Int.min] {
      let cleaned = MeetingEchoSuppressor.suppress(microphone[...], playback: playback, history: [],
        preferredDelaySamples: hint)
      #expect(cleaned == automatic)
    }

    let short = microphone.prefix(2 * rate / 5)
    #expect(MeetingEchoSuppressor.suppress(short, playback: playback, history: [], preferredDelaySamples: delay)
      == MeetingEchoSuppressor.suppress(short, playback: playback, history: []))

    let unrelated = signal(count: playback.count, seed: 85).map { $0 * 0.04 }
    let cleaned = MeetingEchoSuppressor.suppress(unrelated[...], playback: playback, history: [],
      preferredDelaySamples: delay)
    #expect(cleaned == unrelated)
  }

  @Test(arguments: [1_380, 5_440, 9_920, 14_560]) func usesPlaybackFromBeforeACommitToRemoveEchoAfterIt(delay: Int) throws {
    let rate = ParakeetConstants.sampleRate
    let playback = signal(count: rate, seed: 30)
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
