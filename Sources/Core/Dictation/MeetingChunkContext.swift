import Foundation

/// Keeps cleaned audio for the next meeting decode on the same capture timeline.
struct MeetingChunkContext {
  private static let frameSamples = ParakeetConstants.samplesPerEncoderFrame
  static let rightContextSamples = 16 * frameSamples
  private static let leftContextSamples = 16 * frameSamples
  private static let edgeSamples = frameSamples * 3 / 2
  private static let activityBlockSamples = frameSamples / 4
  private static let maximumOnsetDifference = 2 * frameSamples
  private static let minimumSpeechPower: Float = 0.000_002

  private var committedThrough: Int?
  private var history: [MeetingAudioSource: [Float]] = [:]
  private var previousWords: [MeetingAudioSource: SeamWord] = [:]

  fileprivate struct SeamWord {
    let spelling: String
    let startSample: Int
    let endSample: Int
  }

  struct DecodeWindow {
    let samples: [Float]
    fileprivate let leadingFrames: Int
    fileprivate let ownedSamples: Int
    fileprivate let startSample: Int
    fileprivate let previousWord: SeamWord?

    /// Word midpoints choose the owning chunk. Timing remains relative to the
    /// current capture window for echo filtering and speaker attribution.
    func ownedLines(
      _ lines: [MeetingTranscriptLine], normalize: (String) -> String
    ) -> [MeetingTranscriptLine] {
      if leadingFrames == 0 && samples.count == ownedSamples { return lines }
      let frameSamples = MeetingChunkContext.frameSamples
      let leadingSamples = leadingFrames * frameSamples
      let lastOwnedFrame = (ownedSamples - 1) / frameSamples
      var firstOwnedWord = true
      return lines.compactMap { line in
        let owned = line.words.indices.filter { index in
          let word = line.words[index]
          let midpoint = (word.frame + word.lastFrame) * frameSamples / 2 - leadingSamples
          return (0..<ownedSamples).contains(midpoint)
        }
        guard let first = owned.first, let last = owned.last else { return nil }
        var start = first
        if firstOwnedWord, matchesPrevious(line.words[first], leadingSamples: leadingSamples) {
          start += 1
        }
        firstOwnedWord = false
        guard start <= last else { return nil }
        let range = start..<(last + 1)
        if leadingFrames == 0, range.count == line.words.count, line.lastEncoderFrame <= lastOwnedFrame {
          return line
        }
        let words = line.words[range].map { word in
          MeetingTranscriptLine.Word(
            text: word.text, frame: max(0, word.frame - leadingFrames),
            lastFrame: max(0, min(lastOwnedFrame, word.lastFrame - leadingFrames)))
        }
        let text = range.count == line.words.count ? line.text : line.keepingWords(in: range, normalize: normalize).text
        return MeetingTranscriptLine(
          source: line.source, text: text, encoderFrame: words[0].frame, lastEncoderFrame: words[words.count - 1].lastFrame,
          words: words, playbackSpeaker: line.playbackSpeaker)
      }
    }

    private func matchesPrevious(_ word: MeetingTranscriptLine.Word, leadingSamples: Int) -> Bool {
      guard let previousWord, word.spelling == previousWord.spelling else { return false }
      let frameSamples = MeetingChunkContext.frameSamples
      let onset = startSample + word.frame * frameSamples - leadingSamples
      return onset < startSample && onset <= previousWord.endSample - frameSamples
        && abs(onset - previousWord.startSample) <= MeetingChunkContext.maximumOnsetDifference
    }
  }

  func decodeWindow(
    _ track: [Float], source: MeetingAudioSource, startSample: Int, cut: Int
  ) -> DecodeWindow {
    let owned = min(max(cut, 0), track.count, ParakeetConstants.maxModelSamples)
    let previous = committedThrough == startSample ? history[source, default: []] : []
    let remaining = ParakeetConstants.maxModelSamples - owned
    let startsInSpeech = Self.hasSpeech(previous.suffix(Self.edgeSamples))
      && Self.hasSpeech(track.prefix(min(owned, Self.edgeSamples)))
    let leadingFrames = startsInSpeech ? min(previous.count, remaining) / Self.frameSamples : 0
    let leading = leadingFrames * Self.frameSamples
    let endsInSpeech = Self.speechContinues(track, at: owned)
    let trailing = endsInSpeech ? min(Self.rightContextSamples, track.count - owned, remaining - leading) : 0
    var samples = Array(previous.suffix(leading))
    samples.append(contentsOf: track.prefix(owned + trailing))
    return DecodeWindow(samples: samples, leadingFrames: leadingFrames, ownedSamples: owned,
      startSample: startSample, previousWord: leading > 0 ? previousWords[source] : nil)
  }

  mutating func commit(
    _ tracks: [MeetingAudioSource: [Float]], startSample: Int, cut: Int, lines: [MeetingTranscriptLine] = []
  ) {
    guard cut > 0 else { return }
    if committedThrough != startSample { history.removeAll() }
    let count = min(cut, Self.leftContextSamples)
    let priorCount = Self.leftContextSamples - count
    var next: [MeetingAudioSource: [Float]] = [:]
    for (source, track) in tracks where track.count >= cut {
      var samples = Array(history[source, default: []].suffix(priorCount))
      samples.append(contentsOf: track[(cut - count)..<cut])
      next[source] = samples
    }
    history = next
    committedThrough = MeetingAudioBuffer.advance(startSample, by: cut)
    previousWords.removeAll(keepingCapacity: true)
    for line in lines {
      guard let word = line.words.last, !word.spelling.isEmpty else { continue }
      let offset = word.frame * Self.frameSamples
      let pastLast = min(cut, (word.lastFrame + 1) * Self.frameSamples)
      guard offset < pastLast, cut - pastLast <= Self.frameSamples else { continue }
      previousWords[line.source] = SeamWord(
        spelling: word.spelling, startSample: startSample + offset, endSample: startSample + pastLast)
    }
  }

  static func speechContinues(_ track: [Float], at cut: Int) -> Bool {
    guard cut > 0, cut < track.count else { return false }
    return hasSpeech(track[..<cut].suffix(edgeSamples)) && hasSpeech(track[cut...].prefix(edgeSamples))
  }

  /// Context helps a continuing utterance, while a quiet cut is a clean
  /// decoder boundary. Check for at least 40 ms of signal on each side so a
  /// single transient or background floor cannot enable overlap on its own.
  private static func hasSpeech(_ samples: ArraySlice<Float>) -> Bool {
    var voicedBlocks = 0
    for start in stride(from: samples.startIndex, to: samples.endIndex, by: activityBlockSamples) {
      let end = start + activityBlockSamples
      guard end <= samples.endIndex else { break }
      var power: Float = 0
      for sample in samples[start..<end] { power += sample * sample }
      if power >= minimumSpeechPower * Float(activityBlockSamples) {
        voicedBlocks += 1
        if voicedBlocks >= 2 { return true }
      }
    }
    return false
  }
}
