import AppKit
import Combine
import Core

@MainActor
final class MeetingEchoTest: ObservableObject {
  enum Stage: Equatable {
    case quiet, speaking

    var duration: Int { self == .quiet ? 8 : 4 }
  }

  enum Phase: Equatable {
    case idle, preparing, capturing(stage: Stage, secondsRemaining: Int), analyzing, cancelling
  }

  enum Calibration: Sendable {
    case saved(echoImprovementDB: Double)
    case unverifiedRoute(echoImprovementDB: Double)
    case unableToSave
    case declined(MeetingEchoCalibration.Reason)
  }

  struct Result: Sendable {
    let quiet: MeetingEchoDiagnostics.Report
    let speakingMicrophone: MeetingEchoDiagnostics.TrackLevel
    let calibration: Calibration
  }

  @Published private(set) var phase: Phase = .idle
  @Published private(set) var result: Result?
  @Published private(set) var error: String?
  @Published private(set) var applicationName: String?
  @Published private(set) var microphoneName: String?

  private var task: Task<Void, Never>?
  private var capture: MeetingAudioCapture?
  private var stopTask: Task<Void, Never>?

  var isRunning: Bool { phase != .idle }

  func start(application: NSRunningApplication, microphoneUID: String) {
    guard !isRunning else { return }
    clear()
    applicationName = application.localizedName
    microphoneName = MicrophoneDevices.available().first { $0.id == microphoneUID }?.name
    phase = .preparing
    let capture = MeetingAudioCapture(measuresCoverage: true)
    self.capture = capture
    task = Task { [weak self] in
      guard let self else { return }
      defer {
        self.capture = nil
        stopTask = nil
        task = nil
        phase = .idle
      }

      do {
        try Task.checkCancellation()
        try await capture.start(application: application, microphoneUID: microphoneUID)
        var verifiedRoute = MeetingEchoRoute.current(application: application, microphoneUID: microphoneUID)
        func checkRoute() {
          if let route = verifiedRoute,
            MeetingEchoRoute.current(application: application, microphoneUID: microphoneUID) != route
          {
            verifiedRoute = nil
          }
        }
        try await waitForStage(.quiet, application: application,
          microphoneUID: microphoneUID, capture: capture, checkRoute: checkRoute)
        let quiet = capture.takeDiagnosticWindow()
        try await waitForStage(.speaking, application: application,
          microphoneUID: microphoneUID, capture: capture, checkRoute: checkRoute)

        stopCapture()
        phase = .analyzing
        await stopTask?.value
        try Task.checkCancellation()
        let speaking = capture.snapshot(finishing: true)
        let worker = Task.detached(priority: .userInitiated) {
          let report = MeetingEchoDiagnostics.analyze(quiet)
          let voice = MeetingEchoDiagnostics.trackLevel(.microphone, in: speaking)
          let calibration = MeetingEchoCalibration.evaluate(quiet: quiet, speaking: speaking, report: report)
          return (report, voice, calibration)
        }
        let (report, voice, outcome) = await withTaskCancellationHandler {
          await worker.value
        } onCancel: {
          worker.cancel()
        }
        try Task.checkCancellation()
        result = Result(quiet: report, speakingMicrophone: voice,
          calibration: saveCalibration(outcome, for: verifiedRoute))
      } catch {
        stopCapture()
        await stopTask?.value
        if !Task.isCancelled, !(error is CancellationError) {
          self.error = error.localizedDescription
        }
      }
    }
  }

  func cancel() {
    guard let task, phase != .cancelling else { return }
    phase = .cancelling
    stopCapture()
    task.cancel()
  }

  func clear() {
    guard !isRunning else { return }
    result = nil
    error = nil
    applicationName = nil
    microphoneName = nil
  }

  private func waitForStage(
    _ stage: Stage, application: NSRunningApplication,
    microphoneUID: String, capture: MeetingAudioCapture, checkRoute: () -> Void
  ) async throws {
    let clock = ContinuousClock()
    let start = clock.now
    for elapsed in 0..<stage.duration {
      try Task.checkCancellation()
      phase = .capturing(stage: stage, secondsRemaining: stage.duration - elapsed)
      try await clock.sleep(until: start.advanced(by: .seconds(elapsed + 1)))
      if let failure = capture.failure { throw DictationError.invalidAudio(failure) }
      guard !application.isTerminated else {
        throw DictationError.invalidAudio("The selected app closed during the echo test.")
      }
      try MicrophoneDevices.requireAvailable(microphoneUID)
      checkRoute()
    }
  }

  private func saveCalibration(_ outcome: MeetingEchoCalibration.Outcome, for route: MeetingEchoRoute?) -> Calibration {
    switch outcome {
    case .accepted(let delaySamples, let improvement):
      guard let route else { return .unverifiedRoute(echoImprovementDB: improvement) }
      guard MeetingEchoCalibrationStore().save(delaySamples: delaySamples, for: route) else { return .unableToSave }
      return .saved(echoImprovementDB: improvement)
    case .declined(let reason):
      return .declined(reason)
    }
  }

  private func stopCapture() {
    guard stopTask == nil, let capture else { return }
    capture.stopAcceptingAudio()
    stopTask = Task { await capture.stop() }
  }
}
