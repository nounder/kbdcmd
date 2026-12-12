import Accelerate
import Foundation
import MeetingEchoDSP

enum MeetingEchoSuppressor {
  static let historyLength = 5 * ParakeetConstants.sampleRate / 4
  private static let usualHistoryLength = 3 * ParakeetConstants.sampleRate / 4
  private static let delayDriftTolerance = ParakeetConstants.sampleRate / 1_000
  private static let maxDriftAdjustment = 3 * delayDriftTolerance
  private static let preferredDelayRadius = 12 * delayDriftTolerance
  private static let lookahead = ParakeetConstants.sampleRate / 40
  private static let blockLength = ParakeetConstants.sampleRate / 5
  private static let decimation = 4
  private static let averagingFilter = [Float](repeating: 1 / Float(decimation), count: decimation)
  private static let minimumCorrelation: Float = 0.74
  private static let adaptivePathCorrelation: Float = 0.42
  private static let confirmedPathCorrelation: Float = 0.25
  private static let calibratedPathCorrelation: Float = 0.08
  private static let minimumMeanSquare: Float = 0.000_000_1

  private struct Echo {
    let offset: Int
    var gain: Float
    let energy: Float
    let correlation: Float
  }

  private struct DelayMatch {
    let sample: Int
    let offset: Int
    let gain: Float
  }

  struct DiagnosticMatch {
    let sample: Int
    let delay: Int
    let gain: Double
    let correlation: Double
  }

  static func diagnosticMatches(
    _ microphone: [Float], playback: [Float], history: [Float]
  ) -> [DiagnosticMatch] {
    let tail = history.suffix(historyLength)
    let reference = Array(repeating: Float(0), count: historyLength - tail.count)
      + tail + playback + Array(repeating: Float(0), count: lookahead)
    let coarseReference = downsample(reference[...])
    let energy = prefixEnergy(coarseReference)
    return stride(from: 0, to: microphone.count, by: blockLength).compactMap { start in
      let end = min(start + blockLength, microphone.count)
      guard end - start >= blockLength / 2,
        let echo = estimate(
          microphone[start..<end], reference: reference, coarseReference: coarseReference,
          energy: energy, blockStart: start, searchLength: historyLength,
          threshold: 0.5, coarseThreshold: 0.35, rejectAmbiguousPeak: true)
      else { return nil }
      let delay = historyLength - (echo.offset - start)
      guard (-lookahead...historyLength).contains(delay) else { return nil }
      return DiagnosticMatch(sample: (start + end) / 2, delay: delay,
        gain: Double(echo.gain), correlation: Double(echo.correlation))
    }
  }

  static func suppress(
    _ microphone: ArraySlice<Float>, playback: [Float], history: [Float],
    microphoneHistory: [Float] = [], preferredDelaySamples: Int? = nil
  ) -> [Float] {
    var cleaned = suppressAutomatically(microphone, playback: playback, history: history,
      microphoneHistory: microphoneHistory)
    if let preferredDelaySamples, supportsPreferredDelay(preferredDelaySamples) {
      subtractCalibratedEcho(microphone, from: &cleaned, playback: playback, history: history,
        preferredDelay: preferredDelaySamples)
    }
    return cleaned
  }

  static func supportsPreferredDelay(_ delay: Int) -> Bool {
    (-lookahead...historyLength).contains(delay)
  }

  private static func suppressAutomatically(
    _ microphone: ArraySlice<Float>, playback: [Float], history: [Float], microphoneHistory: [Float]
  ) -> [Float] {
    let usual = cancel(microphone, playback: playback, history: history,
      microphoneHistory: microphoneHistory, searchLength: usualHistoryLength)
    // Retry with more history only when the usual search found no reliable
    // path and the window contains enough audio for a late echo to be present.
    guard !usual.hasPath, history.count + microphone.count > usualHistoryLength else { return usual.samples }
    let extended = cancel(microphone, playback: playback, history: history,
      microphoneHistory: microphoneHistory, searchLength: historyLength)
    return extended.hasPath ? extended.samples : usual.samples
  }

