import AppKit
import Foundation
import os

// Drives FnStateMachine from the CGEvent tap and executes its effects. All
// handle* methods are called from the tap callback on the main run loop and
// must only flip state and dispatch — audio and CoreML work runs on
// ParakeetTranscriber (an actor) or dispatched main-queue blocks.
public final class DictationController {
  public static let shared = DictationController()

  private static let minSpeechSamples = 4_800

  private let log = Logger(subsystem: "org.libred.kbdcmd", category: "dictation")

  private var machine = FnStateMachine()
  private var fnWasDown = false
  private var fnModifierDown = false
  private enum FnToggleGesture { case none, stopOnRelease, justStarted }
  private var fnToggleGesture = FnToggleGesture.none
  private var shortcutInput = TranscribeShortcutInput()
  public var transcribeShortcut = DictationSettings.transcribeShortcut {
    didSet { DictationSettings.transcribeShortcut = transcribeShortcut }
  }
  public var isEditingTranscribeShortcut = false
  private var holdTimer: DispatchWorkItem?
  private var tapTimer: DispatchWorkItem?
  private var maxSessionTimer: DispatchWorkItem?
  private var transcribeTask: Task<Void, Never>?
  private var previewTask: Task<Void, Never>?
  private var startCueGeneration = 0
  private var isStartCuePlaying = false
  // Bumped per session so a cancelled preview loop that is already awaiting a
  // transcription cannot write its stale text into the next session's overlay.
  private var previewGeneration = 0

  private let capture = AudioCapture()
  private let overlay = DictationOverlayController.shared
  private let systemAudioMuter = SystemAudioMuter.shared

  private init() {
    capture.onLevel = { [weak self] level in
      self?.overlay.model.pushLevel(level)
    }
    capture.onFailure = { [weak self] message in
      self?.fail(message)
    }
  }

  public var isEnabled: Bool { DictationSettings.enabled }

  public var isEngaged: Bool { machine.isEngaged }

  // The model stays resident once loaded; load it at launch when already
  // downloaded so the first dictation is instant.
  public func activate() {
    if transcribeShortcut == .fn {
      warnAboutGlobeSettingIfNeeded()
    }
    guard DictationSettings.modelUnloadDelay != .immediately else { return }
    let precision = DictationSettings.encoderPrecision
    if ModelDownloader.modelsPresent(precision: precision) {
      Task {
        try? await ParakeetTranscriber.shared.prepare(precision: precision)
        try? await ParakeetTranscriber.shared.warmUp()
      }
    }
  }

  /// Stops any active session and restores system audio during app shutdown.
  public func deactivate() {
    holdTimer?.cancel()
    tapTimer?.cancel()
    maxSessionTimer?.cancel()
    previewTask?.cancel()
    transcribeTask?.cancel()
    if capture.isRunning {
      capture.stop()
    }
    invalidateStartCue()
    systemAudioMuter.restore()
    overlay.hide()
    fnWasDown = false
    fnModifierDown = false
    fnToggleGesture = .none
    shortcutInput = TranscribeShortcutInput()
    machine = FnStateMachine(config: machine.config)
    Task { await ParakeetTranscriber.shared.setSessionActive(false) }
  }

  public func handleFnFlagChange(isDown: Bool, meetingShortcutAvailable: Bool = false) -> Bool {
    guard isDown != fnWasDown else { return false }
    if isDown {
      guard isEnabled, !isEditingTranscribeShortcut, transcribeShortcut == .fn else { return false }
    }
    fnWasDown = isDown
    if isDown && meetingShortcutAvailable {
      switch machine.state {
      case .toggleActive:
        // Wait to see if the held Fn becomes Fn+M before stopping dictation.
        fnToggleGesture = .stopOnRelease
        return true
      case .awaitingSecondTap:
        fnToggleGesture = .justStarted
      default: break
      }
    }
    if !isDown {
      let stopsToggle = fnToggleGesture == .stopOnRelease
      fnToggleGesture = .none
      if stopsToggle {
        if case .toggleActive = machine.state {
          dispatch(.fnDown)
          dispatch(.fnUp)
        }
        return true
      }
    }
    return dispatch(isDown ? .fnDown : .fnUp)
  }

