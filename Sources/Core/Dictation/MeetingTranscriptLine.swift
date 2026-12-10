import Foundation

public struct MeetingTranscriptLine: Equatable, Sendable {
  struct Word: Equatable, Sendable {
    let text: String
    let frame: Int
    let lastFrame: Int

    var spelling: String { text.lowercased().filter { $0.isLetter || $0.isNumber } }

    func shifted(by frames: Int) -> Self {
      Self(text: text, frame: frame + frames, lastFrame: lastFrame + frames)
    }
  }

  public let source: MeetingAudioSource
  public let text: String
  let encoderFrame: Int
  let lastEncoderFrame: Int
  var elapsedSample = 0
  var words: [Word] = []
  var playbackSpeaker: Int?

  public var speakerLabel: String {
    if source == .call, let playbackSpeaker { return "Speaker \(playbackSpeaker + 1)" }
    return source.label
  }

  public var formattedText: String { "\(speakerLabel): \(text)" }

  public var timestamp: String {
    let totalSeconds = elapsedSample / ParakeetConstants.sampleRate
    let minutes = totalSeconds / 60
    let seconds = totalSeconds % 60
    if minutes >= 60 {
      return String(format: "%ld:%02ld:%02ld", minutes / 60, minutes % 60, seconds)
    }
    return String(format: "%02ld:%02ld", minutes, seconds)
  }

  public func plainText(includingTimestamp: Bool) -> String {
    let body = text.split(whereSeparator: \.isNewline).joined(separator: " ")
    let turn = "\(speakerLabel): \(body)"
    return includingTimestamp ? "\(timestamp) \(turn)" : turn
  }

  static func lines(
    from hypothesis: TdtHypothesis, source: MeetingAudioSource, tokenizer: ParakeetTokenizer,
    normalize: (String) -> String = ParakeetTranscriber.normalized
  ) -> [Self] {
    guard let firstFrame = hypothesis.tokenFrames.first else { return [] }

    // Split at sentence endings or pauses of about 640 ms so a reply can
    // appear between turns from the same source. Keep subword tokens together.
    let pauseFrames = 8
    var lines: [Self] = []
    var start = 0
    var startFrame = firstFrame
    var previousFrame = firstFrame

    func appendLine(through end: Int) {
      let text = normalize(tokenizer.decode(hypothesis.ySequence[start..<end]))
      if !text.isEmpty {
        var line = Self(source: source, text: text, encoderFrame: startFrame, lastEncoderFrame: previousFrame)
        var wordStarts = [start]
        wordStarts += (start + 1..<end).filter { tokenizer.startsWord(hypothesis.ySequence[$0]) }
        line.words = zip(wordStarts, wordStarts.dropFirst() + [end]).map { first, pastLast in
          Word(text: tokenizer.decode(hypothesis.ySequence[first..<pastLast]),
            frame: hypothesis.tokenFrames[first], lastFrame: hypothesis.tokenFrames[pastLast - 1])
        }
        lines.append(line)
      }
    }

    for (index, frame) in hypothesis.tokenFrames.enumerated().dropFirst() {
      let followsSentence = tokenizer.endsSentence(hypothesis.ySequence[index - 1])
      if (followsSentence || frame - previousFrame >= pauseFrames)
        && tokenizer.startsWord(hypothesis.ySequence[index])
      {
        appendLine(through: index)
        start = index
        startFrame = frame
      }
      previousFrame = frame
    }
    appendLine(through: hypothesis.ySequence.count)
    return lines
  }

  func keepingWords(in range: Range<Int>, normalize: (String) -> String) -> Self {
    let retained = words[range]
    let text = normalize(retained.map(\.text).joined(separator: " "))
    return Self(source: source, text: text, encoderFrame: retained.first!.frame,
      lastEncoderFrame: retained.last!.lastFrame, words: Array(retained), playbackSpeaker: playbackSpeaker)
  }

  func attributingPlayback(
    normalize: (String) -> String = ParakeetTranscriber.normalized, to speaker: (ClosedRange<Int>) -> Int?
  ) -> [Self] {
    guard source == .call, !words.isEmpty else { return [self] }
    if let speaker = speaker(encoderFrame...lastEncoderFrame) {
      var line = self
      line.playbackSpeaker = speaker
      return [line]
    }

    let labels = words.map { speaker($0.frame...$0.lastFrame) }
    // Keep an uncertain single-speaker turn intact. Split only if the
    // timeline actually identifies a change of speaker within the turn.
    guard Set(labels.compactMap { $0 }).count > 1 else { return [self] }
    var lines: [Self] = []
    var start = 0
    for end in 1...words.count {
      if end == words.count || labels[start] != labels[end] {
        var line = keepingWords(in: start..<end, normalize: normalize)
        line.playbackSpeaker = labels[start]
        lines.append(line)
        start = end
      }
    }
    return lines
  }

  static func chronological(_ lines: [Self]) -> [Self] {
    var turns: [Self] = []
    for line in lines.sorted(by: { $0.encoderFrame < $1.encoderFrame }) {
      if let previous = turns.last, previous.source == line.source,
        previous.playbackSpeaker == line.playbackSpeaker
      {
        turns[turns.count - 1] = Self(
          source: line.source, text: previous.text + " " + line.text,
          encoderFrame: previous.encoderFrame, lastEncoderFrame: max(previous.lastEncoderFrame, line.lastEncoderFrame),
          elapsedSample: previous.elapsedSample, playbackSpeaker: previous.playbackSpeaker)
      } else {
        turns.append(line)
      }
    }
    return turns
  }
}
