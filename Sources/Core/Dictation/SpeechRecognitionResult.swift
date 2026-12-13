import Foundation

/// A timed recognizer receives mono 16 kHz audio, with timestamps relative
/// to the start of this window. Dictation can skip the alignment pass.
protocol TimedSpeechRecognizer: Sendable {
  func configured(for selection: SpeechSelection) -> Self
  func recognize(_ samples: [Float], timed: Bool) async throws -> SpeechRecognitionResult
}

extension TimedSpeechRecognizer {
  func configured(for selection: SpeechSelection) -> Self { self }
}

struct RecognitionOutputLimit: LocalizedError {
  let model: SpeechModel

  var errorDescription: String? {
    "\(model.displayName) reached its output limit for this audio."
  }
}

struct SpeechRecognitionResult: Sendable {
  struct Word: Sendable {
    let text: String
    let start: TimeInterval
    let end: TimeInterval
  }

  let text: String
  let words: [Word]

  // The aligners can time parts of a word separately, including punctuation
  // and digits. Only insert a space where the recognizer actually wrote one.
  private func alignedWords(in body: String) -> [Word] {
    var remaining = body[...]
    var aligned: [Word] = []
    for word in words {
      guard word.start.isFinite, word.end.isFinite, word.start <= word.end else { return [] }
      let spelling = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !spelling.isEmpty else { continue }
      let separate = remaining.first?.isWhitespace == true
      remaining = remaining.drop(while: \.isWhitespace)
      guard remaining.hasPrefix(spelling) else { return [] }
      remaining = remaining.dropFirst(spelling.count)
      if !separate, let previous = aligned.popLast() {
        aligned.append(Word(text: previous.text + spelling, start: previous.start, end: max(previous.end, word.end)))
      } else {
        aligned.append(Word(text: spelling, start: word.start, end: word.end))
      }
    }
    return remaining.isEmpty ? aligned : []
  }

  func lines(
    source: MeetingAudioSource, sampleCount: Int, normalize: (String) -> String
  ) -> [MeetingTranscriptLine] {
    guard sampleCount > 0 else { return [] }
    let frameSize = ParakeetConstants.samplesPerEncoderFrame
    let lastFrame = (sampleCount - 1) / frameSize
    func sample(_ seconds: TimeInterval) -> Int {
      let position = (seconds * Double(ParakeetConstants.sampleRate)).rounded()
      return Int(min(Double(sampleCount), max(0, position)))
    }

    var segments: [MeetingTranscriptLine] = []
    var current: [MeetingTranscriptLine.Word] = []
    func appendSegment() {
      guard let first = current.first, let last = current.last else { return }
      let body = normalize(current.map(\.text).joined(separator: " "))
      segments.append(MeetingTranscriptLine(source: source, text: body,
        encoderFrame: first.frame, lastEncoderFrame: last.lastFrame, words: current))
      current.removeAll(keepingCapacity: true)
    }

    let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
    for word in alignedWords(in: body) {
      let start = min(lastFrame, sample(word.start) / frameSize)
      let end = max(start, (sample(word.end) - 1) / frameSize)
      if let previous = current.last,
        start - previous.lastFrame >= 8 || previous.text.last.map({ ".!?。！？".contains($0) }) == true
      {
        appendSegment()
      }
      current.append(.init(text: word.text, frame: start, lastFrame: end))
    }
    appendSegment()

    // A failed alignment must not erase the transcript or invent individual
    // word boundaries. Keep a single span covering the recognized window.
    if segments.isEmpty, !body.isEmpty {
      return [MeetingTranscriptLine(source: source, text: normalize(body), encoderFrame: 0,
        lastEncoderFrame: lastFrame, words: [.init(text: body, frame: 0, lastFrame: lastFrame)])]
    }
    return segments
  }
}
