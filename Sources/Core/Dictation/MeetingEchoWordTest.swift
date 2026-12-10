import Accelerate
import Foundation

extension MeetingEchoCalibration {
  public struct FilterAssessment: Equatable, Sendable {
    public let acoustic: FilterComparison
    public let transcript: TranscriptComparison?

    public var selectedStrategy: Strategy? {
      if let preferred = transcript?.preferredStrategy { return preferred }
      guard case .preferred(let strategy, _) = acoustic,
        transcript?.supportsAcousticChoice(strategy) ?? true
      else { return nil }
      return strategy
    }

    public var selectedByTranscript: Bool { transcript?.preferredStrategy != nil }

    init(acoustic: FilterComparison, transcript: TranscriptComparison? = nil) {
      self.acoustic = acoustic
      self.transcript = transcript
    }
  }

  public struct TranscriptScore: Equatable, Sendable {
    public let falseYouWords: Int
    public let overlapWords: Int
    public let tailWords: Int

    fileprivate func keepsAtLeastAsManyWords(as other: Self) -> Bool {
      overlapWords >= other.overlapWords && tailWords >= other.tailWords
    }
  }

  public struct TranscriptComparison: Equatable, Sendable {
    public let standard: TranscriptScore
    public let neural: TranscriptScore
    public let overlapTotalWords: Int
    public let tailTotalWords: Int

    fileprivate var preferredStrategy: Strategy? {
      if provesImprovement(standard, over: neural) { return .classic }
      if provesImprovement(neural, over: standard) { return .neural }
      return nil
    }

    private func provesImprovement(_ candidate: TranscriptScore, over other: TranscriptScore) -> Bool {
      candidate.overlapWords == overlapTotalWords && candidate.tailWords == tailTotalWords
        && candidate.falseYouWords <= other.falseYouWords && candidate != other
    }

    fileprivate func supportsAcousticChoice(_ strategy: Strategy) -> Bool {
      // When neither recognizer picked up either prompt, acoustic checks are
      // the only usable speech evidence. For an audible attempt, guard both
      // phases separately so good overlap cannot conceal a lost tail reply.
      if standard.overlapWords + standard.tailWords + neural.overlapWords + neural.tailWords == 0 { return true }
      let candidate = strategy == .classic ? standard : neural
      let other = strategy == .classic ? neural : standard
      return candidate.keepsAtLeastAsManyWords(as: other) && candidate.falseYouWords <= other.falseYouWords
    }
  }
}

struct MeetingEchoWordTest {
  private static let rate = ParakeetConstants.sampleRate
  private static let renderBlockSamples = rate / 50
  private static let timestampAllowance = 2 * ParakeetConstants.samplesPerEncoderFrame
  private static let renderPowerFloor: Float = 0.000_000_32 // Approximately −65 dBFS RMS.

  private let quiet: MeetingAudioWindow
  private let overlap: MeetingAudioWindow
  private let tail: MeetingAudioWindow
  private let overlapPrompt: String
  private let tailPrompt: String
  private let overlapPlayback: [Range<Int>]
  private let tailSpeech: Range<Int>

  init?(
    quiet: MeetingAudioWindow, overlap: MeetingAudioWindow, tail: MeetingAudioWindow,
    overlapPrompt: String, tailPrompt: String
  ) {
    guard Self.canScore(quiet), Self.canScore(overlap), Self.canScore(tail, allowsSilentPlayback: true),
      MeetingEchoDiagnostics.trackLevel(.call, in: quiet).hasSignal
    else { return nil }
    let active = Self.audiblePlayback(in: overlap)
    guard active.reduce(0, { $0 + $1.count }) >= Self.rate / 2,
      let playbackEnd = Self.audiblePlayback(in: tail, includeHistory: true).last?.upperBound,
      playbackEnd >= tail.bufferStartSample - Self.rate / 2,
      tail.endSample - playbackEnd >= Self.rate
    else { return nil }
    self.quiet = quiet
    self.overlap = overlap
    self.tail = tail
    self.overlapPrompt = overlapPrompt
    self.tailPrompt = tailPrompt
    overlapPlayback = active.map { ($0.lowerBound - Self.timestampAllowance)..<($0.upperBound + Self.timestampAllowance) }
    tailSpeech = (playbackEnd - Self.timestampAllowance)..<tail.endSample
  }

