import Foundation
import os
import Testing

@testable import Core

struct MeetingOptionalModelLifecycleTests {
  private enum TransferFailure: Error { case unavailable }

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
