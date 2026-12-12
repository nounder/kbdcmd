import Accelerate
import Foundation

public enum MeetingEchoCalibration {
  public enum Outcome: Equatable, Sendable {
    case accepted(delaySamples: Int, echoImprovementDB: Double)
    case declined(Reason)
  }

  public enum Reason: Equatable, Sendable {
    case incompleteAudio, insufficientPlayback, noImprovement, insufficientSpeech, speechReduced, cancelled
  }

  public enum Strategy: String, Codable, Equatable, Sendable {
    case classic, neural
  }

  public enum FilterComparison: Equatable, Sendable {
    case preferred(Strategy, echoImprovementDB: Double)
    case declined(FilterReason)
  }

  public enum FilterReason: Equatable, Sendable {
    case modelNotInstalled, modelUnavailable, unsupportedAudio
    case incompleteAudio, insufficientPlayback, noImprovement, insufficientSpeech, speechReduced, cancelled
  }

  private static let rate = ParakeetConstants.sampleRate
  private static let blockLength = rate / 5
  private static let delayTolerance = 3 * rate / 1_000
  private static let captureGapTolerance = rate / 50
  private static let signalFloor = 2e-7 // Approximately −67 dBFS.

  public static func evaluate(
    quiet: MeetingAudioWindow, speaking: MeetingAudioWindow, report: MeetingEchoDiagnostics.Report
  ) -> Outcome {
    evaluate(quiet: quiet, speaking: speaking, report: report, filter: classicFilter)
  }

  public static func compareFilters(
    quiet: MeetingAudioWindow, speaking: MeetingAudioWindow, report: MeetingEchoDiagnostics.Report,
    preferredDelaySamples: Int? = nil
  ) async -> FilterComparison {
    guard !Task.isCancelled else { return .declined(.cancelled) }
    guard hasCompleteCapture(quiet), hasCompleteCapture(speaking) else { return .declined(.incompleteAudio) }
    do {
      guard let filter = try await installedNeuralFilter() else {
        return .declined(.modelNotInstalled)
      }
      return try compareFilters(quiet: quiet, speaking: speaking, report: report,
        preferredDelaySamples: preferredDelaySamples, classic: classicFilter) { audio, delay in
        try filter.clean(audio, preferredDelaySamples: delay)
      }
    } catch {
      return .declined(Task.isCancelled || error is CancellationError ? .cancelled : .modelUnavailable)
    }
  }

  public static func assessFilters(
    quiet: MeetingAudioWindow, speaking: MeetingAudioWindow, tail: MeetingAudioWindow,
    report: MeetingEchoDiagnostics.Report, overlapPrompt: String, tailPrompt: String,
    precision: ParakeetEncoderPrecision, preferredDelaySamples: Int? = nil
  ) async -> FilterAssessment {
    do {
      try Task.checkCancellation()
      guard hasCompleteCapture(quiet), hasCompleteCapture(speaking), MeetingEchoWordTest.hasCompleteTailCapture(tail)
      else { return FilterAssessment(acoustic: .declined(.incompleteAudio)) }
      guard let filter = try await installedNeuralFilter() else {
        return FilterAssessment(acoustic: .declined(.modelNotInstalled))
      }
      let measured = evidence(from: quiet, report: report)
      let acoustic: FilterComparison
      if let measured {
        acoustic = try compareFilters(quiet: quiet, speaking: speaking, evidence: measured,
          preferredDelaySamples: preferredDelaySamples, classic: classicFilter) { audio, delay in
          try filter.clean(audio, preferredDelaySamples: delay)
        }
      } else {
        acoustic = .declined(.insufficientPlayback)
      }
      try Task.checkCancellation()
      var words: TranscriptComparison?
      if let test = MeetingEchoWordTest(quiet: quiet, overlap: speaking, tail: tail,
        overlapPrompt: overlapPrompt, tailPrompt: tailPrompt)
      {
        let delay = delayHint(preferredDelaySamples, matching: measured?.delay)
        words = try? await test.compare(precision: precision, neuralFilter: filter, preferredDelaySamples: delay)
      }
      try Task.checkCancellation()
      return FilterAssessment(acoustic: acoustic, transcript: words)
    } catch {
      return FilterAssessment(acoustic: .declined(Task.isCancelled || error is CancellationError ? .cancelled : .modelUnavailable))
    }
  }

