import CoreMedia
import Testing

@testable import Core

struct MeetingEchoCalibrationTests {
  private let rate = ParakeetConstants.sampleRate
  private let delay = 1_021
  private let gain: Float = 0.4

  @Test func keepsDefaultsWhenTheyAlreadyRemoveTheEcho() throws {
    let quiet = makeWindow(seconds: 4, localLevel: 0)
    let speaking = makeWindow(seconds: 2, localLevel: 0.04)
    let report = MeetingEchoDiagnostics.analyze(quiet)
    _ = try #require(report.echo)
    let outcome = MeetingEchoCalibration.evaluate(quiet: quiet, speaking: speaking, report: report)
    #expect(outcome == .declined(.noImprovement))
  }

  @Test func rejectsAudioWithoutEnoughPlaybackEvidence() {
    let quiet = makeWindow(seconds: 4, localLevel: 0.04, includesEcho: false)
    let speaking = makeWindow(seconds: 2, localLevel: 0.04)
    let outcome = MeetingEchoCalibration.evaluate(quiet: quiet, speaking: speaking,
      report: MeetingEchoDiagnostics.analyze(quiet))
    #expect(outcome == .declined(.insufficientPlayback))
  }

  @Test func acceptsEchoImprovementWhenIndependentSpeechIsRetained() {
    let quiet = roomWindow(seconds: 8, localLevel: 0)
    let speaking = roomWindow(seconds: 4, localLevel: 0.38)
    let outcome = MeetingEchoCalibration.evaluate(quiet: quiet, speaking: speaking,
      report: MeetingEchoDiagnostics.analyze(quiet))
    guard case .accepted(let measuredDelay, let improvement) = outcome else {
      Issue.record("Expected calibration to pass, got \(outcome)")
      return
    }
    #expect((delay...delay + 30).contains(measuredDelay))
    #expect(improvement >= 1.5)
  }

  @Test func rejectsWhenTheSpeakingPhaseContainsOnlyPlayback() {
    let quiet = makeWindow(seconds: 4, localLevel: 0)
    let speaking = makeWindow(seconds: 2, localLevel: 0)
    let outcome = MeetingEchoCalibration.evaluate(quiet: quiet, speaking: speaking,
      report: MeetingEchoDiagnostics.analyze(quiet), filter: modeledFilter)
    #expect(outcome == .declined(.insufficientSpeech))
  }

  @Test func rejectsLossOfOneQuietReplyEvenWhenOtherSpeechIsPreserved() {
    let quiet = makeWindow(seconds: 4, localLevel: 0)
    let speaking = makeWindow(seconds: 2, localLevel: 0.01)
    let outcome = MeetingEchoCalibration.evaluate(quiet: quiet, speaking: speaking,
      report: MeetingEchoDiagnostics.analyze(quiet)) { audio, hint in
      var filtered = modeledFilter(audio, hint)
      if hint != nil, audio.frameCount == speaking.frameCount {
        // Simulate degrading one quiet overlap while all other blocks pass.
        for sample in rate..<rate + rate / 5 { filtered[sample] *= 0.7 }
      }
      return filtered
    }
    #expect(outcome == .declined(.speechReduced))
  }

  @Test func comparesFiltersOnlyWhenPlaybackSupportsAStableDelay() throws {
    let quiet = makeWindow(seconds: 4, localLevel: 0.04, includesEcho: false)
    let speaking = makeWindow(seconds: 2, localLevel: 0.04)
    let outcome = try MeetingEchoCalibration.compareFilters(quiet: quiet, speaking: speaking,
      report: MeetingEchoDiagnostics.analyze(quiet), classic: { _, _ in
        Issue.record("Comparison ran without playback evidence")
        return []
      }, neural: { _, _ in
        Issue.record("Comparison ran without playback evidence")
        return nil
      })
    #expect(outcome == .declined(.insufficientPlayback))
  }

