import Accelerate
import Foundation
import MeetingEchoDSP

enum MeetingEchoSuppressor {
  static let historyLength = ParakeetConstants.sampleRate / 4
  private static let lookahead = ParakeetConstants.sampleRate / 40
  private static let blockLength = ParakeetConstants.sampleRate / 5
  private static let decimation = 4
  private static let averagingFilter = [Float](repeating: 1 / Float(decimation), count: decimation)
  private static let minimumCorrelation: Float = 0.74
  private static let confirmedPathCorrelation: Float = 0.25
  private static let minimumMeanSquare: Float = 0.000_000_1

  private struct Echo {
    let offset: Int
    let gain: Float
    let energy: Float
  }

  static func suppress(
    _ microphone: ArraySlice<Float>, playback: [Float], history: [Float],
    microphoneHistory: [Float] = []
  ) -> [Float] {
    var cleaned = Array(microphone)
    guard !cleaned.isEmpty else { return cleaned }

    let tail = history.suffix(historyLength)
    let reference = Array(repeating: Float(0), count: historyLength - tail.count)
      + tail + playback + Array(repeating: Float(0), count: lookahead)
    guard reference.contains(where: { abs($0) > 0.000_3 }) else { return cleaned }

    let coarseReference = downsample(reference[...])
    var energy = [Float](repeating: 0, count: coarseReference.count + 1)
    for (index, sample) in coarseReference.enumerated() {
      energy[index + 1] = energy[index] + sample * sample
    }

    let blocks = stride(from: 0, to: cleaned.count, by: blockLength)
      .map { $0..<min($0 + blockLength, cleaned.count) }
      .filter { $0.count >= blockLength / 4 }
    var delayVotes: [Int: Int] = [:]
    for block in blocks {
      let start = block.lowerBound
      guard let direct = estimate(
        cleaned[block], reference: reference, coarseReference: coarseReference,
        energy: energy, blockStart: start)
      else { continue }
      delayVotes[direct.offset - start, default: 0] += 1
      subtract(direct, from: &cleaned[block], reference: reference)

      // Fit a second path against the residual, then solve for both gains
      // together so a reflection doesn't bias the direct path's estimate.
      if let reflection = estimate(
        cleaned[block], reference: reference, coarseReference: coarseReference,
        energy: energy, blockStart: start),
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
    if let primary = confirmedOffsets.first {
      for block in blocks {
        var candidate = microphone.dropFirst(block.lowerBound).prefix(block.count)
        guard let direct = refine(
          candidate, reference: reference, start: block.lowerBound + primary,
          radius: 0, threshold: confirmedPathCorrelation)
        else { continue }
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
      if residualBlocks >= 3, let adaptive = adaptiveCancellation(
        microphone, playback: playback, history: tail, microphoneHistory: microphoneHistory)
      {
        return adaptive
      }
    }
    return cleaned
  }

  private static func adaptiveCancellation(
    _ microphone: ArraySlice<Float>, playback: [Float], history: ArraySlice<Float>,
    microphoneHistory: [Float]
  ) -> [Float]? {
    let micTail = microphoneHistory.suffix(history.count)
    let input = Array(repeating: Float(0), count: history.count - micTail.count) + micTail + microphone
    let speaker = playback.prefix(microphone.count)
    let reference = Array(history) + speaker
      + Array(repeating: Float(0), count: microphone.count - speaker.count)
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
    energy: [Float], blockStart: Int
  ) -> Echo? {
    guard let match = coarseMatch(
      downsample(samples), reference: coarseReference, energy: energy, start: blockStart / decimation)
    else { return nil }
    return refine(samples, reference: reference, start: match * decimation)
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
    _ microphone: [Float], reference: [Float], energy: [Float], start: Int
  ) -> Int? {
    let count = microphone.count
    var micEnergy: Float = 0
    vDSP_svesq(microphone, 1, &micEnergy, vDSP_Length(count))
    let energyFloor = Float(count) * minimumMeanSquare
    guard micEnergy > energyFloor else { return nil }

    let offsets = min(
      (historyLength + lookahead) / decimation + 1, reference.count - start - count + 1)
    guard offsets > 0 else { return nil }
    var dotProducts = [Float](repeating: 0, count: offsets)
    reference.withUnsafeBufferPointer { buffer in
      vDSP_conv(buffer.baseAddress! + start, 1, microphone, 1, &dotProducts, 1,
        vDSP_Length(offsets), vDSP_Length(count))
    }

    var bestOffset: Int?
    // The full-resolution refinement makes the final decision.
    var bestScore: Float = 0.6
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
    return bestOffset
  }

  private static func refine(
    _ microphone: ArraySlice<Float>, reference: [Float], start: Int, radius: Int = decimation,
    threshold: Float = minimumCorrelation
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
        for offset in first...last {
          let playback = render.baseAddress! + offset
          var renderEnergy: Float = 0
          vDSP_svesq(playback, 1, &renderEnergy, vDSP_Length(count))
          guard renderEnergy > energyFloor else { continue }
          var dot: Float = 0
          vDSP_dotpr(mic.baseAddress!, 1, playback, 1, &dot, vDSP_Length(count))
          let score = abs(dot) / sqrt(micEnergy * renderEnergy)
          if score > bestScore {
            bestScore = score
            best = Echo(offset: offset, gain: dot / renderEnergy, energy: renderEnergy)
          }
        }
        return best
      }
    }
  }
}