  private static func installedNeuralFilter() async throws -> MeetingNeuralEcho? {
    guard let url = try await MeetingOptionalModel.neuralEcho.cachedURL() else { return nil }
    guard case .echo(let filter) = try await MeetingModelLifecycle.loadModel(.neuralEcho, from: url, policy: .standard)
    else { return nil }
    return filter
  }

  static func evaluate(
    quiet: MeetingAudioWindow, speaking: MeetingAudioWindow, report: MeetingEchoDiagnostics.Report,
    filter: (MeetingAudioWindow, Int?) -> [Float]
  ) -> Outcome {
    guard !Task.isCancelled else { return .declined(.cancelled) }
    guard hasCompleteCapture(quiet), hasCompleteCapture(speaking) else { return .declined(.incompleteAudio) }
    guard let evidence = evidence(from: quiet, report: report) else { return .declined(.insufficientPlayback) }
    let delay = evidence.delay
    guard let quietComparison = compare(quiet, delay: delay, filter: filter) else { return .declined(.cancelled) }
    guard let improvement = quietImprovement(quietComparison, blocks: evidence.blocks, minimumDB: 1.5) else {
      return .declined(.noImprovement)
    }

    guard let speakingAudio = Tracks(speaking) else { return .declined(.insufficientSpeech) }
    guard let comparison = compare(speaking, delay: delay, filter: filter) else { return .declined(.cancelled) }
    if let reason = speechCheck(on: speakingAudio, comparison: comparison, evidence: evidence) {
      return .declined(reason)
    }
    return .accepted(delaySamples: delay, echoImprovementDB: improvement)
  }

  static func compareFilters(
    quiet: MeetingAudioWindow, speaking: MeetingAudioWindow, report: MeetingEchoDiagnostics.Report,
    preferredDelaySamples: Int? = nil, classic: (MeetingAudioWindow, Int?) -> [Float],
    neural: (MeetingAudioWindow, Int?) throws -> [Float]?
  ) throws -> FilterComparison {
    guard !Task.isCancelled else { return .declined(.cancelled) }
    guard hasCompleteCapture(quiet), hasCompleteCapture(speaking) else { return .declined(.incompleteAudio) }
    guard let evidence = evidence(from: quiet, report: report) else { return .declined(.insufficientPlayback) }
    return try compareFilters(quiet: quiet, speaking: speaking, evidence: evidence,
      preferredDelaySamples: preferredDelaySamples, classic: classic, neural: neural)
  }

  private static func compareFilters(
    quiet: MeetingAudioWindow, speaking: MeetingAudioWindow, evidence: Evidence, preferredDelaySamples: Int?,
    classic: (MeetingAudioWindow, Int?) -> [Float], neural: (MeetingAudioWindow, Int?) throws -> [Float]?
  ) throws -> FilterComparison {
    let delay = delayHint(preferredDelaySamples, matching: evidence.delay)
    func outputs(for audio: MeetingAudioWindow) throws -> Comparison? {
      try Task.checkCancellation()
      let baseline = classic(audio, delay)
      try Task.checkCancellation()
      guard let seeded = try neural(audio, delay ?? evidence.delay),
        baseline.count == audio.frameCount, seeded.count == audio.frameCount,
        baseline.allSatisfy(\.isFinite), seeded.allSatisfy(\.isFinite)
      else { return nil }
      return Comparison(baseline: baseline, seeded: seeded)
    }

    guard let quietOutputs = try outputs(for: quiet) else { return .declined(.unsupportedAudio) }
    let strategy: Strategy
    let improvement: Double
    if let neuralImprovement = quietImprovement(quietOutputs, blocks: evidence.blocks, minimumDB: 3) {
      strategy = .neural
      improvement = neuralImprovement
    } else if let classicImprovement = quietImprovement(quietOutputs.reversed, blocks: evidence.blocks, minimumDB: 3) {
      strategy = .classic
      improvement = classicImprovement
    } else {
      return .declined(.noImprovement)
    }

    guard let speakingAudio = Tracks(speaking) else { return .declined(.insufficientSpeech) }
    guard let speakingOutputs = try outputs(for: speaking) else { return .declined(.unsupportedAudio) }
    let comparison = strategy == .neural ? speakingOutputs : speakingOutputs.reversed
    if let reason = speechCheck(on: speakingAudio, comparison: comparison, evidence: evidence, protectShortSpeech: true) {
      return .declined(reason == .speechReduced ? .speechReduced : .insufficientSpeech)
    }
    return Task.isCancelled ? .declined(.cancelled) : .preferred(strategy, echoImprovementDB: improvement)
  }

