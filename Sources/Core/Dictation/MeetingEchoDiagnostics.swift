import Foundation

public enum MeetingEchoDiagnostics {
  public struct Report: Sendable {
    public let speaker: TrackLevel
    public let microphone: TrackLevel
    public let echo: EchoEstimate?
    public let microphoneReductionDB: Double?
    public let analyzedSeconds: Double
  }

  public struct TrackLevel: Sendable {
    // Sample count includes time-alignment padding. Packet coverage describes
    // the captured input before silence is inserted to fill gaps.
    public let sampleCount: Int
    public let packetCount: Int?
    public let gapMilliseconds: Double?
    public let rmsDBFS: Double?
    public let peakDBFS: Double?
    public let clippedSamples: Int
    public let hasSignal: Bool
  }

  public struct EchoEstimate: Sendable {
    public let delayMilliseconds: Double
    public let correlation: Double
    public let matchedWindows: Int
    public let estimatedGainDB: Double
    public let delaySpreadMilliseconds: Double?
    public let delayDriftMillisecondsPerSecond: Double?
  }

  private static let sampleRate = Double(ParakeetConstants.sampleRate)
  private static let echoDelayTolerance = 3 * ParakeetConstants.sampleRate / 1_000
  private static let signalFloorDBFS = -65.0

  public static func analyze(_ audio: MeetingAudioWindow) -> Report {
    let speaker = trackLevel(.call, in: audio)
    let microphone = trackLevel(.microphone, in: audio)
    var echo: EchoEstimate?
    var reduction: Double?
    if speaker.hasSignal, microphone.hasSignal, !Task.isCancelled,
      let playback = audio.tracks[.call], let input = audio.tracks[.microphone],
      let inputLevel = microphone.rmsDBFS
    {
      let matches = MeetingEchoSuppressor.diagnosticMatches(input, playback: playback, history: audio.playbackHistory)
      echo = estimateEcho(from: matches)
      if !Task.isCancelled {
        let cleaned = MeetingEchoSuppressor.suppress(input[...], playback: playback, history: audio.playbackHistory,
          microphoneHistory: audio.microphoneHistory)
        let power = cleaned.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(cleaned.count)
        // Use a −120 dBFS floor to express a reduction to digital silence.
        reduction = inputLevel - 10 * log10(max(power, 1e-12))
      }
    }
    return Report(speaker: speaker, microphone: microphone, echo: echo, microphoneReductionDB: reduction,
      analyzedSeconds: Double(audio.frameCount) / sampleRate)
  }

  public static func trackLevel(_ source: MeetingAudioSource, in audio: MeetingAudioWindow) -> TrackLevel {
    let samples = audio.tracks[source] ?? []
    let coverage = audio.coverage[source]
    var power = 0.0
    var peak = 0.0
    var clippedSamples = 0
    for sample in samples {
      let magnitude = abs(Double(sample))
      power += magnitude * magnitude
      peak = max(peak, magnitude)
      if magnitude >= 0.999 { clippedSamples += 1 }
    }
    let rms = power > 0 ? 10 * log10(power / Double(samples.count)) : nil
    return TrackLevel(sampleCount: samples.count, packetCount: coverage?.packetCount,
      gapMilliseconds: coverage.map { milliseconds($0.gapFrames) }, rmsDBFS: rms,
      peakDBFS: peak > 0 ? 20 * log10(peak) : nil, clippedSamples: clippedSamples,
      hasSignal: rms.map { $0 >= signalFloorDBFS } ?? false)
  }

  private static func estimateEcho(from candidates: [MeetingEchoSuppressor.DiagnosticMatch]) -> EchoEstimate? {
    // One window can match a similar sound by chance. Several agreeing
    // windows are needed before attributing microphone audio to playback.
    var best: [MeetingEchoSuppressor.DiagnosticMatch] = []
    var bestCorrelation = 0.0
    for center in candidates {
      let neighbors = candidates.filter {
        abs($0.delay - center.delay) <= echoDelayTolerance && $0.gain.sign == center.gain.sign
      }
      let correlation = neighbors.reduce(0) { $0 + $1.correlation }
      if neighbors.count > best.count || (neighbors.count == best.count && correlation > bestCorrelation) {
        best = neighbors
        bestCorrelation = correlation
      }
    }
    guard best.count >= 3 else { return nil }
    let delays = best.map(\.delay).sorted()
    let medianDelay = Double(delays[(delays.count - 1) / 2] + delays[delays.count / 2]) / 2
    let correlations = best.map(\.correlation).sorted()
    let gains = best.map { abs($0.gain) }.sorted()
    let spread = delays.last.map { milliseconds($0 - delays[0]) }
    return EchoEstimate(delayMilliseconds: medianDelay * 1_000 / sampleRate,
      correlation: min(1, correlations[correlations.count / 2]), matchedWindows: best.count,
      estimatedGainDB: 20 * log10(gains[gains.count / 2]), delaySpreadMilliseconds: best.count >= 4 ? spread : nil,
      delayDriftMillisecondsPerSecond: drift(from: best))
  }

  private static func drift(from matches: [MeetingEchoSuppressor.DiagnosticMatch]) -> Double? {
    guard matches.count >= 8, let first = matches.first, let last = matches.last,
      Double(last.sample - first.sample) >= 2 * sampleRate
    else { return nil }

    let times = matches.map { Double($0.sample - first.sample) / sampleRate }
    let delays = matches.map { Double($0.delay) }
    let count = Double(matches.count)
    let meanTime = times.reduce(0, +) / count
    let meanDelay = delays.reduce(0, +) / count
    var covariance = 0.0
    var timeVariance = 0.0
    var delayVariance = 0.0
    for (time, delay) in zip(times, delays) {
      covariance += (time - meanTime) * (delay - meanDelay)
      timeVariance += (time - meanTime) * (time - meanTime)
      delayVariance += (delay - meanDelay) * (delay - meanDelay)
    }
    guard timeVariance > 0, delayVariance > 0,
      covariance * covariance >= 0.8 * timeVariance * delayVariance
    else { return nil }

    let slope = covariance / timeVariance
    // Require motion beyond the delay search's sample resolution over the
    // observed interval. Otherwise a slope mostly describes peak jitter.
    guard abs(slope * Double(last.sample - first.sample) / sampleRate) >= 8 else { return nil }
    return slope * 1_000 / sampleRate
  }

  private static func milliseconds(_ samples: Int) -> Double {
    Double(samples) * 1_000 / sampleRate
  }
}
