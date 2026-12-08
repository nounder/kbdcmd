import Foundation

public struct MeetingTranscriptLine: Equatable, Sendable {
  public let source: MeetingAudioSource
  public let text: String
  let encoderFrame: Int
  let lastEncoderFrame: Int
  var elapsedSample = 0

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
        lines.append(Self(
          source: source, text: text, encoderFrame: startFrame, lastEncoderFrame: previousFrame))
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

  static func removingPlaybackEcho(_ lines: [Self]) -> [Self] {
    let microphoneLines = lines.enumerated().filter { $0.element.source == .microphone }.map {
      (index: $0.offset, line: $0.element, words: $0.element.spokenWords)
    }
    var omitted: Set<Int> = []
    for call in lines where call.source == .call {
      let words = call.spokenWords
      guard words.count >= 2 else { continue }
      let longPhrase = words.count >= 6
      let matching = microphoneLines.filter { $0.words == words && !omitted.contains($0.index) }
      let candidates = matching.filter {
        $0.line.overlapsPlayback(call, onsetTolerance: longPhrase ? 8 : 3)
      }

      // Remove only one microphone copy per playback line. A short reply can
      // genuinely repeat the caller, so leave it unless a later copy remains.
      if let echo = candidates.min(by: {
        abs($0.line.encoderFrame - call.encoderFrame) < abs($1.line.encoderFrame - call.encoderFrame)
      }), longPhrase || matching.contains(where: {
        $0.index != echo.index
          && $0.line.encoderFrame > max(call.lastEncoderFrame, echo.line.lastEncoderFrame)
      }) {
        omitted.insert(echo.index)
      }
    }
    return lines.enumerated().compactMap { omitted.contains($0.offset) ? nil : $0.element }
  }

  private var spokenWords: [Substring] {
    text.lowercased().replacingOccurrences(of: "’", with: "'").split {
      !$0.isLetter && !$0.isNumber && $0 != "'"
    }
  }

  private func overlapsPlayback(_ call: Self, onsetTolerance: Int) -> Bool {
    let delay = encoderFrame - call.encoderFrame
    // Allow a little decoder timestamp drift while preserving speech that
    // clearly started at the microphone before it appeared in the call.
    guard (-2...onsetTolerance).contains(delay) else { return false }
    let overlap = min(lastEncoderFrame, call.lastEncoderFrame) - max(encoderFrame, call.encoderFrame) + 1
    let shorter = min(lastEncoderFrame - encoderFrame, call.lastEncoderFrame - call.encoderFrame) + 1
    return overlap > 0 && overlap * 2 >= shorter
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
