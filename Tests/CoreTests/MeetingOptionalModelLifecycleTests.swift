import Foundation
import os
import Testing

@testable import Core

struct MeetingOptionalModelLifecycleTests {
  private enum TransferFailure: Error { case unavailable }

  @Test func neuralEchoDefaultsOnAndRespectsAnExplicitOptOut() throws {
    let suite = UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }

    #expect(MeetingModelSettings.neuralEchoEnabled(in: preferences))
    preferences.set(false, forKey: "meetingTranscript.neuralEcho")
    #expect(!MeetingModelSettings.neuralEchoEnabled(in: preferences))
    preferences.set(true, forKey: MeetingModelSettings.neuralEchoKey)
    #expect(MeetingModelSettings.neuralEchoEnabled(in: preferences))
  }

  @Test func speakerLabelsUseOneCommunityModelDownload() {
    let labels = MeetingOptionalModel.speakerDiarization
    #expect(labels.displayName == "pyannote Community-1")
    #expect(labels.downloadSizeBytes == 21_599_417)
    #expect(MeetingOptionalModel.allCases == [.neuralEcho, .speakerDiarization])
  }

  // Use only already verified local assets and the generated playback fixture.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["KBDCMD_SPEAKER_FIXTURES"] != nil))
  func communityLabelsPlaybackDuringCaptureAndFinishesWithNoPendingWords() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["KBDCMD_SPEAKER_FIXTURES"])
    let playback = URL(fileURLWithPath: path).appendingPathComponent("playback-only-playback.wav")
    let replay = try await MeetingQualityReplay(precision: .int8, options: .speakerLabels)
    let result = try await replay.run(playback: playback, microphone: nil, pauses: [], gaps: [])
    #expect(result.speakerCoverage.labeledWordsAtCommit > 0)
    #expect(result.speakerCoverage.labeledWordsAtStop > 0)
    #expect(result.turns.flatMap(\.words).allSatisfy { $0.speakerLabelStatus != .pending })
    #expect(result.turns.allSatisfy { $0.speakerID == 0 })
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["KBDCMD_SPEAKER_FIXTURES"] != nil))
  func returningPolishAndEnglishVoicesKeepTheirNumbersAndNeverLabelTheMic() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["KBDCMD_SPEAKER_FIXTURES"])
    let root = URL(fileURLWithPath: path)
    let replay = try await MeetingQualityReplay(precision: .int8, options: .speakerLabels)
    let result = try await replay.run(playback: root.appendingPathComponent("polish-english-playback.wav"),
      microphone: root.appendingPathComponent("polish-english-microphone.wav"), pauses: [], gaps: [])
    let local = result.turns.filter { $0.source == "microphone" }
    #expect(!local.isEmpty)
    #expect(local.allSatisfy { $0.speaker == "You" && $0.speakerID == nil })
    let words = result.turns.filter { $0.source == "call" }.flatMap(\.words)
    // The generated playback alternates Zosia, Samantha, Zosia, Samantha.
    let turns = [0..<4, 7..<11, 12..<16, 21..<24]
    let speakers = turns.map { seconds in
      Set(words.filter { seconds.contains($0.startSample / 16_000) }.compactMap(\.speakerID))
    }
    #expect(speakers == [[0], [1], [0], [1]])
    #expect(words.allSatisfy { $0.speakerLabelStatus != .pending })
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["KBDCMD_SPEAKER_FIXTURES"] != nil
    && ProcessInfo.processInfo.environment["KBDCMD_SPEECH_FIXTURES"] != nil
    && MeetingOptionalModel.neuralEcho.isDownloaded))
  func cohereKeepsTheLastReplyWithItsSpeakerBeforeTrailingSilence() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["KBDCMD_SPEAKER_FIXTURES"])
    let root = URL(fileURLWithPath: path)
    let replay = try await MeetingQualityReplay(precision: .int8, options: [.neuralEcho, .speakerLabels],
      speechModel: .cohereNano)
    let result = try await replay.run(playback: root.appendingPathComponent("polish-english-playback.wav"),
      microphone: root.appendingPathComponent("polish-english-microphone.wav"), pauses: [], gaps: [])
    let lastReply = result.turns.filter { $0.source == "call" }.flatMap(\.words).filter { $0.startSample >= 20 * 16_000 }
    #expect(lastReply.count >= 4)
    #expect(lastReply.allSatisfy { $0.speakerID == 1 })
    #expect(lastReply.allSatisfy { $0.startSample < 23 * 16_000 })
  }

  @Test func downloadBlocksDeletionOfTheSameModelAndRecoversAfterCancellation() async throws {
    let cache = temporaryCache()
    defer { try? FileManager.default.removeItem(at: cache) }
    let started = AsyncStream<Void>.makeStream()
    let resume = AsyncStream<Void>.makeStream()
    let firstEchoTransfer = OSAllocatedUnfairLock(initialState: true)
    let timeout = Task {
      do { try await Task.sleep(for: .seconds(10)) } catch { return }
      started.continuation.finish()
      resume.continuation.finish()
    }
    defer {
      timeout.cancel()
      resume.continuation.finish()
    }

    let transcriber = ParakeetTranscriber(meetingModelCache: cache) { model, _, _ in
      if model == .neuralEcho, firstEchoTransfer.withLock({ isFirst in
        let shouldPause = isFirst
        isFirst = false
        return shouldPause
      }) {
        started.continuation.yield(())
        for await _ in resume.stream { break }
        try Task.checkCancellation()
      }
      throw TransferFailure.unavailable
    }
    let transfer = Task {
      defer { started.continuation.finish() }
      try await transcriber.downloadMeetingModel(.neuralEcho)
    }
    defer { transfer.cancel() }
    var startedIterator = started.stream.makeAsyncIterator()
    let didStart = await startedIterator.next() != nil
    try #require(didStart)
    #expect(await transcriber.meetingModelState(.neuralEcho) == .preparingDownload)
    #expect(await transcriber.meetingModelState(.speakerDiarization) == .notDownloaded)

    await #expect(throws: DictationError.self) {
      try await transcriber.deleteMeetingModel(.neuralEcho)
    }
    let unloadedWhileDownloading = await transcriber.unloadMeetingModel(.neuralEcho)
    #expect(!unloadedWhileDownloading)
    #expect(await transcriber.meetingModelState(.neuralEcho) == .preparingDownload)

    await #expect(throws: TransferFailure.self) {
      try await transcriber.downloadMeetingModel(.speakerDiarization)
    }
    #expect(await transcriber.meetingModelState(.speakerDiarization) == .notDownloaded)

    transfer.cancel()
    await #expect(throws: CancellationError.self) { try await transfer.value }
    resume.continuation.finish()
    await #expect(throws: TransferFailure.self) {
      try await transcriber.downloadMeetingModel(.neuralEcho)
    }
    #expect(await transcriber.meetingModelState(.neuralEcho) == .notDownloaded)
  }

  @Test func manualLoadPreparesOnlyTheRequestedMissingModel() async throws {
    let cache = temporaryCache()
    defer { try? FileManager.default.removeItem(at: cache) }
    let requests = OSAllocatedUnfairLock(initialState: [MeetingOptionalModel]())
    let transcriber = ParakeetTranscriber(meetingModelCache: cache) { model, _, _ in
      requests.withLock { $0.append(model) }
      throw TransferFailure.unavailable
    }

    await #expect(throws: TransferFailure.self) {
      try await transcriber.loadMeetingModel(.speakerDiarization)
    }
    #expect(requests.withLock { $0 } == [.speakerDiarization])
    #expect(await transcriber.meetingModelState(.neuralEcho) == .notDownloaded)
    #expect(await transcriber.meetingModelState(.speakerDiarization) == .notDownloaded)
    #expect(await transcriber.loadedMeetingModelIdentity(.neuralEcho) == nil)
    #expect(await transcriber.loadedMeetingModelIdentity(.speakerDiarization) == nil)
  }

  @Test func meetingFallsBackWhenTheSelectedModelCannotBePrepared() async throws {
    let cache = temporaryCache()
    defer { try? FileManager.default.removeItem(at: cache) }
    let requests = OSAllocatedUnfairLock(initialState: [MeetingOptionalModel]())
    let transcriber = ParakeetTranscriber(meetingModelCache: cache) { model, _, _ in
      requests.withLock { $0.append(model) }
      throw TransferFailure.unavailable
    }
    let session = UUID()
    let options = try await transcriber.prepareMeetingProcessing(.speakerLabels, sessionID: session)
    #expect(options.isEmpty)
    #expect(requests.withLock { $0 } == [.speakerDiarization])
    let unavailableModelIsReserved = await transcriber.meetingModelIsInUse(.speakerDiarization)
    #expect(!unavailableModelIsReserved)
    try await transcriber.deleteMeetingModel(.speakerDiarization)
    #expect(await transcriber.meetingModelState(.speakerDiarization) == .notDownloaded)
    await transcriber.endMeetingProcessing(sessionID: session)
  }

  private func temporaryCache() -> URL {
    FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("kbdcmd-meeting-models-\(UUID().uuidString)", isDirectory: true)
  }
}
