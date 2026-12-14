import Foundation

public struct MeetingTranscriptLine: Equatable, Sendable {
  public enum SpeakerLabelStatus: String, Codable, Sendable {
    case unknown
    case pending
    case assigned
  }

  public struct TimedWord: Codable, Equatable, Sendable {
    public let text: String
    public let startSample: Int
    public let endSample: Int
    public internal(set) var speakerID: Int?
    public internal(set) var speakerLabelStatus: SpeakerLabelStatus

    public init(
      text: String, startSample: Int, endSample: Int, speakerID: Int? = nil,
      speakerLabelStatus: SpeakerLabelStatus = .unknown
    ) {
      self.text = text
      self.startSample = startSample
      self.endSample = endSample
      self.speakerID = speakerID
      self.speakerLabelStatus = speakerLabelStatus
    }
  }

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
  public internal(set) var text: String
  let encoderFrame: Int
  let lastEncoderFrame: Int
  var elapsedSample = 0
  var pastEndSample = 0
  var words: [Word] = []
  var playbackSpeaker: Int?
  public internal(set) var timedWords: [TimedWord] = []
  public internal(set) var chunkID: UUID?

  public var startSample: Int { elapsedSample }
  public var endSample: Int { max(elapsedSample, pastEndSample) }
  public var speakerID: Int? { playbackSpeaker }

  public var speakerLabelStatus: SpeakerLabelStatus {
    if speakerID != nil { return .assigned }
    return timedWords.contains { $0.speakerLabelStatus == .pending } ? .pending : .unknown
  }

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

  func timed(in audio: MeetingAudioWindow, through commitEndSample: Int? = nil) -> Self {
    let limit = min(audio.endSample, commitEndSample ?? audio.endSample)
    func sample(at frame: Int) -> Int {
      min(limit, audio.elapsedSample(atEncoderFrame: frame))
    }

    var line = self
    line.elapsedSample = sample(at: encoderFrame)
    line.pastEndSample = sample(at: lastEncoderFrame + 1)
    line.timedWords = words.map { word in
      TimedWord(text: word.text, startSample: sample(at: word.frame), endSample: sample(at: word.lastFrame + 1))
    }
    line.words = []
    return line
  }

  func labelingTimedWords(
    normalize: (String) -> String, label: (TimedWord) -> (status: SpeakerLabelStatus, speaker: Int?)
  ) -> [Self] {
    guard source == .call, !timedWords.isEmpty else { return [self] }
    let labeled = timedWords.map { word in
      let attribution = label(word)
      var word = word
      word.speakerLabelStatus = attribution.status
      word.speakerID = attribution.speaker
      return word
    }

    var lines: [Self] = []
    var first = 0
    for end in 1...labeled.count {
      if end == labeled.count || labeled[first].speakerID != labeled[end].speakerID
        || labeled[first].speakerLabelStatus != labeled[end].speakerLabelStatus
      {
        let run = labeled[first..<end]
        var line = first == 0 && end == labeled.count ? self : Self(
          source: source, text: normalize(run.map(\.text).joined(separator: " ")),
          encoderFrame: encoderFrame, lastEncoderFrame: lastEncoderFrame, elapsedSample: run.first!.startSample,
          pastEndSample: run.last!.endSample, chunkID: chunkID)
        line.playbackSpeaker = labeled[first].speakerID
        line.timedWords = Array(run)
        lines.append(line)
        first = end
      }
    }

    // A written amount can span several spoken words. Keep the original text
    // intact if normalizing speaker runs separately would change it.
    if lines.count > 1, lines.map(\.text).joined(separator: " ") != text {
      var line = self
      line.playbackSpeaker = nil
      line.timedWords = labeled
      return [line]
    }
    return lines
  }

  static func chronological(_ lines: [Self]) -> [Self] {
    var turns: [Self] = []
    let hasSampleTimes = lines.contains { !$0.timedWords.isEmpty }
    for line in lines.sorted(by: {
      hasSampleTimes ? $0.startSample < $1.startSample : $0.encoderFrame < $1.encoderFrame
    }) {
      if let previous = turns.last, previous.source == line.source,
        previous.playbackSpeaker == line.playbackSpeaker, previous.chunkID == line.chunkID,
        previous.speakerLabelStatus == line.speakerLabelStatus
      {
        turns[turns.count - 1] = Self(
          source: line.source, text: previous.text + " " + line.text,
          encoderFrame: previous.encoderFrame, lastEncoderFrame: max(previous.lastEncoderFrame, line.lastEncoderFrame),
          elapsedSample: previous.elapsedSample, pastEndSample: max(previous.pastEndSample, line.pastEndSample),
          playbackSpeaker: previous.playbackSpeaker, timedWords: previous.timedWords + line.timedWords,
          chunkID: previous.chunkID)
      } else {
        turns.append(line)
      }
    }
    return turns
  }
}