  private static func subtractCalibratedEcho(
    _ microphone: ArraySlice<Float>, from cleaned: inout [Float], playback: [Float], history: [Float],
    preferredDelay: Int
  ) {
    let tail = history.suffix(historyLength)
    let reference = Array(repeating: Float(0), count: historyLength - tail.count)
      + tail + playback + Array(repeating: Float(0), count: lookahead)
    let expectedOffset = historyLength - preferredDelay
    let matches: [(block: Range<Int>, echo: Echo)] = stride(from: 0, to: microphone.count, by: blockLength)
      .compactMap { start in
        let block = start..<min(start + blockLength, microphone.count)
        guard block.count >= blockLength / 2,
          let echo = refine(microphone.dropFirst(start).prefix(block.count), reference: reference,
            start: start + expectedOffset, radius: preferredDelayRadius, threshold: 0.5,
            rejectAmbiguousPeak: true),
          (0...historyLength + lookahead).contains(echo.offset - start)
        else { return nil }
        return (block, echo)
      }
    let observations = matches.map { block, echo in
      DelayMatch(sample: block.lowerBound + block.count / 2, offset: echo.offset - block.lowerBound, gain: echo.gain)
    }
    guard let offset = confirmedAdaptiveOffset(in: observations, tolerance: maxDriftAdjustment) else { return }
    let nearby = matches.filter { abs($0.echo.offset - $0.block.lowerBound - offset) <= maxDriftAdjustment }
    guard let liveGain = stableGain(from: nearby.map(\.echo.gain)) else { return }

    // Keep the automatic result. Only subtract the coherent residue at a
    // confirmed live lag. The hint supplies timing, and gain comes from the
    // current signal and is checked separately in every block.
    for (block, rawEcho) in nearby where gainMatches(rawEcho.gain, liveGain) {
      var residual = cleaned[block]
      guard let echo = refine(residual, reference: reference, start: rawEcho.offset,
        radius: 0, threshold: confirmedPathCorrelation), echo.gain.sign == rawEcho.gain.sign,
        abs(echo.gain) <= 1.35 * abs(rawEcho.gain)
      else { continue }
      subtract(echo, from: &residual, reference: reference)
      cleaned.replaceSubrange(block, with: residual)
    }
  }