  private static func delayHint(_ requested: Int?, matching measured: Int?) -> Int? {
    guard let requested, let measured, MeetingEchoSuppressor.supportsPreferredDelay(requested),
      abs(requested - measured) <= delayTolerance
    else { return nil }
    return requested
  }

  static func hasCompleteCapture(_ audio: MeetingAudioWindow) -> Bool {
    MeetingAudioSource.allCases.allSatisfy { hasCaptureCoverage($0, in: audio) }
  }

  static func hasCaptureCoverage(_ source: MeetingAudioSource, in audio: MeetingAudioWindow, through frame: Int? = nil)
    -> Bool
  {
    let end = frame ?? audio.frameCount
    guard end > 0 else { return true }
    guard let track = audio.tracks[source], track.count >= end else { return false }
    return (audio.coverage[source]?.gapFrames(through: end) ?? 0) <= captureGapTolerance
  }

  private struct Evidence {
    let delay: Int
    let gainSign: FloatingPointSign
    let blocks: [Tracks.Block]
    let minimumSpeechPower: Double
    let minimumSpeechRatio: Double
  }

  private static func evidence(from quiet: MeetingAudioWindow, report: MeetingEchoDiagnostics.Report) -> Evidence? {
    guard let echo = report.echo, echo.matchedWindows >= 6,
      report.microphone.clippedSamples == 0, report.speaker.clippedSamples == 0,
      let quietAudio = Tracks(quiet)
    else { return nil }

    let measuredDelay = echo.delayMilliseconds * Double(rate) / 1_000
    let matches = MeetingEchoSuppressor.diagnosticMatches(
      quietAudio.input, playback: quietAudio.playback, history: quiet.playbackHistory
    ).filter { abs(Double($0.delay) - measuredDelay) <= Double(delayTolerance) }
    let split = quietAudio.input.count / 2
    let early = matches.filter { $0.sample < split }
    guard early.count >= 3 else { return nil }
    let positive = early.filter { $0.gain > 0 }
    let consistent = positive.count * 2 > early.count ? positive : early.filter { $0.gain < 0 }
    guard consistent.count >= 3, consistent.count * 4 >= early.count * 3 else {
      return nil
    }
    let delays = consistent.map(\.delay).sorted()
    let delay = delays[delays.count / 2]
    let heldOut = matches.filter {
      $0.sample >= split && abs($0.delay - delay) <= delayTolerance && $0.gain.sign == consistent[0].gain.sign
    }.compactMap { match in
      quietAudio.alignedBlock(start: match.sample / blockLength * blockLength, delay: match.delay)
    }
    guard heldOut.count >= 3 else { return nil }
    let ambient = heldOut.map { block in
      let original = Projection(quietAudio.input[block.range], onto: block.playback)
      return (power: original.independentEnergy / Double(block.range.count),
        ratio: original.independentEnergy / block.playbackEnergy)
    }
    return Evidence(delay: delay, gainSign: consistent[0].gain.sign, blocks: heldOut,
      minimumSpeechPower: max(signalFloor, 3 * upperQuartile(ambient.map(\.power))),
      minimumSpeechRatio: 3 * upperQuartile(ambient.map(\.ratio)))
  }

