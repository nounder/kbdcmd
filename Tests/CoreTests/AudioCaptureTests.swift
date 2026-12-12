import AVFoundation
import Foundation
import Testing

@testable import Core

struct AudioCaptureTests {
  // Exercise the real observer, serial queue and session checks with no microphone access.
  private final class Input {
    let queue = DispatchQueue(label: "test.dictation.input")
    var selections = 0
    var starts = 0
    var stops = 0
    var source = NSObject()
    var configured = false
    var process: ((AVAudioPCMBuffer, AVAudioConverter) -> Void)?

    func makeCapture() -> AudioCapture {
      AudioCapture(queue: queue, selectedMicrophone: {
        dispatchPrecondition(condition: .onQueue(self.queue))
        self.selections += 1
        return "selected"
      }) { uid, _, process in
        #expect(uid == "selected")
        self.starts += 1
        self.source = NSObject()
        self.process = process
        return AudioCapture.RunningInput(source: self.source, isConfigured: { self.configured }) {
          self.stops += 1
        }
      }
    }

    func deliverAudio() throws {
      let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
      let converter = try #require(AVAudioConverter(from: format, to: format))
      let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
      buffer.frameLength = buffer.frameCapacity
      buffer.floatChannelData?[0].update(repeating: 0.1, count: Int(buffer.frameLength))
      queue.sync { process?(buffer, converter) }
    }

    func waitForConfigurationCheck() async {
      await withCheckedContinuation { continuation in
        queue.asyncAfter(deadline: .now() + 0.4) { continuation.resume() }
      }
    }

    func notify(times: Int = 1) {
      queue.sync {
        for _ in 0..<times {
          NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: source)
        }
      }
      queue.sync {}
    }
  }

  @Test func startupNotificationsKeepAnInputThatDeliversAudio() async throws {
    let input = Input()
    input.configured = true
    let capture = input.makeCapture()
    capture.start(generation: 1)
    defer {
      capture.stop()
      input.queue.sync {}
    }

    try input.deliverAudio()
    input.notify(times: 5)
    capture.resetBuffer()
    try input.deliverAudio()
    await input.waitForConfigurationCheck()
    #expect(input.starts == 1)
    #expect(input.stops == 0)
    #expect(capture.snapshot().count == 16_000)
    #expect(capture.isRunning)
  }

  @Test func stalledInputRestartsEvenIfStillConfigured() async {
    let input = Input()
    input.configured = true
    let capture = input.makeCapture()
    capture.start(generation: 1)
    input.notify(times: 2)
    await input.waitForConfigurationCheck()
    #expect(input.starts == 2)
    #expect(input.stops == 1)
    capture.stop()
    input.queue.sync {}
  }

  @Test func duplicateNotificationsCannotStopTheReplacementEngine() {
    let input = Input()
    let capture = input.makeCapture()
    capture.start(generation: 1)
    input.notify(times: 2)
    #expect(input.selections == 1)
    #expect(input.starts == 2)
    #expect(input.stops == 1)
    #expect(capture.isRunning)
    capture.stop()
    input.notify()
    #expect(input.starts == 2)
    #expect(input.stops == 2)
  }

  @Test @MainActor func repeatedChangesWithoutAudioStopAfterThreeRetries() async {
    let input = Input()
    let capture = input.makeCapture()
    var failedSessions: [UInt] = []
    capture.onFailure = { generation, message in
      #expect(!message.isEmpty)
      failedSessions.append(generation)
    }
    capture.start(generation: 1)
    for _ in 0..<12 { input.notify() }
    // Drain the failure callback that the audio queue delivered to the main queue.
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    #expect(failedSessions == [1])
    #expect(input.starts == 4)
    #expect(input.stops == 4)
    #expect(!capture.isRunning)

    capture.start(generation: 2)
    input.notify()
    #expect(input.selections == 2)
    #expect(capture.isRunning)
    #expect(input.starts == 6)
    capture.stop()
    input.queue.sync {}
  }

  @Test func cancelledHoldDoesNotOpenTheMicrophoneWhenDeviceLookupIsQueued() {
    let input = Input()
    let capture = input.makeCapture()
    input.queue.sync {
      capture.start(generation: 1)
      capture.stop()
      capture.start(generation: 2)
    }
    input.queue.sync {}
    #expect(input.selections == 1)
    #expect(input.starts == 1)
    #expect(capture.isRunning)
    capture.stop()
    input.queue.sync {}
  }

  @Test func stableAudioAllowsLaterDeviceChangesAndKeepsSamples() throws {
    let input = Input()
    let capture = input.makeCapture()
    capture.start(generation: 1)
    defer {
      capture.stop()
      input.queue.sync {}
    }
    for _ in 0..<3 { input.notify() }

    try input.deliverAudio()
    input.notify()
    #expect(input.starts == 5)
    #expect(capture.isRunning)
    #expect(capture.snapshot().count == 16_000)
  }
}
