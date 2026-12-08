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

  @Test func removesAnOverlappingPlaybackCopyAndKeepsTheReply() {
    let call = line(.call, "Okay, I’ll send the draft tomorrow.", 4...28)
    let echo = line(.microphone, "okay I'll send the draft tomorrow.", 10...35)
    let reply = line(.microphone, "Sounds good.", 36...42)
    let filtered = MeetingTranscriptLine.removingPlaybackEcho([echo, reply, call])
    #expect(filtered == [reply, call])
    #expect(MeetingTranscriptLine.chronological(filtered) == [call, reply])
  }

  @Test func keepsShortRepliesAndSentencesSpokenAgainLater() {
    let farewell = line(.call, "See you.", 4...9)
    let quickReply = line(.microphone, "See you!", 6...11)
    let call = line(.call, "I will send the draft tomorrow.", 18...38)
    let later = line(.microphone, "I will send the draft tomorrow.", 44...64)
    let lines = [farewell, quickReply, call, later]
    #expect(MeetingTranscriptLine.removingPlaybackEcho(lines) == lines)
  }

  @Test func keepsOneShortMicrophoneReplyWhenAnEarlierCopyOverlapsPlayback() {
    let call = line(.call, "See ya.", 5...11)
    let echo = line(.microphone, "See ya.", 7...13)
    let reply = line(.microphone, "See ya!", 15...21)
    #expect(MeetingTranscriptLine.removingPlaybackEcho([call, echo, reply]) == [call, reply])
  }

  @Test func keepsSpeechThatClearlyStartedAtTheMicrophone() {
    let original = line(.microphone, "I will send the draft tomorrow.", 10...30)
    let playback = line(.call, "I will send the draft tomorrow.", 15...35)
    #expect(MeetingTranscriptLine.removingPlaybackEcho([playback, original]) == [playback, original])
  }

  private func line(
    _ source: MeetingAudioSource, _ text: String, _ span: ClosedRange<Int>
  ) -> MeetingTranscriptLine {
    MeetingTranscriptLine(
      source: source, text: text, encoderFrame: span.lowerBound, lastEncoderFrame: span.upperBound)
  }
}
