import Testing

@testable import Core

struct MeetingChunkContextTests {
  private let frame = ParakeetConstants.samplesPerEncoderFrame

  @Test func addsOnlyCommittedHistoryAndAvailableLookahead() {
    var context = MeetingChunkContext()
    let first = Array(repeating: Float(0.25), count: 4 * frame)
      + Array(repeating: Float(0.75), count: 2 * frame)
    context.commit([.microphone: first], startSample: 0, cut: 4 * frame)

    let second = Array(repeating: Float(0.5), count: 5 * frame)
    let window = context.decodeWindow(second, source: .microphone, startSample: 4 * frame, cut: 2 * frame)
    #expect(window.samples == Array(first.prefix(4 * frame)) + second)

    let remote = context.decodeWindow(second, source: .call, startSample: 4 * frame, cut: 2 * frame)
    let discontinuous = context.decodeWindow(second, source: .microphone, startSample: 5 * frame, cut: 2 * frame)
    #expect(remote.samples == second)
    #expect(discontinuous.samples == second)
  }

  @Test func keepsFrameAlignedHistoryWithinTheEncoderBudget() {
    var context = MeetingChunkContext()
    let first = [Float](repeating: 1, count: 30 * frame + 1)
    context.commit([.call: first], startSample: 0, cut: first.count)
    let longTrack = [Float](repeating: 2, count: ParakeetConstants.maxModelSamples + frame)
    let cut = ParakeetConstants.maxModelSamples - frame - 1
    let window = context.decodeWindow(longTrack, source: .call, startSample: first.count, cut: cut)

    #expect(window.samples.count == ParakeetConstants.maxModelSamples)
    #expect(window.samples.prefix(frame).allSatisfy { $0 == 1 })
    #expect(window.samples.dropFirst(frame).allSatisfy { $0 == 2 })
  }

  @Test func quietEdgesKeepSeparateUtterancesOutOfContext() throws {
    var context = MeetingChunkContext()
    let previous = [Float](repeating: 0.1, count: 4 * frame)
    context.commit([.call: previous], startSample: 0, cut: previous.count)
    let silence = [Float](repeating: 0.0001, count: 2 * frame)
    let next = silence + previous + silence + previous
    let cut = silence.count + previous.count
    let window = context.decodeWindow(next, source: .call, startSample: previous.count, cut: cut)

    #expect(window.samples == Array(next.prefix(cut)))
    let fresh = line(.call, [("Thank", 2...2), ("you.", 3...3)])
    let owned = try #require(window.ownedLines([fresh], normalize: { $0 }).first)
    #expect(owned == fresh)
  }

  @Test func ownsWholeWordsAndMapsTheirTimesBackToTheCaptureWindow() throws {
    var context = MeetingChunkContext()
    let previous = [Float](repeating: 1, count: 3 * frame)
    context.commit([.microphone: previous], startSample: 0, cut: previous.count)
    let next = [Float](repeating: 1, count: 6 * frame)
    let window = context.decodeWindow(next, source: .microphone, startSample: previous.count, cut: 4 * frame)
    let hypothesis = line(.microphone, [
      ("Earlier", 0...1), ("first", 2...4), ("answer", 5...5), ("now.", 6...7), ("Later.", 7...8),
    ])

    let owned = try #require(window.ownedLines([hypothesis], normalize: { $0 }).first)
    #expect(owned.text == "first answer now.")
    #expect(owned.encoderFrame == 0)
    #expect(owned.lastEncoderFrame == 3)
    #expect(owned.words.map(\.frame) == [0, 2, 3])
    #expect(owned.words.map(\.lastFrame) == [1, 2, 3])
  }

  @Test func adjacentChunksKeepDistinctRepetitionsWithoutEmittingContextSpeech() {
    var context = MeetingChunkContext()
    let track = [Float](repeating: 1, count: 10 * frame)
    let first = context.decodeWindow(track, source: .microphone, startSample: 0, cut: 4 * frame)
    let text = line(.microphone, [("Right.", 2...3), ("Right.", 5...6)])
    #expect(first.ownedLines([text], normalize: { $0 }).map(\.text) == ["Right."])
    context.commit([.microphone: track], startSample: 0, cut: 4 * frame)

    let second = context.decodeWindow(Array(track.dropFirst(4 * frame)),
      source: .microphone, startSample: 4 * frame, cut: 4 * frame)
    let owned = second.ownedLines([text], normalize: { $0 })
    #expect(owned.map(\.text) == ["Right."])
    #expect(owned.map(\.encoderFrame) == [1])
  }

  @Test func suppressesOnlyAnAcousticallyOverlappingCopyOfThePriorBoundaryWord() {
    var context = MeetingChunkContext()
    let track = [Float](repeating: 0.1, count: 16 * frame)
    let previous = line(.microphone, [("the", 6...6), ("original", 7...7)])
    context.commit([.microphone: track], startSample: 0, cut: 8 * frame, lines: [previous])
    let window = context.decodeWindow(track, source: .microphone, startSample: 8 * frame, cut: 8 * frame)
    let duplicate = line(.microphone, [("Original", 7...9), ("notes.", 10...10)])
    let repeatAfterCut = line(.microphone, [("Original", 8...9), ("notes.", 10...10)])

    #expect(window.ownedLines([duplicate], normalize: { $0 }).map(\.text) == ["notes."])
    #expect(window.ownedLines([repeatAfterCut], normalize: { $0 }).map(\.text) == ["Original notes."])
  }

  private func line(_ source: MeetingAudioSource, _ words: [(String, ClosedRange<Int>)]) -> MeetingTranscriptLine {
    MeetingTranscriptLine(source: source, text: words.map(\.0).joined(separator: " "),
      encoderFrame: words[0].1.lowerBound, lastEncoderFrame: words[words.count - 1].1.upperBound,
      words: words.map { MeetingTranscriptLine.Word(text: $0.0, frame: $0.1.lowerBound, lastFrame: $0.1.upperBound) })
  }
}