  private static func cancel(
    _ microphone: ArraySlice<Float>, playback: [Float], history: [Float],
    microphoneHistory: [Float], searchLength: Int
  ) -> (samples: [Float], hasPath: Bool) {
    var cleaned = Array(microphone)
    guard !cleaned.isEmpty else { return (cleaned, false) }

    let tail = history.suffix(searchLength)
    let reference = Array(repeating: Float(0), count: searchLength - tail.count)
      + tail + playback + Array(repeating: Float(0), count: lookahead)
    guard reference.contains(where: { abs($0) > 0.000_3 }) else { return (cleaned, false) }

    let coarseReference = downsample(reference[...])
    let energy = prefixEnergy(coarseReference)

    let blocks = stride(from: 0, to: cleaned.count, by: blockLength)
      .map { $0..<min($0 + blockLength, cleaned.count) }
      .filter { $0.count >= blockLength / 4 }
    var delayVotes: [Int: Int] = [:]
    var directGains: [Int: [Float]] = [:]
    var delayMatches: [DelayMatch] = []
    for block in blocks {
      let start = block.lowerBound
      guard let direct = estimate(
        cleaned[block], reference: reference, coarseReference: coarseReference,
        energy: energy, blockStart: start, searchLength: searchLength,
        threshold: adaptivePathCorrelation, coarseThreshold: 0.32)
      else { continue }
      let offset = direct.offset - start
      delayMatches.append(DelayMatch(sample: start + block.count / 2, offset: offset, gain: direct.gain))
      // Comparable room reflections can hide the strongest path. Save
      // weaker matches for the adaptive filter without subtracting them here.
      guard direct.correlation >= minimumCorrelation else { continue }
      delayVotes[offset, default: 0] += 1
      directGains[offset, default: []].append(direct.gain)
      subtract(direct, from: &cleaned[block], reference: reference)

      // Fit a second path against the residual, then solve for both gains
      // together so a reflection doesn't bias the direct path's estimate.
      if let reflection = estimate(
        cleaned[block], reference: reference, coarseReference: coarseReference,
        energy: energy, blockStart: start, searchLength: searchLength),
        correctReflection(reflection, direct: direct, in: &cleaned[block], reference: reference)
      {
        delayVotes[reflection.offset - start, default: 0] += 1
      }
    }

    // Reuse delays confirmed in more than one block so we can resolve short
    // onsets and recover weaker echoes under speech on the microphone track.
    let confirmedOffsets = delayVotes.filter { $0.value >= 2 }.sorted {
      if $0.value == $1.value { return $0.key > $1.key }
      return $0.value > $1.value
    }.prefix(2).map(\.key)
    let adaptiveOffset: Int?
    if let primary = confirmedOffsets.first {
      let calibratedGain = stableGain(from: directGains[primary, default: []])
      for block in blocks {
        var candidate = microphone.dropFirst(block.lowerBound).prefix(block.count)
        guard var direct = refine(
          candidate, reference: reference, start: block.lowerBound + primary,
          radius: 0, threshold: calibratedGain == nil ? confirmedPathCorrelation : calibratedPathCorrelation)
        else { continue }
        if direct.correlation < confirmedPathCorrelation {
          // Local speech can mask a real echo. Reuse a measured gain only
          // when this block still agrees with the calibrated playback path.
          guard let calibratedGain, gainMatches(direct.gain, calibratedGain) else { continue }
          direct.gain = calibratedGain
        }
        subtract(direct, from: &candidate, reference: reference)
        if let secondary = confirmedOffsets.dropFirst().first,
          let reflection = refine(
            candidate, reference: reference, start: block.lowerBound + secondary,
            radius: 0, threshold: confirmedPathCorrelation)
        {
          _ = correctReflection(reflection, direct: direct, in: &candidate, reference: reference)
        }
        if vDSP.sumOfSquares(candidate) < vDSP.sumOfSquares(cleaned[block]) {
          cleaned.replaceSubrange(block, with: candidate)
        }
      }

      // Strongly correlated playback with energy left after subtraction is
      // typical of room reflections. Use a longer echo filter for that case.
      // Preserve the lightweight path for clean inputs and simple loopback.
      let residualBlocks = blocks.count { block in
        let input = microphone.dropFirst(block.lowerBound).prefix(block.count)
        let inputEnergy = vDSP.sumOfSquares(input)
        return inputEnergy > Float(block.count) * minimumMeanSquare
          && (0.02...0.45).contains(vDSP.sumOfSquares(cleaned[block]) / inputEnergy)
      }
      adaptiveOffset = residualBlocks >= 3 ? primary : nil
    } else {
      // A repeated lag and gain can establish an echo path even when none
      // of the individual reflections is strong enough for direct subtraction.
      adaptiveOffset = confirmedAdaptiveOffset(in: delayMatches)
    }
    if let adaptiveOffset {
      let adjustments = driftAdjustments(from: delayMatches, around: adaptiveOffset, blocks: blocks)
      if !adjustments.isEmpty, confirmedOffsets.isEmpty {
        // The moving delay is corroborated by the reference, but the
        // individual paths are weak. Subtract the matching waveforms to
        // avoid applying broadband attenuation to possible local speech.
        cancelDriftingEcho(microphone, in: &cleaned, reference: reference, coarseReference: coarseReference,
          energy: energy, blocks: blocks, offset: adaptiveOffset, adjustments: adjustments)
        return (cleaned, true)
      }
      if let adaptive = adaptiveCancellation(
        microphone, playback: playback, history: tail, microphoneHistory: microphoneHistory,
        delay: searchLength - adaptiveOffset, adjustments: adjustments)
      {
        return (adaptive, true)
      }
    }
    return (cleaned, !confirmedOffsets.isEmpty)
  }

