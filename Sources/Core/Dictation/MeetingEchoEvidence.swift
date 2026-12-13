import Accelerate
import Foundation

/// Checks whether audio behind a microphone hypothesis still supports local
/// speech after echo cleanup. Unknown evidence leaves the text matcher in charge.
struct MeetingEchoEvidence {
  enum Attribution: Equatable {
    case echo, localSpeech, unknown
  }

  private static let rate = ParakeetConstants.sampleRate
  private static let frameLength = ParakeetConstants.samplesPerEncoderFrame
  private static let pathTolerance = 3 * rate / 1_000
  private static let quietPower: Float = 0.000_000_32 // Approximately −65 dBFS.
  private static let localSpeechPower: Float = 0.000_004 // Approximately −54 dBFS.

  let audio: MeetingAudioWindow
  let cleanedMicrophone: [Float]
  let preferredDelaySamples: Int?

  /// Decoding a nearly silent echo can produce entire invented utterances.
  /// Require at least 20 dB of cleanup, a stable echo path, and no independent
  /// speech even within half a timing frame (40 ms).
  func containsOnlyPlaybackResidue(through cut: Int) -> Bool {
    guard !Task.isCancelled, cut > 0, cut <= audio.frameCount,
      let microphone = audio.tracks[.microphone], let playback = audio.tracks[.call],
      microphone.count == audio.frameCount, playback.count == audio.frameCount,
      cleanedMicrophone.count == audio.frameCount
    else { return false }
    let remaining = vDSP.sumOfSquares(cleanedMicrophone[..<cut])
    guard remaining <= Self.localSpeechPower * Float(cut),
      100 * remaining <= vDSP.sumOfSquares(microphone[..<cut]),
      let path = confirmedPath(microphone, playback: playback)
    else { return false }

    let reference = audio.playbackHistory + playback
    let hop = Self.frameLength / 2
    for start in stride(from: 0, to: cut, by: hop) {
      let range = start..<min(start + hop, cut)
      let cleaned = cleanedMicrophone[range]
      let floor = Self.quietPower * Float(range.count)
      // Cleanup can spread some energy into adjacent silent frames.
      if vDSP.sumOfSquares(cleaned) <= floor || vDSP.sumOfSquares(microphone[range]) <= floor { continue }
      let match = path.min { abs($0.sample - start) < abs($1.sample - start) }!
      let offset = audio.playbackHistory.count + start - match.delay
      guard offset >= 0, offset + range.count <= reference.count else { return false }
      let frame = Self.evaluate(
        raw: microphone[range], cleaned: cleaned, render: reference[offset..<(offset + range.count)],
        echoGain: Float(match.gain), checkingResidue: true)
      guard frame == .echo || frame == .quiet else { return false }
    }
    return true
  }

  func classify(_ words: [MeetingTranscriptLine.Word]) -> [Attribution] {
    guard !words.isEmpty, !Task.isCancelled,
      let microphone = audio.tracks[.microphone], let playback = audio.tracks[.call],
      microphone.count == audio.frameCount, playback.count == audio.frameCount,
      cleanedMicrophone.count == audio.frameCount,
      let path = confirmedPath(microphone, playback: playback)
    else { return Array(repeating: .unknown, count: words.count) }

    let reference = audio.playbackHistory + playback
    let historyCount = audio.playbackHistory.count
    let evidence = stride(from: 0, to: microphone.count, by: Self.frameLength).map { start in
      let nearest = path.min { abs($0.sample - start) < abs($1.sample - start) }!
      let range = start..<min(start + Self.frameLength, microphone.count)
      let referenceStart = start + historyCount - nearest.delay
      guard referenceStart >= 0, referenceStart + range.count <= reference.count else { return Frame.unknown }
      return Self.evaluate(
        raw: microphone[range], cleaned: cleanedMicrophone[range],
        render: reference[referenceStart..<(referenceStart + range.count)], echoGain: Float(nearest.gain))
    }

    return words.map { word in
      guard evidence.indices.contains(word.frame), word.lastFrame >= word.frame else { return .unknown }
      let end = min(word.lastFrame, evidence.count - 1)
      let spoken = evidence[word.frame...end]
      if spoken.contains(.localSpeech) { return .localSpeech }
      let nearby = evidence[max(0, word.frame - 1)...min(evidence.count - 1, end + 1)]
      // Nearby independent speech makes acoustic suppression uncertain. It
      // cannot explain a word stamped before the speaker started their reply.
      guard !nearby.contains(.localSpeech) else { return .unknown }
      let echoFrames = spoken.count { $0 == .echo }
      if echoFrames > 0, spoken.allSatisfy({ $0 == .echo || $0 == .quiet }) { return .echo }
      // ASR timestamps may precede the actual sound. Quiet gaps next to
      // confirmed echo can support rejecting an otherwise unresolved word.
      if spoken.allSatisfy({ $0 == .quiet }) {
        let before = evidence[max(0, word.frame - 3)..<word.frame].reversed()
        let after = evidence[(end + 1)..<min(evidence.count, end + 4)]
        if before.first(where: { $0 != .quiet }) == .echo
          || after.first(where: { $0 != .quiet }) == .echo
        {
          return .echo
        }
      }
      return .unknown
    }
  }

