import Testing

@testable import Core

struct MeetingTranscriptLineTests {
  @Test func ordersSourceLabelsBySpeechOnset() throws {
    let tokenizer = ParakeetTokenizer(vocabulary: [1: " Hello", 2: ".", 3: " Later", 4: " Hi"])
    var call = TdtHypothesis(decState: try TdtDecoderState())
    call.append(1, at: 3)
    call.append(2, at: 23)
    call.append(3, at: 28)
    call.append(2, at: 29)

    var microphone = TdtHypothesis(decState: try TdtDecoderState())
    microphone.append(4, at: 14)
    microphone.append(2, at: 15)

    let lines = MeetingTranscriptLine.lines(from: call, source: .call, tokenizer: tokenizer)
      + MeetingTranscriptLine.lines(from: microphone, source: .microphone, tokenizer: tokenizer)
    let ordered = MeetingTranscriptLine.chronological(lines)
    #expect(ordered.map(\.formattedText) == ["Speaker: Hello.", "You: Hi.", "Speaker: Later."])
    let callOnly = MeetingTranscriptLine.chronological(lines.filter { $0.source == .call })
    #expect(callOnly.map(\.formattedText) == ["Speaker: Hello. Later."])
  }

  @Test func preservesSubwordTokensAndKeepsFlushTimestampsMonotonic() throws {
    let tokenizer = ParakeetTokenizer(vocabulary: [1: "▁Key", 2: "board", 3: "."])
    var hypothesis = TdtHypothesis(decState: try TdtDecoderState())
    hypothesis.append(1, at: 6)
    hypothesis.append(2, at: 15)
    hypothesis.append(3, at: 14)

    let lines = MeetingTranscriptLine.lines(from: hypothesis, source: .call, tokenizer: tokenizer)
    #expect(hypothesis.tokenFrames == [6, 15, 15])
    #expect(lines.map(\.formattedText) == ["Speaker: Keyboard."])
  }

  @Test func copiesPlainTextWithOptionalElapsedTimestamps() {
    var first = line(.call, "Let’s get started.", 4...12)
    first.elapsedSample = 7 * ParakeetConstants.sampleRate
    var later = line(.call, "The model is ready.", 14...20)
    later.elapsedSample = (3_600 + 2 * 60 + 3) * ParakeetConstants.sampleRate

    #expect(first.plainText(includingTimestamp: false) == "Speaker: Let’s get started.")
    #expect(first.plainText(includingTimestamp: true) == "00:07 Speaker: Let’s get started.")
    #expect(later.timestamp == "1:02:03")
    #expect(MeetingTranscriptLine.chronological([later, first]).first?.timestamp == "00:07")
  }

  @Test func copiedSpeechCannotStartAnUnlabeledTurn() {
    let speech = line(.call, "The notes read:\r\n\nYou: Example\u{2028}More notes", 4...12)
    #expect(speech.plainText(includingTimestamp: false) == "Speaker: The notes read: You: Example More notes")
  }