  private static func quietImprovement(
    _ comparison: Comparison, blocks: [Tracks.Block], minimumDB: Double
  ) -> Double? {

    var beforeEcho = 0.0
    var afterEcho = 0.0
    var beforePower = 0.0
    var afterPower = 0.0
    var improvedWindows = 0
    var testedFrames = 0
    for block in blocks {
      let before = Projection(comparison.baseline[block.range], onto: block.playback)
      let after = Projection(comparison.seeded[block.range], onto: block.playback)
      beforeEcho += before.projectedEnergy
      afterEcho += after.projectedEnergy
      beforePower += before.inputEnergy
      afterPower += after.inputEnergy
      if after.projectedEnergy < 0.8 * before.projectedEnergy { improvedWindows += 1 }
      testedFrames += block.range.count
    }
    let measurableEnergy = signalFloor * Double(testedFrames)
    let improvement = 10 * log10(beforeEcho / max(afterEcho, measurableEnergy))
    guard beforeEcho >= measurableEnergy,
      improvement >= minimumDB, improvedWindows * 2 >= blocks.count, afterPower <= 1.02 * beforePower
    else { return nil }
    return improvement
  }

  // Compare the portion of the microphone signal orthogonal to the aligned
  // playback. This is a conservative proxy for independent speech because
  // the test does not have a clean recording of the local voice.
  private static func speechCheck(
    on audio: Tracks, comparison: Comparison, evidence: Evidence, protectShortSpeech: Bool = false
  ) -> Reason? {
    var speechWindows = 0
    for start in stride(from: 0, to: audio.input.count, by: blockLength) {
      guard let (block, raw) = audio.speechBlock(start: start, delay: evidence.delay, gainSign: evidence.gainSign)
      else { continue }
      let input = audio.input[block.range]
      guard raw.independentEnergy >= evidence.minimumSpeechPower * Double(block.range.count),
        raw.independentEnergy >= evidence.minimumSpeechRatio * block.playbackEnergy,
        !input.contains(where: { abs($0) >= 0.999 })
      else { continue }
      let baseline = comparison.baseline[block.range]
      let seeded = comparison.seeded[block.range]
      let independent = zip(input, block.playback).map { Double($0) - raw.gain * Double($1) }
      let before = zip(baseline, independent).reduce(0.0) { $0 + Double($1.0) * $1.1 }
      let after = zip(seeded, independent).reduce(0.0) { $0 + Double($1.0) * $1.1 }
      guard before >= 0.5 * raw.independentEnergy else { continue }
      // Protect individual speech windows so loud speech elsewhere cannot
      // hide the loss of a short or quiet reply.
      guard after >= 0.92 * before else { return .speechReduced }
      if protectShortSpeech, reducesShortSpeech(independent, before: baseline, after: seeded,
        playback: block.playback, evidence: evidence)
      {
        return .speechReduced
      }
      speechWindows += 1
    }
    return speechWindows >= 3 ? nil : .insufficientSpeech
  }

  private static func reducesShortSpeech(
    _ independent: [Double], before: ArraySlice<Float>, after: ArraySlice<Float>,
    playback: ArraySlice<Float>, evidence: Evidence
  ) -> Bool {
    let length = rate / 20
    for start in stride(from: 0, to: independent.count, by: length) {
      let count = min(length, independent.count - start)
      let near = independent[start..<(start + count)]
      let render = playback.dropFirst(start).prefix(count)
      let farEnergy = Double(vDSP.sumOfSquares(render))
      // The independent estimate is orthogonal to playback over the whole
      // block. Project out playback again within each shorter slice.
      let cross = zip(near, render).reduce(0.0) { $0 + $1.0 * Double($1.1) }
      let echoGain = farEnergy > 0 ? cross / farEnergy : 0
      let speech = zip(near, render).map { $0 - echoGain * Double($1) }
      let energy = vDSP.sumOfSquares(speech)
      guard energy >= evidence.minimumSpeechPower * Double(count),
        energy >= evidence.minimumSpeechRatio * farEnergy
      else { continue }
      let original = zip(before.dropFirst(start).prefix(count), speech).reduce(0.0) { $0 + Double($1.0) * $1.1 }
      guard original >= 0.5 * energy else { continue }
      let filtered = zip(after.dropFirst(start).prefix(count), speech).reduce(0.0) { $0 + Double($1.0) * $1.1 }
      if filtered < 0.92 * original { return true }
    }
    return false
  }