  private static func confirmedAdaptiveOffset(in matches: [DelayMatch], tolerance: Int = delayDriftTolerance) -> Int? {
    let candidates = Dictionary(grouping: matches, by: \.offset).mapValues { $0.map(\.gain) }
    let offsets = candidates.keys.sorted(by: >)
    var best: Int?
    var mostVotes = 2
    for offset in offsets {
      // Recording and playback clocks can move the same acoustic path by
      // a few samples. Count a narrow band of lags with comparable gain.
      let gains = ((offset - tolerance)...(offset + tolerance))
        .flatMap { candidates[$0, default: []] }
      guard gains.count > mostVotes, let gain = stableGain(from: gains),
        candidates[offset, default: []].contains(where: { gainMatches($0, gain) })
      else { continue }
      let votes = gains.count { gainMatches($0, gain) }
      guard votes > mostVotes else { continue }
      mostVotes = votes
      best = offset
    }
    return best
  }

  private static func driftAdjustments(
    from matches: [DelayMatch], around offset: Int, blocks: [Range<Int>]
  ) -> [(sample: Int, shift: Int)] {
    let nearby = matches.filter { abs($0.offset - offset) <= maxDriftAdjustment }
    guard let gain = stableGain(from: nearby.map(\.gain)) else { return [] }
    let consistent = nearby.filter { gainMatches($0.gain, gain) }
    // Only track a changing delay when several blocks agree on the same
    // path and the movement exceeds the coarse search's timing resolution.
    // Small shifts in correlation peaks can occur even for a fixed path.
    let offsets = consistent.map(\.offset)
    guard consistent.count >= 5, let firstOffset = offsets.min(), let lastOffset = offsets.max(),
      lastOffset - firstOffset >= 2 * decimation,
      zip(consistent, consistent.dropFirst()).allSatisfy({ previous, next in
        abs(previous.offset - next.offset) * blockLength <= 8 * (next.sample - previous.sample)
      })
    else { return [] }
    var lowerIndex = 0
    return blocks.map { block in
      let sample = block.lowerBound + block.count / 2
      while lowerIndex + 1 < consistent.count - 1 && consistent[lowerIndex + 1].sample < sample {
        lowerIndex += 1
      }
      let lower = consistent[lowerIndex]
      let upper = consistent[lowerIndex + 1]
      // Fill gaps between confirmed points. The end points bound the
      // adjustment when speech or silence makes the estimate unreliable.
      let fraction = Float(sample - lower.sample) / Float(upper.sample - lower.sample)
      let shift = Float(upper.offset - lower.offset) * min(1, max(0, fraction))
      return (sample, offset - lower.offset - Int(shift.rounded()))
    }
  }

  private static func cancelDriftingEcho(
    _ microphone: ArraySlice<Float>, in cleaned: inout [Float],
    reference: [Float], coarseReference: [Float], energy: [Float],
    blocks: [Range<Int>], offset: Int, adjustments: [(sample: Int, shift: Int)]
  ) {
    for (block, adjustment) in zip(blocks, adjustments) {
      let aligned = block.lowerBound + offset - adjustment.shift
      var residual = microphone.dropFirst(block.lowerBound).prefix(block.count)
      guard let direct = refine(residual, reference: reference, start: aligned,
        radius: decimation, threshold: adaptivePathCorrelation)
      else { continue }
      subtract(direct, from: &residual, reference: reference)
      // Reuse the echo path to bound where a reflection can occur.
      let start = max(0, aligned - blockLength) / decimation
      let searchLength = aligned + lookahead - start * decimation
      for _ in 0..<3 {
        guard let match = coarseMatch(downsample(residual), reference: coarseReference, energy: energy,
          start: start, threshold: confirmedPathCorrelation, searchLength: searchLength),
          let reflection = refine(residual, reference: reference, start: match * decimation,
            threshold: confirmedPathCorrelation)
        else { break }
        subtract(reflection, from: &residual, reference: reference)
      }
      if vDSP.sumOfSquares(residual) < vDSP.sumOfSquares(cleaned[block]) {
        cleaned.replaceSubrange(block, with: residual)
      }
    }
  }

  private static func stableGain(from gains: [Float]) -> Float? {
    let sorted = gains.sorted()
    guard sorted.count >= 2 else { return nil }
    let median = sorted[sorted.count / 2]
    return sorted.count { gainMatches($0, median) } > sorted.count / 2 ? median : nil
  }

