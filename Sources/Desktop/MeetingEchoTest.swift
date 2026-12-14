import AppKit
import Combine
import Core

@MainActor
final class MeetingEchoTest: ObservableObject {
  enum Stage: Equatable {
    case quiet, speaking, tail

    static let overlapPrompt = "Please check the blue folder. Thanks."
    static let tailPrompt = "The red folder is ready."

    var duration: Int {
      switch self {
      case .quiet: return 8
      case .speaking: return 6
      case .tail: return 7
      }
    }

    var prompt: String? {
      switch self {
      case .quiet: return nil
      case .speaking: return Self.overlapPrompt
      case .tail: return Self.tailPrompt
      }
    }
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
    let tailMicrophone: MeetingEchoDiagnostics.TrackLevel
    let calibration: Calibration
    let assessment: MeetingEchoCalibration.FilterAssessment
    let filterSaved: Bool
    let routeVerified: Bool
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
    let selection = SpeechUse.liveTranscribe.selection()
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
        var observedRoute: MeetingEchoRoute?
        var routeChanged = false
        var quietRouteObserved = false
        var speakingRouteObserved = false
        func checkRoute(_ stage: Stage) {
          guard let route = MeetingEchoRoute.current(application: application, microphoneUID: microphoneUID)
          else { return }
          if let observedRoute, observedRoute != route { routeChanged = true }
          observedRoute = route
          if stage == .quiet { quietRouteObserved = true }
          if stage == .speaking { speakingRouteObserved = true }
        }
        try await waitForStage(.quiet, application: application,
          microphoneUID: microphoneUID, capture: capture, checkRoute: checkRoute)
        let quiet = capture.takeDiagnosticWindow()
        try await waitForStage(.speaking, application: application,
          microphoneUID: microphoneUID, capture: capture, checkRoute: checkRoute)
        let speaking = capture.takeDiagnosticWindow()
        try await waitForStage(.tail, application: application,
          microphoneUID: microphoneUID, capture: capture, checkRoute: checkRoute)

        stopCapture()
        phase = .analyzing
        await stopTask?.value
        try Task.checkCancellation()
        let tail = capture.snapshot(finishing: true)
        let verifiedRoute = quietRouteObserved && speakingRouteObserved && !routeChanged ? observedRoute : nil
        let savedDelay = verifiedRoute.flatMap { MeetingEchoCalibrationStore().delays[$0] }
        let worker = Task.detached(priority: .userInitiated) {
          let report = MeetingEchoDiagnostics.analyze(quiet)
          let voice = MeetingEchoDiagnostics.trackLevel(.microphone, in: speaking)
          let tailVoice = MeetingEchoDiagnostics.trackLevel(.microphone, in: tail)
          let calibration = MeetingEchoCalibration.evaluate(quiet: quiet, speaking: speaking, report: report)
          let preferredDelay: Int?
          if case .accepted(let measuredDelay, _) = calibration { preferredDelay = measuredDelay }
          else { preferredDelay = savedDelay }
          let assessment = await MeetingEchoCalibration.assessFilters(quiet: quiet, speaking: speaking, tail: tail,
            report: report, overlapPrompt: Stage.overlapPrompt, tailPrompt: Stage.tailPrompt,
            selection: selection, preferredDelaySamples: preferredDelay)
          return (report, voice, tailVoice, calibration, assessment)
        }
        let (report, voice, tailVoice, outcome, assessment) = await withTaskCancellationHandler {
          await worker.value
        } onCancel: {
          worker.cancel()
        }
        try Task.checkCancellation()
        let saved = saveCalibration(outcome, strategy: assessment.selectedStrategy, for: verifiedRoute)
        result = Result(quiet: report, speakingMicrophone: voice, tailMicrophone: tailVoice,
          calibration: saved.calibration, assessment: assessment, filterSaved: saved.filter,
          routeVerified: verifiedRoute != nil)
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
    microphoneUID: String, capture: MeetingAudioCapture, checkRoute: (Stage) -> Void
  ) async throws {
    let clock = ContinuousClock()
    let start = clock.now
    checkRoute(stage)
    for elapsed in 0..<stage.duration {
      try Task.checkCancellation()
      phase = .capturing(stage: stage, secondsRemaining: stage.duration - elapsed)
      try await clock.sleep(until: start.advanced(by: .seconds(elapsed + 1)))
      if let failure = capture.failure { throw DictationError.invalidAudio(failure) }
      guard !application.isTerminated else {
        throw DictationError.invalidAudio("The selected app closed during the echo test.")
      }
      try MicrophoneDevices.requireAvailable(microphoneUID)
      checkRoute(stage)
    }
  }

  private func saveCalibration(
    _ outcome: MeetingEchoCalibration.Outcome, strategy: MeetingEchoCalibration.Strategy?,
    for route: MeetingEchoRoute?
  ) -> (calibration: Calibration, filter: Bool) {
    let delay: Int?
    if case .accepted(let measuredDelay, _) = outcome { delay = measuredDelay }
    else { delay = nil }
    let saved = route.map { MeetingEchoCalibrationStore().save(delaySamples: delay, strategy: strategy, for: $0) }
    let calibration: Calibration
    switch outcome {
    case .accepted(_, let improvement):
      switch saved {
      case true?: calibration = .saved(echoImprovementDB: improvement)
      case false?: calibration = .unableToSave
      case nil: calibration = .unverifiedRoute(echoImprovementDB: improvement)
      }
    case .declined(let reason):
      calibration = .declined(reason)
    }
    return (calibration, saved == true && strategy != nil)
  }

  private func stopCapture() {
    guard stopTask == nil, let capture else { return }
    capture.stopAcceptingAudio()
    stopTask = Task { await capture.stop() }
  }
}