  func interceptTranscribeShortcut(type: CGEventType, event: CGEvent) -> Bool {
    let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
    if type == .flagsChanged && TranscribeShortcut.isFnKey(code) {
      fnModifierDown = event.flags.contains(.maskSecondaryFn)
    }
    let flags = shortcutFlags(from: event.flags)

    switch type {
    case .keyDown:
      // Dictation can emit Command-V and typed text. Never trigger on our own events.
      guard event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else { return false }
      let shortcut = transcribeShortcut != .fn && !isEditingTranscribeShortcut && isEnabled
        ? transcribeShortcut : nil
      let result = shortcutInput.keyDown(
        code, flags: flags,
        isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
        shortcut: shortcut
      )
      if result == .pressed { dispatch(.fnDown) }
      return result != .ignored
    case .keyUp:
      guard event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else { return false }
      let result = shortcutInput.keyUp(code)
      if result == .released { dispatch(.fnUp) }
      return result != .ignored
    case .flagsChanged:
      if shortcutInput.modifiersChanged(flags) { dispatch(.fnUp) }
      return false
    default:
      return false
    }
  }

  func shortcutFlags(from flags: CGEventFlags) -> CGEventFlags {
    fnModifierDown ? flags.union(.maskSecondaryFn) : flags.subtracting(.maskSecondaryFn)
  }

  func handleMeetingShortcut(keyCode: Int64) {
    let gesture = fnToggleGesture
    fnToggleGesture = .none
    if gesture == .justStarted, case .toggleActive = machine.state {
      dispatch(.keyDown(keyCode: machine.config.cancelKeyCode))
    } else if machine.isEngaged {
      dispatch(.keyDown(keyCode: keyCode))
    }
  }

  public func handleKeyDown(keyCode: Int64) -> Bool {
    dispatch(.keyDown(keyCode: keyCode))
  }

  public func handleOtherModifierChange() {
    guard transcribeShortcut == .fn else { return }
    _ = dispatch(.otherModifierChanged)
  }

  @discardableResult
  private func dispatch(_ event: FnStateMachine.Event) -> Bool {
    machine.config.holdEnabled = DictationSettings.holdEnabled
    machine.config.doubleTapEnabled = DictationSettings.doubleTapEnabled
    machine.config.shortcutBehavior = DictationSettings.shortcutBehavior
    machine.config.cancelKeyCode = DictationSettings.cancelShortcut.rawValue

    let stateBefore = machine.state
    let starting = event == .fnDown && stateBefore == .idle
    let output = machine.handle(
      event, at: ProcessInfo.processInfo.systemUptime,
      modelAvailable: !starting || modelIsAvailable
    )
    if machine.state != stateBefore {
      let eventDescription = if case .keyDown = event {
        "keyDown"
      } else {
        String(describing: event)
      }
      log.info(
        "\(eventDescription, privacy: .public) -> \(String(describing: self.machine.state), privacy: .public), effects: \(String(describing: output.effects), privacy: .public)"
      )
    }
    for effect in output.effects {
      perform(effect)
    }
    if case .idle = machine.state {
      Task { await ParakeetTranscriber.shared.setSessionActive(false) }
    }
    return output.consumeEvent
  }

  private func perform(_ effect: FnStateMachine.Effect) {
    switch effect {
    case .startCapture:
      warmModelSoon()
      startCaptureSoon()
    case .showModelUnavailable:
      if DictationModelStatus.shared.state.isDownloading {
        overlay.showErrorAndHide("Model download in progress. Try again when it finishes.")
      } else if modelIsAvailable {
        overlay.showErrorAndHide("Model ready. Use your shortcut again to dictate.")
      } else {
        overlay.showErrorAndHide(modelSetupMessage)
      }
    case .showRecordingTimedOut:
      overlay.showErrorAndHide("Recording discarded after reaching the time limit.")
    case .discardCapture:
      previewTask?.cancel()
      previewTask = nil
      if capture.isRunning {
        capture.stop()
      }
      invalidateStartCue()
      systemAudioMuter.restore()
    case .playStartCue:
      playStartCueThenMute()
    case .showHoldOverlay:
      if !isStartCuePlaying {
        _ = muteSystemAudioForListening()
      }
      overlay.show()
      if capture.isRunning {
        capture.resetBuffer()
      }
      startPreviewLoop()
    case .showToggleOverlay:
      if !isStartCuePlaying {
        _ = muteSystemAudioForListening()
      }
      overlay.show()
    case .hideOverlay:
      invalidateStartCue()
      systemAudioMuter.restore()
      overlay.hide()
    case .armHoldTimer(let delay):
      holdTimer = arm(replacing: holdTimer, delay: delay, event: .holdTimerFired)
    case .cancelHoldTimer:
      holdTimer?.cancel()
      holdTimer = nil
    case .armTapTimer(let delay):
      tapTimer = arm(replacing: tapTimer, delay: delay, event: .tapTimerFired)
    case .cancelTapTimer:
      tapTimer?.cancel()
      tapTimer = nil
    case .armMaxSessionTimer(let delay):
      maxSessionTimer = arm(replacing: maxSessionTimer, delay: delay, event: .maxSessionTimerFired)
    case .cancelMaxSessionTimer:
      maxSessionTimer?.cancel()
      maxSessionTimer = nil
    case .beginToggleSession:
      beginToggleSession()
    case .finishHoldSession:
      finishSession(toggle: false)
    case .finishToggleSession:
      finishSession(toggle: true)
    case .cancelToggleSession:
      previewTask?.cancel()
      previewTask = nil
      capture.stop()
      invalidateStartCue()
      systemAudioMuter.restore()
      overlay.hide()
    }
  }