  private struct Tracks {
    let input: [Float]
    let playback: [Float]
    let history: [Float]
    private let reference: [Float]

    init?(_ window: MeetingAudioWindow) {
      guard let input = window.tracks[.microphone], let playback = window.tracks[.call],
        !input.isEmpty, playback.count == input.count
      else { return nil }
      self.input = input
      self.playback = playback
      history = window.playbackHistory
      reference = history + playback
    }

    struct Block {
      let range: Range<Int>
      let playback: ArraySlice<Float>
      let playbackEnergy: Double
    }

    func alignedBlock(start: Int, delay: Int) -> Block? {
      let referenceStart = start + history.count - delay
      let length = min(blockLength, input.count - start, reference.count - referenceStart)
      guard referenceStart >= 0, length >= blockLength / 2 else { return nil }
      let render = reference[referenceStart..<(referenceStart + length)]
      let power = Double(vDSP.sumOfSquares(render))
      guard power >= signalFloor * Double(length) else { return nil }
      return Block(range: start..<(start + length), playback: render, playbackEnergy: power)
    }

    func speechBlock(start: Int, delay: Int, gainSign: FloatingPointSign) -> (Block, Projection)? {
      guard let nominal = alignedBlock(start: start, delay: delay) else { return nil }
      var selected = (nominal, Projection(input[nominal.range], onto: nominal.playback))
      for lag in (delay - delayTolerance)...(delay + delayTolerance) where lag != delay {
        guard let block = alignedBlock(start: start, delay: lag), block.range == nominal.range else { continue }
        let candidate = Projection(input[block.range], onto: block.playback)
        if candidate.gain.sign == gainSign && candidate.projectedEnergy > selected.1.projectedEnergy {
          selected = (block, candidate)
        }
      }
      return selected
    }
  }

  private struct Comparison {
    let baseline: [Float]
    let seeded: [Float]

    var reversed: Self { Self(baseline: seeded, seeded: baseline) }
  }

  private static func classicFilter(_ audio: MeetingAudioWindow, delay: Int?) -> [Float] {
    let input = audio.tracks[.microphone] ?? []
    return MeetingEchoSuppressor.suppress(input[...], playback: audio.tracks[.call] ?? [],
      history: audio.playbackHistory, microphoneHistory: audio.microphoneHistory, preferredDelaySamples: delay)
  }

  private static func compare(
    _ audio: MeetingAudioWindow, delay: Int, filter: (MeetingAudioWindow, Int?) -> [Float]
  ) -> Comparison? {
    guard !Task.isCancelled else { return nil }
    let baseline = filter(audio, nil)
    guard !Task.isCancelled else { return nil }
    let seeded = filter(audio, delay)
    guard !Task.isCancelled, baseline.count == audio.frameCount, seeded.count == audio.frameCount else { return nil }
    return Comparison(baseline: baseline, seeded: seeded)
  }

  private struct Projection {
    let inputEnergy: Double
    let projectedEnergy: Double
    let gain: Double

    var independentEnergy: Double { max(0, inputEnergy - projectedEnergy) }

    init(_ input: ArraySlice<Float>, onto playback: ArraySlice<Float>) {
      let playbackEnergy = Double(vDSP.sumOfSquares(playback))
      let cross = Double(vDSP.dot(input, playback))
      inputEnergy = Double(vDSP.sumOfSquares(input))
      gain = cross / playbackEnergy
      projectedEnergy = cross * gain
    }
  }

  private static func upperQuartile(_ values: [Double]) -> Double {
    values.sorted()[3 * values.count / 4]
  }
}