  private static func gainMatches(_ measured: Float, _ expected: Float) -> Bool {
    (0.65...1.35).contains(measured / expected)
  }

  private static func adaptiveCancellation(
    _ microphone: ArraySlice<Float>, playback: [Float], history: ArraySlice<Float>,
    microphoneHistory: [Float], delay: Int, adjustments: [(sample: Int, shift: Int)]
  ) -> [Float]? {
    let micTail = microphoneHistory.suffix(history.count)
    let input = Array(repeating: Float(0), count: history.count - micTail.count) + micTail + microphone
    let speaker = playback.prefix(microphone.count)
    var reference = Array(history) + speaker
      + Array(repeating: Float(0), count: microphone.count - speaker.count)
    // Align long render delays while leaving room for paths arriving ahead
    // of the strongest reflection and for the DSP's lookahead.
    let shift = min(reference.count, max(0, delay - 2 * lookahead))
    if let first = adjustments.first {
      var adjusted = [Float](repeating: 0, count: reference.count)
      var current = first
      var next = 1
      for position in adjusted.indices {
        let sample = position - history.count - lookahead
        if next < adjustments.count,
          sample >= (current.sample + adjustments[next].sample) / 2
        {
          current = adjustments[next]
          next += 1
        }
        let source = position - shift - current.shift
        if reference.indices.contains(source) { adjusted[position] = reference[source] }
      }
      reference = adjusted
    } else if shift > 0 {
      reference = Array(repeating: 0, count: shift) + reference.dropLast(shift)
    }
    var output = Array(repeating: Float(0), count: input.count)
    guard let count = Int32(exactly: input.count),
      kbdcmd_reduce_meeting_echo(input, reference, count, &output)
    else { return nil }
    return Array(output.dropFirst(history.count))
  }

  private static func subtract(_ echo: Echo, from samples: inout ArraySlice<Float>, reference: [Float]) {
    for (offset, index) in samples.indices.enumerated() {
      samples[index] -= echo.gain * reference[echo.offset + offset]
    }
  }

  private static func estimate(
    _ samples: ArraySlice<Float>, reference: [Float], coarseReference: [Float],
    energy: [Float], blockStart: Int, searchLength: Int, threshold: Float = minimumCorrelation,
    coarseThreshold: Float = 0.6, rejectAmbiguousPeak: Bool = false
  ) -> Echo? {
    guard let match = coarseMatch(
      downsample(samples), reference: coarseReference, energy: energy, start: blockStart / decimation,
      threshold: coarseThreshold, searchLength: searchLength + lookahead, rejectAmbiguousPeak: rejectAmbiguousPeak)
    else { return nil }
    return refine(samples, reference: reference, start: match * decimation, threshold: threshold)
  }

  private static func correctReflection(
    _ reflection: Echo, direct: Echo, in samples: inout ArraySlice<Float>, reference: [Float]
  ) -> Bool {
    var cross: Float = 0
    reference.withUnsafeBufferPointer { buffer in
      let render = buffer.baseAddress!
      vDSP_dotpr(render + direct.offset, 1, render + reflection.offset, 1, &cross,
        vDSP_Length(samples.count))
    }
    let independence = 1 - cross * cross / (direct.energy * reflection.energy)
    // Similar offsets can give an ill-conditioned fit.
    guard independence > 0.2 else { return false }
    let reflectedGain = reflection.gain / independence
    let directCorrection = reflectedGain * cross / direct.energy
    for (offset, index) in samples.indices.enumerated() {
      samples[index] += directCorrection * reference[direct.offset + offset]
        - reflectedGain * reference[reflection.offset + offset]
    }
    return true
  }

  private static func downsample(_ samples: ArraySlice<Float>) -> [Float] {
    var reduced = [Float](repeating: 0, count: samples.count / decimation)
    guard !reduced.isEmpty else { return reduced }
    samples.withUnsafeBufferPointer { input in
      vDSP_desamp(input.baseAddress!, vDSP_Stride(decimation), averagingFilter,
        &reduced, vDSP_Length(reduced.count), vDSP_Length(decimation))
    }
    return reduced
  }