  private enum Frame {
    case echo, quiet, localSpeech, unknown
  }

  private func confirmedPath(_ microphone: [Float], playback: [Float]) -> [MeetingEchoSuppressor.DiagnosticMatch]? {
    let matches = MeetingEchoSuppressor.diagnosticMatches(microphone, playback: playback, history: audio.playbackHistory)
    guard matches.count >= 3, !Task.isCancelled else { return nil }

    func agreeing(with match: MeetingEchoSuppressor.DiagnosticMatch) -> [MeetingEchoSuppressor.DiagnosticMatch] {
      matches.filter {
        abs($0.delay - match.delay) <= Self.pathTolerance &&
          (0.5...2).contains($0.gain / match.gain)
      }
    }

    var strongest: [MeetingEchoSuppressor.DiagnosticMatch] = []
    for match in matches {
      let group = agreeing(with: match)
      if let preferredDelaySamples, abs(match.delay - preferredDelaySamples) <= Self.pathTolerance, group.count >= 3 {
        return group
      }
      if group.count > strongest.count { strongest = group }
    }
    return strongest.count >= 3 ? strongest : nil
  }

  private static func evaluate(
    raw: ArraySlice<Float>, cleaned: ArraySlice<Float>, render: ArraySlice<Float>, echoGain: Float,
    checkingResidue: Bool = false
  ) -> Frame {
    let energyFloor = quietPower * Float(raw.count)
    let rawEnergy = vDSP.sumOfSquares(raw)
    let cleanEnergy = vDSP.sumOfSquares(cleaned)
    let renderEnergy = vDSP.sumOfSquares(render)
    guard rawEnergy.isFinite, cleanEnergy.isFinite, renderEnergy.isFinite,
      !raw.contains(where: { abs($0) >= 0.999 })
    else { return .unknown }

    if rawEnergy <= energyFloor, cleanEnergy <= energyFloor { return .quiet }
    let speechFloor = localSpeechPower * Float(raw.count)
    guard renderEnergy > energyFloor, rawEnergy > energyFloor else {
      return rawEnergy >= speechFloor && cleanEnergy >= speechFloor ? .localSpeech : .unknown
    }
    let dot = vDSP.dot(raw, render)
    let measuredGain = dot / renderEnergy
    let rawCoherence = dot * measuredGain / rawEnergy
    let cleanDot = vDSP.dot(cleaned, render)
    let independentClean = max(0, cleanEnergy - cleanDot * cleanDot / renderEnergy)
    let independentRaw = max(0, rawEnergy * (1 - rawCoherence))

    // A reply can be much quieter than playback, but should still leave
    // energy in the enhanced microphone that the aligned reference cannot explain.
    // Test whether the independent energy in the cleaner's output was
    // already present in the input, rather than generated by the filter.
    let independentCross = vDSP.dot(raw, cleaned) - dot * cleanDot / renderEnergy
    let isIndependentInput = rawCoherence < 0.3
    // Require at least 10 dB of cleanup before treating an echo-dominated
    // input's residual as evidence for an independently spoken word.
    let echoWasAttenuated = 10 * cleanEnergy <= rawEnergy
    // Before skipping recognition of a whole window, even faint independent
    // energy is enough to keep it. A word-level decision needs stronger proof.
    let localFloor = checkingResidue ? energyFloor : speechFloor
    if independentClean >= localFloor, independentClean >= cleanEnergy * 0.8,
      independentRaw >= localFloor,
      independentCross >= 0.65 * sqrt(independentRaw * independentClean),
      checkingResidue || isIndependentInput || echoWasAttenuated
    {
      return .localSpeech
    }
    if checkingResidue, cleanEnergy < speechFloor { return .quiet }
    guard (0.45...2.2).contains(measuredGain / echoGain), rawCoherence >= 0.38 else {
      return cleanEnergy <= energyFloor && rawEnergy < 4 * energyFloor ? .quiet : .unknown
    }
    if checkingResidue { return .echo }
    // Require both a live playback path and an extremely quiet, attenuated
    // microphone residue. A high raw correlation alone is common in double-talk.
    if cleanEnergy <= 4 * energyFloor, cleanEnergy < 0.01 * rawEnergy { return .echo }
    return .unknown
  }
}
