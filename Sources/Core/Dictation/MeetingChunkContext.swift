import Foundation

/// Keeps cleaned audio for the next meeting decode on the same capture timeline.
struct MeetingChunkContext {
  private static let frameSamples = ParakeetConstants.samplesPerEncoderFrame
  static let rightContextSamples = 16 * frameSamples
  private static let leftContextSamples = 16 * frameSamples
  private static let edgeSamples = frameSamples * 3 / 2
  private static let activityBlockSamples = frameSamples / 4
  private static let maximumOnsetDifference = 2 * frameSamples
  private static let minimumMissingPrefix = 6 * frameSamples
  private static let maximumLookaheadWords = 8
  private static let minimumSpeechPower: Float = 0.000_002

  private var committedThrough: Int?
  private var history: [MeetingAudioSource: [Float]] = [:]
  private var previousWords: [MeetingAudioSource: SeamWord] = [:]
  private var previousLookahead: [MeetingAudioSource: [LookaheadWord]] = [:]

  struct LookaheadWord {
    fileprivate let spelling: String
    fileprivate let onset: Int
    fileprivate let lastSample: Int

    fileprivate var midpoint: Int { (onset + lastSample) / 2 }
  }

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
    fileprivate let previousLookahead: [LookaheadWord]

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
      var precedingLineWord: MeetingTranscriptLine.Word?
      return lines.compactMap { line in
        defer { precedingLineWord = line.words.last ?? precedingLineWord }
        let owned = line.words.indices.filter { index in
          let word = line.words[index]
          let midpoint = Self.midpoint(word) - leadingSamples
          return (0..<ownedSamples).contains(midpoint)
        }
        guard let first = owned.first, let last = owned.last else { return nil }
        var start = first
        let precedingWord = first > 0 ? line.words[first - 1] : precedingLineWord
        if firstOwnedWord, matchesPrevious(line.words[first], leadingSamples: leadingSamples,
          precedingWord: precedingWord, nextWords: line.words.dropFirst(first + 1))
        {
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

    private func matchesPrevious(
      _ word: MeetingTranscriptLine.Word, leadingSamples: Int, precedingWord: MeetingTranscriptLine.Word?,
      nextWords: ArraySlice<MeetingTranscriptLine.Word>
    ) -> Bool {
      guard let previousWord, word.spelling == previousWord.spelling else { return false }
      let frameSamples = MeetingChunkContext.frameSamples
      let onset = startSample + word.frame * frameSamples - leadingSamples
      guard abs(onset - previousWord.startSample) <= MeetingChunkContext.maximumOnsetDifference else { return false }
      if onset < startSample { return onset <= previousWord.endSample - frameSamples }

      // The decoder can move the same word one frame past the cut. For a
      // post-cut timestamp, require agreement on the next two words and keep
      // a repetition if either decode recognized two instances.
      guard onset - startSample <= frameSamples, precedingWord?.spelling != word.spelling,
        previousLookahead.first?.spelling != word.spelling, nextWords.first?.spelling != word.spelling,
        previousLookahead.count >= 2, nextWords.count >= 2
      else { return false }
      return zip(previousLookahead.prefix(2), nextWords.prefix(2)).allSatisfy { expected, actual in
        expected.spelling == actual.spelling
          && abs(expected.midpoint - (Self.midpoint(actual) - leadingSamples)) <= MeetingChunkContext.maximumOnsetDifference
      }
    }

    func lookaheadWords(in lines: [MeetingTranscriptLine]) -> [LookaheadWord] {
      let frameSamples = MeetingChunkContext.frameSamples
      let end = leadingFrames * frameSamples + ownedSamples
      guard end < samples.count else { return [] }
      return Array(lines.lazy.flatMap(\.words).compactMap { word -> LookaheadWord? in
        let midpoint = Self.midpoint(word)
        guard (end..<samples.count).contains(midpoint), !word.spelling.isEmpty else { return nil }
        return LookaheadWord(spelling: word.spelling, onset: word.frame * frameSamples - end,
          lastSample: word.lastFrame * frameSamples - end)
      }.prefix(MeetingChunkContext.maximumLookaheadWords))
    }

    func needsPrefixRecovery(_ owned: [MeetingTranscriptLine]) -> Bool {
      missingPrefix(before: owned).count >= 2
    }

    func recoveringPrefix(
      from isolated: [MeetingTranscriptLine], before owned: [MeetingTranscriptLine], normalize: (String) -> String
    ) -> [MeetingTranscriptLine] {
      let missing = missingPrefix(before: owned)
      let isolatedWords = isolated.flatMap(\.words)
      let frameSamples = MeetingChunkContext.frameSamples
      let firstOwnedFrame = owned.first?.encoderFrame ?? (ownedSamples / frameSamples)
      // Recover only words independently recognized in the preceding
      // lookahead and in a new decode of the owned audio. Compare onsets
      // because sentence punctuation can stretch a word into trailing silence.
      guard missing.count >= 2, isolatedWords.count >= missing.count,
        zip(missing, isolatedWords).allSatisfy({ expected, actual in
          expected.spelling == actual.spelling && actual.frame < firstOwnedFrame
            && expected.lastSample < firstOwnedFrame * frameSamples
            && abs(expected.onset - actual.frame * frameSamples) <= MeetingChunkContext.maximumOnsetDifference
        })
      else { return owned }
      let confirmed = zip(missing, isolatedWords).map { expected, actual in
        MeetingTranscriptLine.Word(text: actual.text, frame: actual.frame,
          lastFrame: max(actual.frame, min(actual.lastFrame, expected.lastSample / frameSamples)))
      }
      var first = 0
      var recovered: [MeetingTranscriptLine] = []
      for line in isolated where first < confirmed.count {
        let count = min(confirmed.count - first, line.words.count)
        guard count > 0 else { continue }
        let text: String
        if count == line.words.count {
          text = line.text
        } else {
          let prefix = line.keepingWords(in: 0..<count, normalize: normalize)
          let suffix = line.keepingWords(in: count..<line.words.count, normalize: normalize)
          // A normalized amount or date can span several spoken words.
          guard prefix.text + " " + suffix.text == line.text else { return owned }
          text = prefix.text
        }
        let words = Array(confirmed[first..<(first + count)])
        recovered.append(MeetingTranscriptLine(source: line.source, text: text,
          encoderFrame: words[0].frame, lastEncoderFrame: words[words.count - 1].lastFrame,
          words: words, playbackSpeaker: line.playbackSpeaker))
        first += count
      }
      if let prefix = recovered.last, let next = owned.first {
        let joined = (prefix.words + next.words).map(\.text).joined(separator: " ")
        guard normalize(joined) == prefix.text + " " + next.text else { return owned }
      }
      return recovered + owned
    }

    private func missingPrefix(before owned: [MeetingTranscriptLine]) -> ArraySlice<LookaheadWord> {
      let firstOwnedSample = owned.first.map { $0.encoderFrame * MeetingChunkContext.frameSamples } ?? ownedSamples
      return previousLookahead.prefix { $0.midpoint + MeetingChunkContext.minimumMissingPrefix <= firstOwnedSample }
    }

    private static func midpoint(_ word: MeetingTranscriptLine.Word) -> Int {
      (word.frame + word.lastFrame) * MeetingChunkContext.frameSamples / 2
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
      startSample: startSample, previousWord: leading > 0 ? previousWords[source] : nil,
      previousLookahead: committedThrough == startSample ? previousLookahead[source, default: []] : [])
  }

  mutating func commit(
    _ tracks: [MeetingAudioSource: [Float]], startSample: Int, cut: Int, lines: [MeetingTranscriptLine] = [],
    lookahead: [MeetingAudioSource: [LookaheadWord]] = [:]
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
    previousLookahead = lookahead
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