  @Test func prefersTheFilterThatReducesEchoAndPreservesLocalSpeech() throws {
    let quiet = makeWindow(seconds: 4, localLevel: 0)
    let speaking = makeWindow(seconds: 2, localLevel: 0.04)
    let report = MeetingEchoDiagnostics.analyze(quiet)
    let unchanged: (MeetingAudioWindow, Int?) -> [Float] = { audio, _ in modeledFilter(audio, nil) }
    let reducingEcho: (MeetingAudioWindow, Int?) -> [Float] = { audio, hint in modeledFilter(audio, hint ?? delay) }

    let neural = try MeetingEchoCalibration.compareFilters(quiet: quiet, speaking: speaking, report: report,
      classic: unchanged, neural: reducingEcho)
    let classic = try MeetingEchoCalibration.compareFilters(quiet: quiet, speaking: speaking, report: report,
      classic: reducingEcho, neural: unchanged)
    guard case .preferred(.neural, let neuralImprovement) = neural,
      case .preferred(.classic, let classicImprovement) = classic
    else {
      Issue.record("Expected either filter to win when it removed the echo: \(neural), \(classic)")
      return
    }
    #expect(neuralImprovement >= 3)
    #expect(classicImprovement >= 3)
  }

  @Test func declinesTheEchoWinnerWhenItLosesFiftyMillisecondsOfQuietSpeech() throws {
    let quiet = makeWindow(seconds: 4, localLevel: 0)
    let speaking = makeWindow(seconds: 2, localLevel: 0.01)
    let outcome = try MeetingEchoCalibration.compareFilters(quiet: quiet, speaking: speaking,
      report: MeetingEchoDiagnostics.analyze(quiet), classic: { audio, _ in modeledFilter(audio, nil) }) { audio, hint in
        var result = modeledFilter(audio, hint)
        if audio.frameCount == speaking.frameCount {
          for index in rate..<rate + rate / 20 { result[index] *= 0.75 }
        }
        return result
      }
    #expect(outcome == .declined(.speechReduced))
  }

  private func makeWindow(seconds: Int, localLevel: Float, includesEcho: Bool = true) -> MeetingAudioWindow {
    let playback = signal(count: seconds * rate, seed: 1)
    let local = signal(count: seconds * rate, seed: 2)
    let microphone = playback.indices.map { index in
      let echo = includesEcho && index >= delay ? gain * playback[index - delay] : 0
      return echo + localLevel * local[index]
    }
    return makeWindow(playback: playback, microphone: microphone)
  }

  private func roomWindow(seconds: Int, localLevel: Float) -> MeetingAudioWindow {
    let playback = coloredSignal(count: seconds * rate, seed: localLevel == 0 ? 39 : 40, coefficient: 0.85)
    let local = coloredSignal(count: seconds * rate, seed: 35, coefficient: 0.3)
    let microphone = playback.indices.map { index in
      // Include the buffer's initial timestamp padding in the synthetic
      // lag grid so each observation has a well-defined echo path.
      let block = (index + rate / 4) / (rate / 5)
      let primaryIndex = index - delay - 5 * (block % 7)
      let firstReflection = index - 1_452 - 56 * block
      let secondReflection = index - 2_750 - 64 * block
      let primary: Float = primaryIndex >= 0 ? 0.34 * playback[primaryIndex] : 0
      let firstGain: Float = block.isMultiple(of: 2) ? 0.39 : 0.3
      let first: Float = firstReflection >= 0 ? firstGain * playback[firstReflection] : 0
      let second: Float = secondReflection >= 0 ? 0.255 * playback[secondReflection] : 0
      return primary + first + second + localLevel * local[index]
    }
    return makeWindow(playback: playback, microphone: microphone)
  }

  private func makeWindow(playback: [Float], microphone: [Float]) -> MeetingAudioWindow {
    var buffer = MeetingAudioBuffer()
    playback.withUnsafeBufferPointer { buffer.append($0, from: .call, at: .zero) }
    microphone.withUnsafeBufferPointer { buffer.append($0, from: .microphone, at: .zero) }
    return buffer.snapshot(finishing: true)
  }

  private func modeledFilter(_ audio: MeetingAudioWindow, _ hint: Int?) -> [Float] {
    let microphone = audio.tracks[.microphone] ?? []
    guard let hint, let playback = audio.tracks[.call] else { return microphone }
    return microphone.indices.map { index in
      guard index >= hint else { return microphone[index] }
      return microphone[index] - gain * playback[index - hint]
    }
  }

  private func signal(count: Int, seed: UInt32) -> [Float] {
    var state = seed
    return (0..<count).map { _ in
      state = 1_664_525 &* state &+ 1_013_904_223
      return Float(state >> 8) / Float(1 << 24) - 0.5
    }
  }

  private func coloredSignal(count: Int, seed: UInt32, coefficient: Float) -> [Float] {
    var previous: Float = 0
    return signal(count: count, seed: seed).map { sample in
      previous = coefficient * previous + (1 - coefficient) * sample * 1.2
      return previous
    }
  }
}
