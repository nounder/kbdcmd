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

  public var formattedText: String { "\(source.label): \(text)" }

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
    let turn = "\(source.label): \(body)"
    return includingTimestamp ? "\(timestamp) \(turn)" : turn
  }

  static func lines(
    from hypothesis: TdtHypothesis, source: MeetingAudioSource, tokenizer: ParakeetTokenizer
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
      let text = ParakeetTranscriber.normalized(tokenizer.decode(hypothesis.ySequence[start..<end]))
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

  func keepingWords(in range: Range<Int>) -> Self {
    let retained = words[range]
    let text = ParakeetTranscriber.normalized(retained.map(\.text).joined(separator: " "))
    return Self(source: source, text: text, encoderFrame: retained.first!.frame,
      lastEncoderFrame: retained.last!.lastFrame)
  }

  static func chronological(_ lines: [Self]) -> [Self] {
    var turns: [Self] = []
    for line in lines.sorted(by: { $0.encoderFrame < $1.encoderFrame }) {
      if let previous = turns.last, previous.source == line.source {
        turns[turns.count - 1] = Self(
          source: line.source, text: previous.text + " " + line.text,
          encoderFrame: previous.encoderFrame, lastEncoderFrame: max(previous.lastEncoderFrame, line.lastEncoderFrame),
          elapsedSample: previous.elapsedSample)
      } else {
        turns.append(line)
      }
    }
    return turns
  }
}