  private static func coarseMatch(
    _ microphone: [Float], reference: [Float], energy: [Float], start: Int, threshold: Float,
    searchLength: Int, rejectAmbiguousPeak: Bool = false
  ) -> Int? {
    let count = microphone.count
    var micEnergy: Float = 0
    vDSP_svesq(microphone, 1, &micEnergy, vDSP_Length(count))
    let energyFloor = Float(count) * minimumMeanSquare
    guard micEnergy > energyFloor else { return nil }

    let offsets = min(
      searchLength / decimation + 1, reference.count - start - count + 1)
    guard offsets > 0 else { return nil }
    var dotProducts = [Float](repeating: 0, count: offsets)
    reference.withUnsafeBufferPointer { buffer in
      vDSP_conv(buffer.baseAddress! + start, 1, microphone, 1, &dotProducts, 1,
        vDSP_Length(offsets), vDSP_Length(count))
    }

    var bestOffset: Int?
    // The full-resolution refinement makes the final decision.
    var bestScore = threshold
    for (offset, dot) in dotProducts.enumerated() {
      let index = start + offset
      let referenceEnergy = energy[index + count] - energy[index]
      guard referenceEnergy > energyFloor else { continue }
      let score = abs(dot) / sqrt(micEnergy * referenceEnergy)
      if score > bestScore {
        bestScore = score
        bestOffset = index
      }
    }
    if rejectAmbiguousPeak, let bestOffset {
      // Repeating material can correlate equally at different lags. A test
      // should report uncertainty when it cannot distinguish these peaks.
      let separation = 4 * delayDriftTolerance / decimation
      let alternative = dotProducts.enumerated().contains { offset, dot in
        let index = start + offset
        guard abs(bestOffset - index) > separation else { return false }
        let renderEnergy = energy[index + count] - energy[index]
        return renderEnergy > energyFloor && abs(dot) >= bestScore * 0.98 * sqrt(micEnergy * renderEnergy)
      }
      if alternative { return nil }
    }
    return bestOffset
  }

  private static func prefixEnergy(_ samples: [Float]) -> [Float] {
    var energy = [Float](repeating: 0, count: samples.count + 1)
    for (index, sample) in samples.enumerated() {
      energy[index + 1] = energy[index] + sample * sample
    }
    return energy
  }

  private static func refine(
    _ microphone: ArraySlice<Float>, reference: [Float], start: Int, radius: Int = decimation,
    threshold: Float = minimumCorrelation, rejectAmbiguousPeak: Bool = false
  ) -> Echo? {
    let count = microphone.count
    return microphone.withUnsafeBufferPointer { mic in
      reference.withUnsafeBufferPointer { render in
        var micEnergy: Float = 0
        vDSP_svesq(mic.baseAddress!, 1, &micEnergy, vDSP_Length(count))
        let energyFloor = Float(count) * minimumMeanSquare
        guard micEnergy > energyFloor else { return nil }

        var best: Echo?
        var bestScore = threshold
        let first = max(0, start - radius)
        let last = min(reference.count - count, start + radius)
        guard first <= last else { return nil }
        var candidates: [(offset: Int, score: Float)] = []
        for offset in first...last {
          let playback = render.baseAddress! + offset
          var renderEnergy: Float = 0
          vDSP_svesq(playback, 1, &renderEnergy, vDSP_Length(count))
          guard renderEnergy > energyFloor else { continue }
          var dot: Float = 0
          vDSP_dotpr(mic.baseAddress!, 1, playback, 1, &dot, vDSP_Length(count))
          let score = abs(dot) / sqrt(micEnergy * renderEnergy)
          if rejectAmbiguousPeak && score > threshold { candidates.append((offset, score)) }
          if score > bestScore {
            bestScore = score
            best = Echo(offset: offset, gain: dot / renderEnergy, energy: renderEnergy, correlation: score)
          }
        }
        if let best, candidates.contains(where: {
          abs(best.offset - $0.offset) > 4 * delayDriftTolerance && $0.score >= 0.98 * bestScore
        }) {
          return nil
        }
        return best
      }
    }
  }
}