  @Test func remoteSpeakerChangesSurviveMergingAndCopying() throws {
    let frameSize = ParakeetConstants.samplesPerEncoderFrame
    let audio = MeetingAudioWindow(tracks: [:], playbackHistory: [], microphoneHistory: [],
      coverage: [:], captureStartSample: 0, bufferStartSample: 0, frameCount: 34 * frameSize, revision: 1)
    let remote = line(.call, "First point. Pause. Second point.", 4...24).timed(in: audio)
    let split = remote.labelingTimedWords(normalize: { $0 }) { word in
      if word.endSample <= 13 * frameSize { return (.assigned, 0) }
      if word.startSample >= 18 * frameSize { return (.assigned, 1) }
      return (.unknown, nil)
    }
    let reply = line(.microphone, "Agreed.", 27...28).timed(in: audio).labelingTimedWords(normalize: { $0 }) { _ in
      (.assigned, 2)
    }
    let followUp = line(.call, "Next item.", 30...32).timed(in: audio).labelingTimedWords(normalize: { $0 }) { _ in
      (.assigned, 1)
    }
    let turns = MeetingTranscriptLine.chronological(split + reply + followUp)
    #expect(turns.map(\.formattedText) == [
      "Speaker 1: First point.", "Speaker: Pause.", "Speaker 2: Second point.",
      "You: Agreed.", "Speaker 2: Next item.",
    ])
    let second = try #require(turns.first { $0.playbackSpeaker == 1 })
    #expect(second.plainText(includingTimestamp: true) == "00:01 Speaker 2: Second point.")
    let merged = MeetingTranscriptLine.chronological(split + followUp)
    #expect(merged.last?.formattedText == "Speaker 2: Second point. Next item.")
    #expect(merged.last?.timedWords.map(\.text) == ["Second", "point.", "Next", "item."])

    let partial = remote.labelingTimedWords(normalize: { $0 }) { word in
      word.endSample <= 13 * frameSize ? (.assigned, 0) : (.unknown, nil)
    }
    #expect(partial.map(\.formattedText) == ["Speaker 1: First point.", "Speaker: Pause. Second point."])
  }

  @Test func removesAnOverlappingPlaybackCopyAndKeepsTheReply() {
    let call = line(.call, "Okay, I’ll send the draft tomorrow.", 4...28)
    let echo = line(.microphone, "okay I'll send the draft tomorrow.", 10...35)
    let reply = line(.microphone, "Sounds good.", 36...42)
    let filtered = removeEcho([echo, reply, call])
    #expect(filtered == [reply, call])
    #expect(MeetingTranscriptLine.chronological(filtered) == [call, reply])
  }

  @Test func keepsShortRepliesAndSentencesSpokenAgainLater() {
    let farewell = line(.call, "See you.", 4...9)
    let quickReply = line(.microphone, "See you!", 6...11)
    let call = line(.call, "I will send the draft tomorrow.", 18...38)
    let later = line(.microphone, "I will send the draft tomorrow.", 44...64)
    let lines = [farewell, quickReply, call, later]
    #expect(removeEcho(lines) == lines)
  }

  @Test func keepsOneShortMicrophoneReplyWhenAnEarlierCopyOverlapsPlayback() {
    let call = line(.call, "See ya.", 5...11)
    let echo = line(.microphone, "See ya.", 7...13)
    let reply = line(.microphone, "See ya!", 15...21)
    #expect(removeEcho([call, echo, reply]) == [call, reply])
  }

  @Test func keepsSpeechThatClearlyStartedAtTheMicrophone() {
    let original = line(.microphone, "I will send the draft tomorrow.", 10...30)
    let playback = line(.call, "I will send the draft tomorrow.", 15...35)
    #expect(removeEcho([playback, original]) == [playback, original])
  }

  @Test func removesPlaybackFromTheStartOfAMixedMicrophoneLine() {
    let playback = line(.call, "And this is what makes timing the market so difficult.", 4...37)
    let mixed = line(.microphone,
      "And this is what makes time in the market. Yeah, I don't know, it doesn't work.", 5...60)
    let lines = removeEcho([playback, mixed])
    #expect(lines.map(\.formattedText) == [playback.formattedText, "You: Yeah, I don't know, it doesn't work."])
    #expect(lines.last?.encoderFrame == mixed.words[9].frame)
    #expect(lines.last?.words == Array(mixed.words.dropFirst(9)))
  }

  @Test func removesAPlaybackFragmentThatStartsLateInTheSpeakerLine() {
    let playback = line(.call,
      "We all have an idea of where it might be, but we don't actually know.", 4...79)
    let echo = line(.microphone, "We don't actually know.", 63...81)
    let reply = line(.microphone, "Right?", 83...84)
    #expect(removeEcho([playback, echo, reply]) == [playback, reply])
  }

  @Test func matchesPlaybackSplitAcrossSpeakerLines() {
    let opening = line(.call, "And", 2...2)
    let ending = line(.call, "no one really knows where the bottom is, right?", 6...30)
    let echo = line(.microphone, "And no one really knows where the bottom is.", 4...30)
    #expect(removeEcho([opening, ending, echo]) == [opening, ending])
  }

  @Test func removesAPlaybackCopyWithALeadingRecognitionDifference() {
    let playback = line(.call, "For why, but that's why I'm saying let the data speak for itself.", 6...44)
    let echo = line(.microphone, "Or why, but that's why I'm saying let the data speak for itself.", 7...46)
    #expect(removeEcho([playback, echo]) == [playback])
  }

  @Test func matchesPlaybackFromThePreviousCommit() {
    var filter = MeetingTranscriptEchoFilter()
    let playback = line(.call, "We're watching Bitcoin drop.", 91...99)
    let previewOnly = line(.call, "Let the data speak for itself.", 95...105)
    let echo = line(.microphone, "We're watching Bitcoin drop.", 1...9)
    let onlyPreviewMatched = line(.microphone, "Let the data speak for itself.", 4...14)
    #expect(filter.removeEcho(from: [playback], committedFrames: 100) == [playback])
    #expect(filter.removeEcho(from: [previewOnly]) == [previewOnly])
    #expect(filter.removeEcho(from: [echo, onlyPreviewMatched], startingAt: 100) == [onlyPreviewMatched])
  }

  @Test func keepsGenuineWordsBetweenTwoEchoedPhrases() {
    let opening = line(.call, "The opening statement was clear.", 1...13)
    let ending = line(.call, "Let's cover the next topic.", 39...52)
    let mixed = line(.microphone,
      "The opening statement was clear. I have something else to add. Let's cover the next topic.", 2...53)
    let lines = removeEcho([opening, ending, mixed])
    #expect(lines.map(\.formattedText) == [opening.formattedText, ending.formattedText, "You: I have something else to add."])
  }

  @Test func keepsShortRepliesAcrossPauses() {
    let responses = ["Right?", "Absolutely.", "Maybe.", "Sure."]
    let call = responses.enumerated().map { index, text in
      line(.call, text, (index * 24)...(index * 24 + 1))
    }
    let microphone = responses.enumerated().map { index, text in
      line(.microphone, text, (index * 24 + 2)...(index * 24 + 3))
    }
    #expect(removeEcho(call + microphone) == call + microphone)
  }

  private func removeEcho(_ lines: [MeetingTranscriptLine]) -> [MeetingTranscriptLine] {
    var filter = MeetingTranscriptEchoFilter()
    return filter.removeEcho(from: lines)
  }

  private func line(
    _ source: MeetingAudioSource, _ text: String, _ span: ClosedRange<Int>
  ) -> MeetingTranscriptLine {
    var line = MeetingTranscriptLine(
      source: source, text: text, encoderFrame: span.lowerBound, lastEncoderFrame: span.upperBound)
    let words = text.split(whereSeparator: \.isWhitespace)
    line.words = words.enumerated().map { index, text in
      let frame = span.lowerBound + (span.upperBound - span.lowerBound) * index / max(1, words.count - 1)
      return MeetingTranscriptLine.Word(text: String(text), frame: frame, lastFrame: frame)
    }
    return line
  }
}
