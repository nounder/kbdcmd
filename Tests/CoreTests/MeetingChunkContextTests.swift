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

  @Test func removesACopyRetimedPastTheBoundaryWhenBothHypothesesAgreeOnWhatFollows() {
    let track = [Float](repeating: 0.1, count: 32 * frame)
    var context = MeetingChunkContext()
    let first = context.decodeWindow(track, source: .call, startSample: 0, cut: 16 * frame)
    let previous = line(.call, [("results", 12...14), ("to", 15...15), ("the", 17...17), ("manager", 18...21)])
    let retained = first.ownedLines([previous], normalize: { $0 })
    context.commit([.call: track], startSample: 0, cut: 16 * frame, lines: retained,
      lookahead: [.call: first.lookaheadWords(in: [previous])])

    let second = context.decodeWindow(track, source: .call, startSample: 16 * frame, cut: 16 * frame)
    let retimed = line(.call, [("results", 12...15), ("to", 17...17), ("the", 19...19), ("manager", 20...23)])
    let repeated = line(.call, [("results", 12...14), ("to", 15...15), ("to", 17...17),
      ("the", 19...19), ("manager", 20...23)])
    let diverging = line(.call, [("results", 12...14), ("to", 17...17), ("review", 19...22), ("them", 23...23)])

    #expect(second.ownedLines([retimed], normalize: { $0 }).map(\.text) == ["the manager"])
    #expect(second.ownedLines([repeated], normalize: { $0 }).map(\.text) == ["to the manager"])
    #expect(second.ownedLines([diverging], normalize: { $0 }).map(\.text) == ["to review them"])
  }

  @Test func usesBothDecodesToRecoverAudioOmittedByTheContextualJoin() {
    let track = [Float](repeating: 0.1, count: 64 * frame)
    var context = MeetingChunkContext()
    let first = context.decodeWindow(track, source: .call, startSample: 0, cut: 16 * frame)
    let previous = line(.call, [("of", 15...15), ("the", 17...17), ("new", 18...19), ("door.", 20...23)])
    let retained = first.ownedLines([previous], normalize: { $0 })
    context.commit([.call: track], startSample: 0, cut: 16 * frame, lines: retained,
      lookahead: [.call: first.lookaheadWords(in: [previous])])

    let second = context.decodeWindow(track, source: .call, startSample: 16 * frame, cut: 48 * frame)
    let contextual = line(.call, [("Thanks.", 61...65)])
    let owned = second.ownedLines([contextual], normalize: { $0 })
    let plain = line(.call, [("the", 3...3), ("new", 4...5), ("door.", 6...42), ("Thanks.", 44...48)])
    let disagreement = line(.call, [("the", 3...3), ("new", 4...5), ("wall.", 6...8)])
    let alreadySpoken = line(.call, [("the", 17...17), ("new", 18...19), ("door.", 20...23)])

    #expect(second.needsPrefixRecovery(owned))
    let recovered = second.recoveringPrefix(from: [plain], before: owned, normalize: { $0 })
    #expect(recovered.map(\.text) == ["the new door.", "Thanks."])
    #expect(recovered.map(\.encoderFrame) == [3, 45])
    #expect(recovered.first?.lastEncoderFrame == 7)
    #expect(second.recoveringPrefix(from: [disagreement], before: owned, normalize: { $0 }) == owned)
    #expect(!second.needsPrefixRecovery(second.ownedLines([alreadySpoken], normalize: { $0 })))
  }

  @Test func avoidsRecoveringOnlyPartOfANormalizedAmount() {
    let track = [Float](repeating: 0.1, count: 40 * frame)
    var context = MeetingChunkContext()
    let first = context.decodeWindow(track, source: .call, startSample: 0, cut: 16 * frame)
    let previous = line(.call, [("want", 15...15), ("about", 17...17), ("twenty", 18...19)])
    let retained = first.ownedLines([previous], normalize: InverseTextNormalizer.normalize)
    context.commit([.call: track], startSample: 0, cut: 16 * frame, lines: retained,
      lookahead: [.call: first.lookaheadWords(in: [previous])])

    let second = context.decodeWindow(track, source: .call, startSample: 16 * frame, cut: 24 * frame)
    let owned = second.ownedLines([line(.call, [("Thanks.", 31...31)])], normalize: InverseTextNormalizer.normalize)
    let words = line(.call, [("about", 1...1), ("twenty", 2...3), ("five", 4...4), ("dollars", 5...7)])
    let isolated = words.keepingWords(in: words.words.indices, normalize: InverseTextNormalizer.normalize)

    #expect(isolated.text == "about $25")
    #expect(second.needsPrefixRecovery(owned))
    #expect(second.recoveringPrefix(from: [isolated], before: owned,
      normalize: InverseTextNormalizer.normalize) == owned)
  }

  private func line(_ source: MeetingAudioSource, _ words: [(String, ClosedRange<Int>)]) -> MeetingTranscriptLine {
    MeetingTranscriptLine(source: source, text: words.map(\.0).joined(separator: " "),
      encoderFrame: words[0].1.lowerBound, lastEncoderFrame: words[words.count - 1].1.upperBound,
      words: words.map { MeetingTranscriptLine.Word(text: $0.0, frame: $0.1.lowerBound, lastFrame: $0.1.upperBound) })
  }
}
