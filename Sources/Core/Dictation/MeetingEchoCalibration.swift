import Accelerate
import Foundation

public enum MeetingEchoCalibration {
  public enum Outcome: Equatable, Sendable {
    case accepted(delaySamples: Int, echoImprovementDB: Double)
    case declined(Reason)
  }

  public enum Reason: Equatable, Sendable {
    case insufficientPlayback, noImprovement, insufficientSpeech, speechReduced, cancelled
  }

  private static let rate = ParakeetConstants.sampleRate
  private static let blockLength = rate / 5
  private static let delayTolerance = 3 * rate / 1_000
  private static let signalFloor = 2e-7 // Approximately −67 dBFS.

  public static func evaluate(
    quiet: MeetingAudioWindow, speaking: MeetingAudioWindow, report: MeetingEchoDiagnostics.Report
  ) -> Outcome {
    evaluate(quiet: quiet, speaking: speaking, report: report) { audio, delay in
      let input = audio.tracks[.microphone] ?? []
      let playback = audio.tracks[.call] ?? []
      return MeetingEchoSuppressor.suppress(input[...], playback: playback, history: audio.playbackHistory,
        microphoneHistory: audio.microphoneHistory, preferredDelaySamples: delay)
    }
  }

  static func evaluate(
    quiet: MeetingAudioWindow, speaking: MeetingAudioWindow, report: MeetingEchoDiagnostics.Report,
    filter: (MeetingAudioWindow, Int?) -> [Float]
  ) -> Outcome {
    guard !Task.isCancelled else { return .declined(.cancelled) }
    guard let echo = report.echo, echo.matchedWindows >= 6,
      report.microphone.clippedSamples == 0, report.speaker.clippedSamples == 0,
      let quietAudio = Tracks(quiet)
    else { return .declined(.insufficientPlayback) }

    let measuredDelay = echo.delayMilliseconds * Double(rate) / 1_000
    let matches = MeetingEchoSuppressor.diagnosticMatches(
      quietAudio.input, playback: quietAudio.playback, history: quiet.playbackHistory
    ).filter { abs(Double($0.delay) - measuredDelay) <= Double(delayTolerance) }
    let split = quietAudio.input.count / 2
    let early = matches.filter { $0.sample < split }
    guard early.count >= 3 else { return .declined(.insufficientPlayback) }
    let positive = early.filter { $0.gain > 0 }
    let consistent = positive.count * 2 > early.count ? positive : early.filter { $0.gain < 0 }
    guard consistent.count >= 3, consistent.count * 4 >= early.count * 3 else {
      return .declined(.insufficientPlayback)
    }
    let delays = consistent.map(\.delay).sorted()
    let delay = delays[delays.count / 2]
    let heldOut = matches.filter {
      $0.sample >= split && abs($0.delay - delay) <= delayTolerance && $0.gain.sign == consistent[0].gain.sign
    }
    guard heldOut.count >= 3 else { return .declined(.insufficientPlayback) }
    guard let quietComparison = compare(quiet, delay: delay, filter: filter) else { return .declined(.cancelled) }

    var beforeEcho = 0.0
    var afterEcho = 0.0
    var beforePower = 0.0
    var afterPower = 0.0
    var ambientLevels: [Double] = []
    var ambientToPlaybackRatios: [Double] = []
    var improvedWindows = 0
    var testedFrames = 0
    for match in heldOut {
      guard let block = quietAudio.alignedBlock(start: match.sample / blockLength * blockLength, delay: match.delay)
      else { continue }
      let before = Projection(quietComparison.baseline[block.range], onto: block.playback)
      let after = Projection(quietComparison.seeded[block.range], onto: block.playback)
      let original = Projection(quietAudio.input[block.range], onto: block.playback)
      beforeEcho += before.projectedEnergy
      afterEcho += after.projectedEnergy
      beforePower += before.inputEnergy
      afterPower += after.inputEnergy
      if after.projectedEnergy < 0.8 * before.projectedEnergy { improvedWindows += 1 }
      ambientLevels.append(original.independentEnergy / Double(block.range.count))
      ambientToPlaybackRatios.append(original.independentEnergy / block.playbackEnergy)
      testedFrames += block.range.count
    }
    guard ambientLevels.count >= 3 else { return .declined(.insufficientPlayback) }
    let measurableEnergy = signalFloor * Double(testedFrames)
    let improvement = 10 * log10(beforeEcho / max(afterEcho, measurableEnergy))
    guard beforeEcho >= measurableEnergy,
      improvement >= 1.5, improvedWindows * 2 >= ambientLevels.count, afterPower <= 1.02 * beforePower
    else { return .declined(.noImprovement) }

    guard let speakingAudio = Tracks(speaking) else { return .declined(.insufficientSpeech) }
    guard let speakingComparison = compare(speaking, delay: delay, filter: filter) else { return .declined(.cancelled) }
    if let reason = speechCheck(on: speakingAudio, comparison: speakingComparison,
      delay: delay, gainSign: consistent[0].gain.sign,
      minimumPower: max(signalFloor, 3 * upperQuartile(ambientLevels)),
      minimumRatio: 3 * upperQuartile(ambientToPlaybackRatios))
    {
      return .declined(reason)
    }
    return .accepted(delaySamples: delay, echoImprovementDB: improvement)
  }

  // Compare the portion of the microphone signal orthogonal to the aligned
  // playback. This is a conservative proxy for independent speech because
  // the test does not have a clean recording of the local voice.
  private static func speechCheck(
    on audio: Tracks, comparison: Comparison, delay: Int, gainSign: FloatingPointSign,
    minimumPower: Double, minimumRatio: Double
  ) -> Reason? {
    var speechWindows = 0
    for start in stride(from: 0, to: audio.input.count, by: blockLength) {
      guard let (block, raw) = audio.speechBlock(start: start, delay: delay, gainSign: gainSign) else { continue }
      let input = audio.input[block.range]
      guard raw.independentEnergy >= minimumPower * Double(block.range.count),
        raw.independentEnergy >= minimumRatio * block.playbackEnergy,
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
      speechWindows += 1
    }
    return speechWindows >= 3 ? nil : .insufficientSpeech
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
  }

  private static func compare(
    _ audio: MeetingAudioWindow, delay: Int, filter: (MeetingAudioWindow, Int?) -> [Float]
  ) -> Comparison? {
    guard !Task.isCancelled else { return nil }
    let baseline = filter(audio, nil)
    guard !Task.isCancelled else { return nil }
    let seeded = filter(audio, delay)
    return Task.isCancelled ? nil : Comparison(baseline: baseline, seeded: seeded)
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
