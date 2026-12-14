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

  @Test func missingCaptureCannotWinTheDelayOrAcousticFilterComparison() throws {
    let quiet = makeWindow(seconds: 4, localLevel: 0)
    let speaking = makeWindow(seconds: 2, localLevel: 0.04)
    let interruptedQuiet = missing(.call, in: quiet, range: 0..<rate / 2)
    let interruptedSpeech = missing(.microphone, in: speaking, range: 3 * rate / 2..<2 * rate)
    for (quiet, speaking) in [(interruptedQuiet, speaking), (quiet, interruptedSpeech)] {
      let report = MeetingEchoDiagnostics.analyze(quiet)
      let delay = MeetingEchoCalibration.evaluate(quiet: quiet, speaking: speaking, report: report, filter: modeledFilter)
      #expect(delay == .declined(.incompleteAudio))
      let filter = try MeetingEchoCalibration.compareFilters(quiet: quiet, speaking: speaking,
        report: report, classic: { _, _ in
          Issue.record("Comparison ran without complete capture")
          return []
        }, neural: { _, _ in
          Issue.record("Comparison ran without complete capture")
          return nil
        })
      #expect(filter == .declined(.incompleteAudio))
    }
  }

  @Test func missingTailMicrophoneAlsoBlocksAnAcousticFallback() async {
    let quiet = makeWindow(seconds: 4, localLevel: 0)
    let speaking = makeWindow(seconds: 2, localLevel: 0.04)
    let tail = wordWindow(start: 6, duration: 7, playback: 0..<1)
    let interruptedTail = missing(.microphone, in: tail, range: rate..<3 * rate / 2)

    let assessment = await MeetingEchoCalibration.assessFilters(quiet: quiet, speaking: speaking, tail: interruptedTail,
      report: MeetingEchoDiagnostics.analyze(quiet), overlapPrompt: "Blue folder", tailPrompt: "Red folder", selection: SpeechSelection(model: .parakeetV3))

    #expect(assessment.acoustic == .declined(.incompleteAudio))
    #expect(assessment.selectedStrategy == nil)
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

  @Test func transcriptComparisonSelectsFewerFalseWordsWhenBothRepliesSurvive() throws {
    let test = try #require(wordTest())
    let standard = [[turn([("stray", 2)])], [turn([("blue", 9), ("folder", 9.2)])],
      [turn([("red", 17), ("folder", 17.2)])]]
    let neural = [[], standard[1], standard[2]]
    let words = try #require(try test.compare(standard: standard, neural: neural))
    let assessment = MeetingEchoCalibration.FilterAssessment(acoustic: .declined(.noImprovement), transcript: words)
    #expect(words.standard.falseYouWords == 1)
    #expect(words.neural.falseYouWords == 0)
    #expect(words.neural.overlapWords == 2)
    #expect(words.neural.tailWords == 2)
    #expect(assessment.selectedStrategy == .neural)
    #expect(assessment.selectedByTranscript)
  }

  @Test func cleanSilenceCannotConcealMissingOverlapOrTailWords() throws {
    let test = try #require(wordTest())
    let standard = [[turn([("stray", 2)])], [turn([("blue", 9), ("folder", 9.2)])],
      [turn([("red", 17), ("folder", 17.2)])]]
    // Neither word from outside its prompted playback interval earns credit.
    let neural = [[], [turn([("blue", 9), ("folder", 13)])], [turn([("red", 14.5), ("folder", 17.2)])]]
    let words = try #require(try test.compare(standard: standard, neural: neural))
    let assessment = MeetingEchoCalibration.FilterAssessment(acoustic: .preferred(.neural, echoImprovementDB: 8), transcript: words)
    #expect(words.neural.overlapWords == 1)
    #expect(words.neural.tailWords == 1)
    #expect(assessment.selectedStrategy == nil)
    #expect(!assessment.selectedByTranscript)
  }

  @Test func retainsAcousticSelectionWhenPromptCouldNotBeCompared() throws {
    let test = try #require(wordTest())
    let words = try #require(try test.compare(standard: [[], [], []], neural: [[], [], []]))
    let assessment = MeetingEchoCalibration.FilterAssessment(acoustic: .preferred(.classic, echoImprovementDB: 4), transcript: words)
    #expect(assessment.selectedStrategy == .classic)
    #expect(!assessment.selectedByTranscript)
  }

  @Test func requiresPlaybackToStopForTheTailReply() {
    #expect(wordTest(tailPlayback: 0..<7) == nil)
    #expect(wordTest(tailPlayback: 0..<0) == nil)
  }

  @Test func usesRetainedPlaybackWhenTheAppStopsEmittingPacketsAtTheTailBoundary() {
    let tail = wordWindow(start: 14, duration: 7, playback: 0..<0,
      playbackHistory: Array(repeating: 0.02, count: rate / 4), playbackPackets: 0)
    let test = MeetingEchoWordTest(quiet: wordWindow(start: 0, duration: 8, playback: 0..<8),
      overlap: wordWindow(start: 8, duration: 6, playback: 0..<6), tail: tail,
      overlapPrompt: "Blue folder", tailPrompt: "Red folder")
    #expect(test != nil)
  }

  @Test func wordComparisonAllowsPausedPlaybackButRejectsDropoutBeforeThePause() {
    let quiet = wordWindow(start: 0, duration: 8, playback: 0..<8)
    let overlap = wordWindow(start: 8, duration: 6, playback: 0..<6)
    let tail = wordWindow(start: 14, duration: 7, playback: 0..<2)
    let paused = missing(.call, in: tail, range: 2 * rate..<7 * rate)
    let interrupted = missing(.call, in: tail, range: rate..<3 * rate / 2)

    #expect(MeetingEchoWordTest(quiet: quiet, overlap: overlap, tail: paused,
      overlapPrompt: "Blue folder", tailPrompt: "Red folder") != nil)
    #expect(MeetingEchoWordTest(quiet: quiet, overlap: overlap, tail: interrupted,
      overlapPrompt: "Blue folder", tailPrompt: "Red folder") == nil)
  }

  private func missing(_ source: MeetingAudioSource, in audio: MeetingAudioWindow, range: Range<Int>) -> MeetingAudioWindow {
    var coverage = audio.coverage
    coverage[source] = .init(packetCount: 1, missingRanges: [range])
    return MeetingAudioWindow(tracks: audio.tracks, playbackHistory: audio.playbackHistory,
      microphoneHistory: audio.microphoneHistory, coverage: coverage, captureStartSample: audio.captureStartSample,
      bufferStartSample: audio.bufferStartSample, frameCount: audio.frameCount, revision: audio.revision)
  }

  private func wordTest(tailPlayback: Range<Int> = 0..<2) -> MeetingEchoWordTest? {
    MeetingEchoWordTest(quiet: wordWindow(start: 0, duration: 8, playback: 0..<8),
      overlap: wordWindow(start: 8, duration: 6, playback: 0..<3),
      tail: wordWindow(start: 14, duration: 7, playback: tailPlayback),
      overlapPrompt: "Blue folder", tailPrompt: "Red folder")
  }

  private func wordWindow(
    start: Int, duration: Int, playback: Range<Int>, playbackHistory: [Float] = [], playbackPackets: Int = 1
  ) -> MeetingAudioWindow {
    let count = duration * rate
    let audible = (playback.lowerBound * rate)..<(playback.upperBound * rate)
    let render: [Float] = (0..<count).map { audible.contains($0) ? 0.02 : 0 }
    return MeetingAudioWindow(tracks: [.call: render, .microphone: [Float](repeating: 0, count: count)],
      playbackHistory: playbackHistory, microphoneHistory: [],
      coverage: [.call: .init(packetCount: playbackPackets, missingRanges: playbackPackets == 0 ? [0..<count] : [])],
      captureStartSample: start * rate,
      bufferStartSample: start * rate, frameCount: count, revision: 0)
  }

  private func turn(_ words: [(String, Double)]) -> MeetingTranscriptLine {
    .init(source: .microphone, text: words.map(\.0).joined(separator: " "), encoderFrame: 0, lastEncoderFrame: 0,
      timedWords: words.map { .init(text: $0.0, startSample: Int($0.1 * Double(rate)),
        endSample: Int(($0.1 + 0.1) * Double(rate))) })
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