  private func arm(
    replacing current: DispatchWorkItem?, delay: TimeInterval, event: FnStateMachine.Event
  ) -> DispatchWorkItem {
    current?.cancel()
    let work = DispatchWorkItem { [weak self] in
      self?.dispatch(event)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    return work
  }

  private var canStartCapture: Bool {
    machine.isEngaged && machine.state != .awaitingModelSetup && !capture.isRunning
  }

  private func startCaptureIfPermitted() {
    guard canStartCapture else { return }
    switch MicPermission.status {
    case .granted:
      capture.start()
    case .undetermined:
      MicPermission.request { [weak self] granted in
        guard let self, self.canStartCapture else { return }
        if granted {
          self.startCaptureIfPermitted()
        } else {
          self.fail("Microphone access denied")
        }
      }
    case .denied:
      MicPermission.openSystemSettings()
      fail("Microphone access denied — enable in System Settings")
    }
  }

  private func startCaptureSoon() {
    DispatchQueue.main.async { [weak self] in
      self?.startCaptureIfPermitted()
    }
  }

  private func warmModelSoon() {
    let precision = DictationSettings.encoderPrecision
    Task {
      await ParakeetTranscriber.shared.setSessionActive(true)
      try? await ParakeetTranscriber.shared.prepare(precision: precision)
    }
  }

  private var modelIsAvailable: Bool {
    !DictationModelStatus.shared.state.isDownloading &&
      ModelDownloader.modelsPresent(precision: DictationSettings.encoderPrecision)
  }

  private func beginToggleSession() {
    DispatchQueue.main.async { [weak self] in
      guard let self, case .toggleActive = self.machine.state else { return }
      if self.capture.isRunning {
        self.capture.resetBuffer()
      } else {
        self.startCaptureIfPermitted()
      }
      self.startPreviewLoop()
    }
  }

  private func finishSession(toggle: Bool) {
    previewTask?.cancel()
    previewTask = nil
    invalidateStartCue()
    let insertMode = DictationSettings.insertMode
    let pasteProcessID = insertMode == .paste ? TextInserter.frontmostProcessID : nil
    overlay.setPhase(.transcribing)
    capture.stop { [weak self] samples in
      guard let self, case .transcribing = self.machine.state else { return }
      self.systemAudioMuter.restore()
      DictationFeedbackSound.shared.playStop()
      self.transcribe(samples, toggle: toggle, insertMode: insertMode, pasteProcessID: pasteProcessID)
    }
  }

  private func playStartCueThenMute() {
    startCueGeneration &+= 1
    let generation = startCueGeneration
    isStartCuePlaying = true
    DictationFeedbackSound.shared.playStart { [weak self] in
      guard let self, self.startCueGeneration == generation else { return }
      self.isStartCuePlaying = false
      guard self.isPreviewableState else { return }
      _ = self.muteSystemAudioForListening()
    }
  }

  private func invalidateStartCue() {
    startCueGeneration &+= 1
    isStartCuePlaying = false
  }

  private func muteSystemAudioForListening() -> Bool {
    guard DictationSettings.muteSystemAudioWhileListening else { return false }
    return systemAudioMuter.mute()
  }

  private func transcribe(
    _ samples: [Float], toggle: Bool, insertMode: DictationSettings.InsertMode, pasteProcessID: pid_t?
  ) {
    guard samples.count >= Self.minSpeechSamples else {
      overlay.hide()
      dispatch(.sessionCompleted)
      return
    }
    transcribeTask = Task { [weak self] in
      guard let self else { return }
      do {
        // Remember the target before inference. Accessibility calls run off the event tap.
        let target = insertMode == .type ? TextInserter.focusedElement() : nil
        let pasteTarget = TextInserter.PasteTarget.capture(for: pasteProcessID)
        try await self.ensureModelsReady()
        let text =
          toggle
          ? try await ParakeetTranscriber.shared.finishPreviewSession(samples: samples)
          : try await ParakeetTranscriber.shared.transcribe(samples)
        try Task.checkCancellation()
        let insertedDirectly = insertMode == .type ? try TextInserter.insertDirectly(text, into: target) : false
        try await MainActor.run {
          guard !Task.isCancelled else { return }
          let inserted = insertMode == .paste ? try TextInserter.paste(text, into: pasteTarget) : insertedDirectly
          if inserted {
            self.overlay.hide()
          } else {
            self.overlay.showInsertionFailure(transcript: text)
          }
          self.dispatch(.sessionCompleted)
        }
      } catch {
        await MainActor.run {
          guard !Task.isCancelled else { return }
          self.overlay.showErrorAndHide(self.shortMessage(for: error))
          self.dispatch(.sessionCompleted)
        }
      }
    }
  }

  private func ensureModelsReady() async throws {
    let precision = DictationSettings.encoderPrecision
    if await ParakeetTranscriber.shared.isPrepared {
      return
    }
    try await ParakeetTranscriber.shared.prepare(precision: precision)
  }

  private var isPreviewableState: Bool {
    switch machine.state {
    case .holdRecording, .toggleActive: return true
    default: return false
    }
  }

  private func startPreviewLoop() {
    previewTask?.cancel()
    previewTask = nil
    let generation = previewGeneration &+ 1
    previewGeneration = generation
    previewTask = Task { [weak self] in
      guard let self else { return }
      do {
        try await self.ensureModelsReady()
      } catch {
        return
      }
      await ParakeetTranscriber.shared.beginPreviewSession()
      while !Task.isCancelled {
        guard self.previewGeneration == generation else { return }
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard self.isPreviewableState else { return }
        let samples = self.capture.snapshot()
        guard
          let update = try? await ParakeetTranscriber.shared.previewUpdate(samples: samples)
        else { continue }
        await MainActor.run {
          guard self.isPreviewableState, self.previewGeneration == generation else { return }
          self.overlay.model.committedText = update.committed
          self.overlay.model.volatileText = update.volatile
        }
      }
    }
  }

  private func fail(_ message: String) {
    holdTimer?.cancel()
    holdTimer = nil
    tapTimer?.cancel()
    tapTimer = nil
    maxSessionTimer?.cancel()
    maxSessionTimer = nil
    previewTask?.cancel()
    previewTask = nil
    if capture.isRunning {
      capture.stop()
    }
    invalidateStartCue()
    systemAudioMuter.restore()
    overlay.showErrorAndHide(message)
    machine = FnStateMachine(config: machine.config)
    Task { await ParakeetTranscriber.shared.setSessionActive(false) }
  }

  private func shortMessage(for error: Error) -> String {
    if let dictationError = error as? DictationError {
      switch dictationError {
      case .modelsMissing, .modelIntegrityFailed: return modelSetupMessage
      case .downloadFailed: return "Model download failed"
      case .invalidAudio(let detail): return detail
      case .processingFailed: return "Transcription failed"
      }
    }
    return error.localizedDescription
  }

  private var modelSetupMessage: String {
    if Bundle.main.bundleIdentifier == "org.libred.kbdcmd" {
      return "Download the dictation model in Kbdcmd Settings."
    }
    return "Run kbdcmd dictation download to set up dictation."
  }

  private func warnAboutGlobeSettingIfNeeded() {
    let usage = UserDefaults(suiteName: "com.apple.HIToolbox")?
      .object(forKey: "AppleFnUsageType") as? Int
    if let usage, usage != 0 {
      debugLog(
        "dictation: 'Press Globe key to' is set (AppleFnUsageType=\(usage)); "
          + "set it to 'Do Nothing' in System Settings > Keyboard to avoid conflicts")
    }
  }
}
