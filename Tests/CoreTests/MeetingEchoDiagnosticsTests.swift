import CoreMedia
import Foundation
import Testing

@testable import Core

struct MeetingEchoDiagnosticsTests {
  @Test func measuresLatePlaybackEchoWithoutRecognizingSpeech() throws {
    let rate = ParakeetConstants.sampleRate
    let playback = signal(count: 4 * rate, seed: 1)
    let delay = 910 * rate / 1_000
    let microphone = playback.indices.map { index in
      index >= delay ? 0.25 * playback[index - delay] : 0
    }

    let report = MeetingEchoDiagnostics.analyze(window(playback: playback, microphone: microphone))
    let echo = try #require(report.echo)
    #expect(report.speaker.hasSignal)
    #expect(report.microphone.hasSignal)
    #expect(abs(echo.delayMilliseconds - 910) < 0.1)
    #expect(abs(echo.estimatedGainDB - 20 * log10(0.25)) < 0.1)
    #expect(echo.correlation > 0.95)
    #expect(echo.matchedWindows >= 10)
    #expect(echo.delayDriftMillisecondsPerSecond == nil)
    #expect((report.microphoneReductionDB ?? 0) > 40)
  }

  @Test func measuresDriftWhenTheDelayMovesConsistently() throws {
    let rate = ParakeetConstants.sampleRate
    let playback = signal(count: 6 * rate, seed: 2)
    let microphone = playback.indices.map { index in
      let aligned = index - rate / 10 - index / (rate / 4)
      return aligned >= 0 ? 0.3 * playback[aligned] : 0
    }

    let report = MeetingEchoDiagnostics.analyze(window(playback: playback, microphone: microphone))
    let echo = try #require(report.echo)
    let drift = try #require(echo.delayDriftMillisecondsPerSecond)
    #expect(abs(drift - 0.25) < 0.05)
    #expect((echo.delaySpreadMilliseconds ?? 0) > 0.9)
  }

  @Test func reportsASignedLagForAnEarlierMicrophoneArrival() throws {
    let rate = ParakeetConstants.sampleRate
    let playback = signal(count: 2 * rate, seed: 5)
    let leadFrames = rate / 100
    let microphone = playback.dropFirst(leadFrames).map { 0.25 * $0 }
    let report = MeetingEchoDiagnostics.analyze(window(playback: playback, microphone: microphone))
    let echo = try #require(report.echo)
    #expect(abs(echo.delayMilliseconds + 10) < 0.1)
  }

  @Test func distinguishesMissingPlaybackFromUnrelatedMicrophoneAudio() {
    let rate = ParakeetConstants.sampleRate
    let microphone = signal(count: 2 * rate, seed: 3)
    let absent = MeetingEchoDiagnostics.analyze(window(playback: [], microphone: microphone))
    #expect(!absent.speaker.hasSignal)
    #expect(absent.speaker.sampleCount == 0)
    #expect(absent.speaker.peakDBFS == nil)
    #expect(absent.microphone.hasSignal)
    #expect(absent.echo == nil)
    #expect(absent.microphoneReductionDB == nil)

    let unrelated = MeetingEchoDiagnostics.analyze(
      window(playback: signal(count: 2 * rate, seed: 4), microphone: microphone))
    #expect(unrelated.speaker.hasSignal)
    #expect(unrelated.microphone.hasSignal)
    #expect(unrelated.echo == nil)
    #expect(abs(unrelated.microphoneReductionDB ?? .infinity) < 0.01)
  }

  @Test func measuresClippingWithoutMakingAnEchoClaim() {
    let audio = window(playback: [], microphone: [1, -1, 0.8])
    let level = MeetingEchoDiagnostics.trackLevel(.microphone, in: audio)
    #expect(level.peakDBFS == 0)
    #expect(level.clippedSamples == 2)
    #expect(level.packetCount == nil)
    #expect(level.gapMilliseconds == nil)
  }

  @Test func distinguishesQuietCapturedPacketsFromMissingInput() {
    var buffer = MeetingAudioBuffer(measuresCoverage: true)
    let silence = [Float](repeating: 0, count: 160)
    silence.withUnsafeBufferPointer {
      buffer.append($0, from: .call, at: .zero)
      buffer.append($0, from: .call, at: CMTime(value: 320, timescale: 16_000))
    }
    let report = MeetingEchoDiagnostics.analyze(buffer.snapshot(finishing: true))
    #expect(report.speaker.packetCount == 2)
    #expect(report.speaker.gapMilliseconds == 10)
    #expect(!report.speaker.hasSignal)
    #expect(report.microphone.packetCount == 0)
    #expect(!report.microphone.hasSignal)
  }

  @Test func declinesDelayWhenAPeriodicSignalMatchesAtManyLags() {
    let rate = ParakeetConstants.sampleRate
    let playback = (0..<3 * rate).map { index in Float(sin(Double(index) / 8) * 0.6) }
    let microphone = playback.map { 0.25 * $0 }
    let report = MeetingEchoDiagnostics.analyze(window(playback: playback, microphone: microphone))
    #expect(report.speaker.hasSignal)
    #expect(report.microphone.hasSignal)
    #expect(report.echo == nil)
  }

  private func window(playback: [Float], microphone: [Float]) -> MeetingAudioWindow {
    var buffer = MeetingAudioBuffer()
    playback.withUnsafeBufferPointer { buffer.append($0, from: .call, at: .zero) }
    microphone.withUnsafeBufferPointer { buffer.append($0, from: .microphone, at: .zero) }
    return buffer.snapshot(finishing: true)
  }

  private func signal(count: Int, seed: UInt32) -> [Float] {
    var state = seed
    return (0..<count).map { _ in
      state = 1_664_525 &* state &+ 1_013_904_223
      return Float(state >> 8) / Float(1 << 24) - 0.5
    }
  }
}