  func compare(
    precision: ParakeetEncoderPrecision, neuralFilter: MeetingNeuralEcho, preferredDelaySamples: Int?
  ) async throws -> MeetingEchoCalibration.TranscriptComparison? {
    try Task.checkCancellation()
    guard ModelDownloader.modelsPresent(precision: precision) else { return nil }
    let models = try ParakeetModels.load(from: ModelDownloader.modelsDirectory(), precision: precision, onVerified: {})
    let transcriber = ParakeetTranscriber(benchmarkSpeech: models, optionals: [.neuralEcho: .echo(neuralFilter)])
    let windows = [quiet, overlap, tail]
    let standard = try await transcriber.runEchoCalibration(windows, strategy: .classic,
      preferredDelaySamples: preferredDelaySamples)
    let neural = try await transcriber.runEchoCalibration(windows, strategy: .neural,
      preferredDelaySamples: preferredDelaySamples)
    return try compare(standard: standard, neural: neural)
  }

  func compare(
    standard: [[MeetingTranscriptLine]], neural: [[MeetingTranscriptLine]]
  ) throws -> MeetingEchoCalibration.TranscriptComparison? {
    guard standard.count == 3, neural.count == 3 else { return nil }
    func scores(_ lines: [[MeetingTranscriptLine]]) throws -> [MeetingReplayScoring.WordErrors] {
      try [
        Self.score(lines[0], in: quiet, expecting: "") { _ in true },
        Self.score(lines[1], in: overlap, expecting: overlapPrompt) { sample in
          overlapPlayback.contains { $0.contains(sample) }
        },
        Self.score(lines[2], in: tail, expecting: tailPrompt) { tailSpeech.contains($0) },
      ]
    }
    let standardScores = try scores(standard)
    let neuralScores = try scores(neural)
    guard standardScores[1].referenceWords >= 2, standardScores[2].referenceWords >= 2 else { return nil }
    func transcriptScore(_ scores: [MeetingReplayScoring.WordErrors]) -> MeetingEchoCalibration.TranscriptScore {
      .init(falseYouWords: scores[0].hypothesisWords, overlapWords: scores[1].correctWords, tailWords: scores[2].correctWords)
    }
    return .init(standard: transcriptScore(standardScores), neural: transcriptScore(neuralScores),
      overlapTotalWords: standardScores[1].referenceWords, tailTotalWords: standardScores[2].referenceWords)
  }

  private static func score(
    _ lines: [MeetingTranscriptLine], in audio: MeetingAudioWindow, expecting prompt: String,
    includes: (Int) -> Bool
  ) throws -> MeetingReplayScoring.WordErrors {
    let duration = Double(audio.frameCount) / Double(rate)
    let origin = audio.bufferStartSample
    let words = lines.filter { $0.source == .microphone }.flatMap(\.timedWords).filter { word in
      includes(word.startSample + (word.endSample - word.startSample) / 2)
    }
    let heard = words.map { word in
      MeetingReplayScoring.Segment(source: "microphone",
        start: Double(word.startSample - origin) / Double(rate), end: Double(word.endSample - origin) / Double(rate),
        text: word.text)
    }
    let expected = MeetingReplayScoring.Segment(source: "microphone", start: 0, end: duration,
      text: InverseTextNormalizer.normalize(prompt))
    let report = try MeetingReplayScoring.score(reference: [expected], hypothesis: heard,
      durationSeconds: duration, commitSeconds: [])
    // The replay scorer always returns both sources.
    return report.bySource["microphone"]!
  }

  private static func canScore(_ audio: MeetingAudioWindow, allowsSilentPlayback: Bool = false) -> Bool {
    guard (rate...10 * rate).contains(audio.frameCount) else { return false }
    let hasCoverage = allowsSilentPlayback ? hasCompleteTailCapture(audio) : MeetingEchoCalibration.hasCompleteCapture(audio)
    return hasCoverage && MeetingAudioSource.allCases.allSatisfy { source in
      MeetingEchoDiagnostics.trackLevel(source, in: audio).clippedSamples == 0
    }
  }

  static func hasCompleteTailCapture(_ audio: MeetingAudioWindow) -> Bool {
    // Pausing playback may stop the app's render packets while the mic still
    // records. Require complete render only up to the last audible playback.
    let lastPlayback = audiblePlayback(in: audio, includeHistory: true).last?.upperBound ?? audio.bufferStartSample
    return MeetingEchoCalibration.hasCaptureCoverage(.microphone, in: audio)
      && MeetingEchoCalibration.hasCaptureCoverage(.call, in: audio, through: lastPlayback - audio.bufferStartSample)
  }

  private static func audiblePlayback(in audio: MeetingAudioWindow, includeHistory: Bool = false) -> [Range<Int>] {
    let history = includeHistory ? audio.playbackHistory : []
    let render = history + (audio.tracks[.call] ?? [])
    let origin = audio.bufferStartSample - history.count
    return stride(from: 0, to: render.count, by: renderBlockSamples).compactMap { start in
      let end = min(start + renderBlockSamples, render.count)
      guard vDSP.sumOfSquares(render[start..<end]) >= renderPowerFloor * Float(end - start) else { return nil }
      return (origin + start)..<(origin + end)
    }
  }
}
