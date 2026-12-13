import AppKit
import Combine
import Core
import SwiftUI

enum MeetingTranscriptStyle {
  static let horizontalPadding: CGFloat = 15
  static let verticalPadding: CGFloat = 12
  static let toolbarContentHeight: CGFloat = 28
  static let toolbarVerticalPadding: CGFloat = 7
  static let rowSpacing: CGFloat = 10
  static let timestampSpacing: CGFloat = 9
  static let timestampGlyphWidth: CGFloat = 7

  static func timestampWidth(for length: Int, glyphWidth: CGFloat = timestampGlyphWidth) -> CGFloat {
    glyphWidth * CGFloat(length) + 4
  }

  static func attributedLine(_ line: MeetingTranscriptLine) -> AttributedString {
    var label = AttributedString("\(line.speakerLabel):")
    label.inlinePresentationIntent = .stronglyEmphasized
    label.foregroundColor = Color(SpeakerTint(source: line.source))
    return label + AttributedString(" \(line.text)")
  }

  private struct SpeakerTint: ShapeStyle, Hashable {
    let source: MeetingAudioSource

    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
      source.tint(in: environment.colorScheme).resolve(in: environment)
    }
  }
}

@MainActor
final class MeetingTranscription: ObservableObject {
  private static let timestampsKey = "meetingTranscript.showTimestamps"
  private static let lastApplicationKey = "meetingTranscript.lastApplication"

  enum Phase {
    case idle, preparing, buffering, transcribing, pausing, paused, resuming, finishing

    var canPause: Bool { self == .buffering || self == .transcribing }

    var canStop: Bool {
      switch self {
      case .buffering, .transcribing, .pausing, .paused, .resuming: return true
      case .idle, .preparing, .finishing: return false
      }
    }

    var progressLabel: String? {
      switch self {
      case .preparing: return "Opening audio capture…"
      case .buffering: return "Recording while the model loads…"
      case .pausing: return "Pausing…"
      case .resuming: return "Resuming…"
      case .finishing: return "Finishing…"
      case .idle, .transcribing, .paused: return nil
      }
    }
  }

  private struct Session {
    let id = UUID()
    let application: NSRunningApplication
    let applicationName: String
    let microphoneUID: String?
    let speech: SpeechSelection
    let processing: MeetingProcessingOptions
    let neuralEchoFallback: Bool
    let refinementRequested: Bool
    let refinementAudio: MeetingRefinementAudio?
    var title: String?
    var startedAt: Date?
    var stopRequested = false
    var optionalPreparationCompleted = false
  }

  @Published private(set) var phase: Phase = .idle
  @Published private(set) var transcript = LiveMeetingTranscript(formatLine: MeetingTranscriptStyle.attributedLine)
  @Published private(set) var error: String?
  @Published private(set) var processingNotice: String?
  @Published private(set) var preparingProcessing = false
  @Published private(set) var savedTranscript: MeetingTranscriptArchive.Entry?
  @Published var liveTitleDraft: String?
  let archiveDidChange = PassthroughSubject<MeetingTranscriptArchive.Entry, Never>()
  @Published var microphone = true
  @Published var refineAfterStop = false
  @Published var selectedApplication: NSRunningApplication?
  @Published var showsTimestamps = UserDefaults.standard.bool(forKey: MeetingTranscription.timestampsKey) {
    didSet { UserDefaults.standard.set(showsTimestamps, forKey: Self.timestampsKey) }
  }
  let meters = MeetingAudioMeters()
  let echoTest = MeetingEchoTest()
  let archive: MeetingTranscriptArchive

  private var task: Task<Void, Never>?
  private var meterTask: Task<Void, Never>?
  private var previewDelay: Task<Void, Never>?
  private var session: Session?
  private var capture: MeetingAudioCapture?
  private var captureStopTask: Task<Void, Never>?
  private var optionalPreparationTask: Task<MeetingProcessingOptions, Error>?
  @Published private var refinementTask: Task<[MeetingTranscriptLine], Error>?
  private var resumeAtSample = 0
  private var replyAfterRefinementArchive: (() -> Void)?

  init(archive: MeetingTranscriptArchive = .shared) {
    self.archive = archive
  }

  var hasTranscript: Bool { !transcript.committed.isEmpty || !transcript.preview.isEmpty }
  var isRefining: Bool { refinementTask != nil }
  var activeApplicationName: String? { session?.applicationName }
  var activeTitle: String? { session?.title }

  func commitLiveTitle() {
    guard let draft = liveTitleDraft, let application = activeApplicationName else { return }
    session?.title = MeetingTranscriptArchive.Entry.normalizedTitle(draft, applicationName: application)
    liveTitleDraft = nil
  }

  func rename(_ entry: MeetingTranscriptArchive.Entry, to title: String) async throws {
    let updated = try await archive.rename(entry, to: title)
    if savedTranscript?.id == entry.id { savedTranscript = updated }
    archiveDidChange.send(updated)
  }

  func delete(_ entry: MeetingTranscriptArchive.Entry) async throws {
    try await archive.delete(entry)
    if savedTranscript?.id == entry.id { savedTranscript = nil }
  }

  var activeElapsedSeconds: Int? {
    guard session?.startedAt != nil else { return nil }
    return (capture?.endSample ?? resumeAtSample) / MeetingAudioCapture.sampleRate
  }

  var includesMicrophone: Bool {
    if let session { return session.microphoneUID != nil }
    return microphone
  }

  func refreshApplicationSelection(from applications: [NSRunningApplication]) {
    guard phase == .idle else { return }
    if let selected = selectedApplication, !selected.isTerminated,
      applications.contains(where: { $0 == selected && $0.launchDate == selected.launchDate })
    {
      return
    }

    let defaults = UserDefaults.standard
    guard let lastApplication = defaults.dictionary(forKey: Self.lastApplicationKey) as? [String: String] else {
      selectedApplication = nil
      return
    }
    let matches = applications.filter {
      !$0.isTerminated && Self.applicationIdentity($0) == lastApplication
    }
    selectedApplication = matches.count == 1 ? matches.first : nil
  }

  private static func applicationIdentity(_ application: NSRunningApplication) -> [String: String]? {
    guard let url = application.bundleURL ?? application.executableURL else { return nil }
    var identity = ["path": url.standardizedFileURL.resolvingSymlinksInPath().path]
    identity["bundleIdentifier"] = application.bundleIdentifier
    return identity
  }

  func startSelectedApplication() {
    guard phase == .idle, !echoTest.isRunning, let application = selectedApplication else { return }
    guard !application.isTerminated else {
      selectedApplication = nil
      error = "The selected app has closed. Select it again to start capture."
      return
    }
    do {
      let microphoneUID = microphone ? try MicrophoneDevices.selectedUID() : nil
      let defaults = UserDefaults.standard
      let neuralEchoFallback = MeetingModelSettings.neuralEchoEnabled(in: defaults)
      var processing: MeetingProcessingOptions = []
      if let microphoneUID {
        let route = MeetingEchoRoute.current(application: application, microphoneUID: microphoneUID)
        let strategies = MeetingEchoCalibrationStore().strategies
        let strategy = route.flatMap { strategies[$0] }
        // A quiet app may only reveal its route after playback starts.
        let mayUseCalibratedNeural = strategy == .neural || (route == nil && strategies.contains {
          $0.key.microphoneUID == microphoneUID && $0.value == .neural
        })
        let calibratedNeuralAvailable = mayUseCalibratedNeural && MeetingOptionalModel.neuralEcho.isDownloaded
        if strategy != .classic && (neuralEchoFallback || calibratedNeuralAvailable) {
          processing.insert(.neuralEcho)
        }
      }
      if defaults.bool(forKey: MeetingModelSettings.speakerLabelsKey) {
        processing.insert(.speakerLabels)
      }
      beginCapture(Session(
        application: application, applicationName: application.localizedName ?? "Unnamed app",
        microphoneUID: microphoneUID, speech: SpeechUse.liveTranscribe.selection(),
        processing: processing, neuralEchoFallback: neuralEchoFallback, refinementRequested: refineAfterStop,
        refinementAudio: refineAfterStop ? (try? MeetingRefinementAudio()) : nil),
        resuming: false)
    } catch {
      self.error = error.localizedDescription
    }
  }

  func startOrStop() {
    if phase == .idle { startSelectedApplication() }
    else { stop() }
  }

  func pause() {
    guard phase.canPause else { return }
    phase = .pausing
    stopCapture()
  }

  func resume() {
    guard phase == .paused, let session else { return }
    guard !session.application.isTerminated else {
      error = "The selected app has closed. Stop this transcript and start a new one."
      return
    }
    if let uid = session.microphoneUID {
      do { try MicrophoneDevices.requireAvailable(uid) }
      catch {
        self.error = error.localizedDescription
        return
      }
    }
    beginCapture(session, resuming: true)
  }

  private func beginCapture(_ session: Session, resuming: Bool) {
    guard session.speech.canPrepare else {
      if let reason = session.speech.model.unavailableReason {
        error = "\(reason) Choose another Live Transcribe model in Settings."
      } else if session.speech.model == .apple {
        error = "Choose a Live Transcribe language in Settings → Apple Speech Analyzer → Options."
      } else {
        error = "Download \(session.speech.model.displayName) in Settings before transcribing."
      }
      return
    }
    error = nil
    // Keep the previous transcript available if the new capture never starts.
    var previousTranscript: LiveMeetingTranscript?
    if !resuming {
      previousTranscript = transcript
      transcript.setCommitted([])
      transcript.setPreview([])
      processingNotice = nil
    }
    phase = resuming ? .resuming : .preparing
    self.session = session
    let capture = MeetingAudioCapture(
      startingAtSample: resuming ? resumeAtSample : 0, measuresCoverage: session.refinementAudio != nil)
    self.capture = capture
    task = Task {
      let transcriber = ParakeetTranscriber.shared
      let calibrations = MeetingEchoCalibrationStore()
      let savedDelays = session.microphoneUID == nil ? [:] : calibrations.delays
      let savedStrategies = session.microphoneUID == nil ? [:] : calibrations.strategies
      var verifiedRoute: MeetingEchoRoute?
      var routeChanged = false
      func echoPolicy() -> (delay: Int?, neural: Bool) {
        guard let uid = session.microphoneUID, !routeChanged,
          !savedDelays.isEmpty || !savedStrategies.isEmpty || session.neuralEchoFallback
        else { return (nil, false) }
        let route = MeetingEchoRoute.current(application: session.application, microphoneUID: uid)
        if let route {
          if let verifiedRoute, verifiedRoute != route {
            routeChanged = true
            return (nil, false)
          }
          verifiedRoute = route
        }
        let selected = verifiedRoute.flatMap { savedStrategies[$0] }
        let neural = selected.map { $0 == .neural } ?? session.neuralEchoFallback
        return (route.flatMap { savedDelays[$0] }, neural)
      }
      @MainActor func transcribe(_ audio: MeetingAudioWindow, finishing: Bool) async throws -> MeetingTranscriptUpdate {
        let (delay, neural) = echoPolicy()
        let finalWindow = finishing && phase == .finishing && audio.endSample == capture.endSample
        let update = try await transcriber.transcribeMeetingAudio(
          audio, finishing: finishing, preferredEchoDelaySamples: delay, processingSessionID: session.id,
          allowNeuralEcho: neural, finishSpeakerTimeline: finalWindow,
          refinementAudio: session.refinementAudio)
        applySpeakerRevisions(update.speakerRevisions)
        var requested = session.processing.intersection(.speakerLabels)
        if neural || (routeChanged && session.processing.contains(.neuralEcho)) { requested.insert(.neuralEcho) }
        if !requested.isEmpty || processingNotice != nil {
          var available = await transcriber.meetingProcessingOptions(for: session.id)
          if routeChanged { available.remove(.neuralEcho) }
          reportUnavailableProcessing(requested.subtracting(available))
        }
        return update
      }
      var speechPrepared = false
      var shouldDrain = false
      var captureError: String?
      do {
        try Task.checkCancellation()
        guard phase != .finishing else { throw CancellationError() }
        try await capture.start(application: session.application, microphoneUID: session.microphoneUID)
        try Task.checkCancellation()
        let capturedAt = Date().addingTimeInterval(-Self.duration(through: capture.endSample))
        if phase != .finishing {
          phase = .buffering
          startMeters(capture)
        }

        await transcriber.setMeetingActive(true, selection: session.speech)
        try await transcriber.prepare(session.speech, meetingOptions: session.processing)
        try Task.checkCancellation()
        speechPrepared = true
        if !resuming {
          savedTranscript = nil
          self.session?.startedAt = capturedAt
          UserDefaults.standard.set(Self.applicationIdentity(session.application), forKey: Self.lastApplicationKey)
        }
        previousTranscript = nil
        transcript.setPreview([])
        if phase == .buffering && !session.processing.isEmpty && self.session?.optionalPreparationCompleted == false {
          preparingProcessing = true
          let preparation = Task {
            try await transcriber.prepareMeetingProcessing(session.processing, sessionID: session.id)
          }
          optionalPreparationTask = preparation
          let available = try? await preparation.value
          optionalPreparationTask = nil
          preparingProcessing = false
          if let available {
            self.session?.optionalPreparationCompleted = true
            reportUnavailableProcessing(session.processing.subtracting(available))
          }
        }
        if phase == .buffering { phase = .transcribing }
        var previousRevision: UInt?
        var microphoneFailure: String?
        while phase == .transcribing && !session.application.isTerminated {
          let nextPreview = ContinuousClock.now.advanced(by: .milliseconds(750))
          if let uid = session.microphoneUID {
            do { try MicrophoneDevices.requireAvailable(uid) }
            catch {
              microphoneFailure = error.localizedDescription
              phase = .pausing
              break
            }
          }
          if capture.failure != nil { break }
          let audio = capture.snapshot(finishing: false)
          if audio.frameCount > 0 && audio.revision != previousRevision {
            previousRevision = audio.revision
            let update = try await transcribe(audio, finishing: false)
            if update.consumedFrames > 0 {
              capture.consume(update.consumedFrames)
              transcript.append(update.lines)
              transcript.setPreview([])
            } else {
              transcript.setPreview(update.lines)
            }
          }
          if phase == .transcribing {
            // Include decoding in the interval. Pause and Stop can wake this
            // delay without cancelling the final drain of captured audio.
            let deadline = max(nextPreview, ContinuousClock.now.advanced(by: .milliseconds(100)))
            let delay = Task<Void, Never> { try? await Task.sleep(until: deadline, clock: .continuous) }
            previewDelay = delay
            await delay.value
            previewDelay = nil
            try Task.checkCancellation()
          }
        }

        let captureFailure = capture.failure
        if phase == .transcribing { phase = .finishing }
        shouldDrain = true
        captureError = microphoneFailure ?? captureFailure
      } catch is CancellationError {
        shouldDrain = speechPrepared && !Task.isCancelled
      } catch {
        captureError = error.localizedDescription
        if resuming && !speechPrepared && phase == .buffering { phase = .pausing }
        transcript.append(transcript.preview)
      }

      stopCapture()
      await captureStopTask?.value
      if shouldDrain {
        do {
          var audio = capture.snapshot(finishing: true)
          while audio.frameCount > 0 {
            let update = try await transcribe(audio, finishing: true)
            capture.consume(update.consumedFrames)
            transcript.append(update.lines)
            transcript.setPreview([])
            audio = capture.snapshot(finishing: true)
          }
        } catch is CancellationError {
        } catch {
          captureError = error.localizedDescription
          transcript.append(transcript.preview)
        }
      }
      error = captureError
      let canResume = resuming || speechPrepared
      if canResume && (phase == .pausing || phase == .resuming) { await transcriber.pauseMeeting() }
      preparingProcessing = false
      transcript.setPreview([])
      self.capture = nil
      captureStopTask = nil
      task = nil
      let endingAtSample = resuming && !speechPrepared ? resumeAtSample : capture.endSample
      if canResume && (phase == .pausing || phase == .resuming) {
        resumeAtSample = endingAtSample
        phase = .paused
      } else {
        if let previousTranscript { transcript = previousTranscript }
        await finishSession(id: session.id, endingAtSample: endingAtSample)
      }
    }
  }

  private func reportUnavailableProcessing(_ options: MeetingProcessingOptions) {
    var messages: [String] = []
    if options.contains(.neuralEcho) { messages.append("Using standard echo cleanup.") }
    if options.contains(.speakerLabels) { messages.append("Speaker labels are unavailable.") }
    let notice = messages.isEmpty ? nil : messages.joined(separator: " ")
    if notice != processingNotice { processingNotice = notice }
  }

  func stop() {
    commitLiveTitle()
    if phase.canStop { session?.stopRequested = true }
    switch phase {
    case .preparing, .resuming:
      phase = .finishing
      stopCapture()
      task?.cancel()
    case .buffering, .transcribing:
      phase = .finishing
      stopCapture()
    case .pausing:
      phase = .finishing
    case .paused:
      guard let session else { return }
      phase = .finishing
      Task {
        await finishSession(id: session.id, endingAtSample: resumeAtSample)
      }
    case .idle, .finishing:
      break
    }
  }

  private func finishSession(id: UUID, endingAtSample: Int) async {
    guard let session, session.id == id else { return }
    let transcriber = ParakeetTranscriber.shared
    // Stop can happen while paused or after the last decodable chunk.
    applySpeakerRevisions(await transcriber.finishMeetingSpeakerLabels(sessionID: id))
    await transcriber.endMeetingProcessing(sessionID: id)
    if session.stopRequested && session.startedAt != nil && !transcript.committed.isEmpty
      && session.refinementRequested && replyAfterRefinementArchive == nil
    {
      await refineTranscript(session)
    }
    session.refinementAudio?.close()
    await transcriber.setMeetingActive(false)
    if session.stopRequested, let startedAt = session.startedAt, !transcript.committed.isEmpty {
      do {
        let duration = Self.duration(through: endingAtSample)
        let text = Self.plainText(transcript.committed, includingTimestamps: true)
        if let entry = try await archive.save(
          id: id, applicationName: session.applicationName, startedAt: startedAt, duration: duration, text: text,
          turns: transcript.committed, title: session.title)
        {
          savedTranscript = entry
          archiveDidChange.send(entry)
        }
      } catch {
        let failure = "Couldn’t save the transcript. \(error.localizedDescription) Use Copy Transcript to keep a copy."
        self.error = [self.error, failure].compactMap { $0 }.joined(separator: "\n")
      }
    }
    liveTitleDraft = nil
    self.session = nil
    phase = .idle
    let reply = replyAfterRefinementArchive
    replyAfterRefinementArchive = nil
    reply?()
  }

  func finishStoppedRefinementBeforeQuit(_ reply: @escaping () -> Void) -> Bool {
    guard phase == .finishing, let session, session.stopRequested, session.refinementRequested else { return false }
    replyAfterRefinementArchive = reply
    cancelRefinement()
    return true
  }

  func cancelRefinement() {
    refinementTask?.cancel()
  }

  private func refineTranscript(_ session: Session) async {
    guard replyAfterRefinementArchive == nil else { return }
    guard let audio = session.refinementAudio, audio.isAvailable else {
      reportUnavailableRefinement("Temporary audio was unavailable. The live transcript was kept.")
      return
    }
    let work = Task(priority: .utility) { [lines = transcript.committed] in
      try await ParakeetTranscriber.shared.refineMeetingTranscript(
        lines, using: audio, selection: session.speech, processing: session.processing)
    }
    refinementTask = work
    defer { refinementTask = nil }
    do {
      let refined = try await work.value
      if !work.isCancelled { transcript.setCommitted(refined) }
    } catch is CancellationError {
    } catch {
      reportUnavailableRefinement("Refinement could not finish. The live transcript was kept.")
    }
  }

  private func reportUnavailableRefinement(_ message: String) {
    processingNotice = [processingNotice, message].compactMap { $0 }.joined(separator: " ")
  }

  private func applySpeakerRevisions(_ revisions: [MeetingTranscriptRevision]) {
    guard !revisions.isEmpty else { return }
    transcript.apply(revisions)
  }

  private func stopCapture() {
    guard captureStopTask == nil, let capture else { return }
    // Close the input immediately, even while the preview decoder is busy.
    // The session task waits for the same stop before it drains the buffer.
    capture.stopAcceptingAudio()
    previewDelay?.cancel()
    // The queued audio can be transcribed without waiting on optional models.
    optionalPreparationTask?.cancel()
    meterTask?.cancel()
    meterTask = nil
    meters.reset()
    captureStopTask = Task { await capture.stop() }
  }

  private func startMeters(_ capture: MeetingAudioCapture) {
    meterTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self, self.phase.canPause else { return }
        if self.phase == .buffering, let failure = capture.failure {
          self.error = failure
          self.pause()
          return
        }
        self.meters.push(capture.takeLevels())
        try? await Task.sleep(for: .milliseconds(50))
      }
    }
  }

  func copy() {
    guard hasTranscript else { return }
    let text = Self.plainText(transcript.committed + transcript.preview, includingTimestamps: showsTimestamps)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  private static func plainText(_ lines: [MeetingTranscriptLine], includingTimestamps: Bool) -> String {
    lines.map { $0.plainText(includingTimestamp: includingTimestamps) }.joined(separator: "\n\n")
  }

  private static func duration(through sample: Int) -> TimeInterval {
    Double(sample) / Double(MeetingAudioCapture.sampleRate)
  }
}

@MainActor
final class MeetingAudioMeters: ObservableObject {
  private static let historyCapacity = 1024
  @Published private var history: [MeetingAudioSource: AudioWaveformHistory] = [:]

  func push(_ levels: [MeetingAudioSource: Float]) {
    var next = history
    for source in MeetingAudioSource.allCases {
      next[source, default: AudioWaveformHistory(capacity: Self.historyCapacity)]
        .pushLevel(levels[source] ?? 0)
    }
    history = next
  }

  func reset() { history = [:] }

  func levels(for source: MeetingAudioSource) -> [Float] {
    history[source]?.levels ?? []
  }
}

struct MeetingTranscriptView: View {
  private struct EchoTestTarget: Identifiable {
    let application: NSRunningApplication
    var id: pid_t { application.processIdentifier }
  }

  @ObservedObject var meeting: MeetingTranscription
  let onOpen: (ArchivedMeetingTranscript) -> Void
  @ViewState private var editingSavedID: UUID?
  @ViewState private var openError: String?
  @AppStorage(MeetingModelSettings.neuralEchoKey) private var neuralEcho = MeetingModelSettings.defaultNeuralEcho
  @AppStorage(MeetingModelSettings.speakerLabelsKey) private var speakerLabels = false
  @ViewState private var applications: [NSRunningApplication] = []
  @ViewState private var showsOptions = false
  @ViewState private var pendingEchoTestTarget: EchoTestTarget?
  @ViewState private var echoTestTarget: EchoTestTarget?
  @ViewState private var followsLive = true
  @ViewState private var scrollPhase = ScrollPhase.idle
  @ViewState private var scrollToLatestRequest = 0
  @Environment(\.colorScheme) private var colorScheme
  @ScaledMetric(relativeTo: .body) private var toolbarHeight = MeetingTranscriptStyle.toolbarContentHeight
  @Environment(\.isEnabled) private var isEnabled
  @ScaledMetric(relativeTo: .caption) private var timestampGlyphWidth = MeetingTranscriptStyle.timestampGlyphWidth

  private var palette: DesktopWindowPalette { DesktopWindowPalette(colorScheme: colorScheme) }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      header
      feedback
      transcript
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .onAppear(perform: refreshApplications)
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
      if meeting.phase == .idle { refreshApplications() }
    }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
      .receive(on: RunLoop.main)) { _ in
      if meeting.phase == .idle { refreshApplications() }
    }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)
      .receive(on: RunLoop.main)) { _ in
      if meeting.phase == .idle { refreshApplications() }
    }
    .onChange(of: meeting.phase) { _, phase in
      openError = nil
      if phase == .idle {
        refreshApplications()
      } else {
        pendingEchoTestTarget = nil
        showsOptions = false
      }
    }
    .onChange(of: meeting.hasTranscript) { _, hasTranscript in
      if !hasTranscript { followsLive = true }
    }
    .onChange(of: showsOptions) { _, visible in
      if !visible { showPendingEchoTest() }
    }
    .onChange(of: isEnabled) { _, enabled in
      if !enabled {
        pendingEchoTestTarget = nil
        showsOptions = false
      }
    }
    .sheet(item: $echoTestTarget, onDismiss: {
      meeting.echoTest.cancel()
      meeting.echoTest.clear()
    }) { target in
      MeetingEchoTestView(test: meeting.echoTest, application: target.application)
    }
  }

  @ViewBuilder
  private var header: some View {
    if meeting.phase == .idle {
      toolbar {
        sourcePicker
        WorkspaceOptionsButton(isPresented: $showsOptions) {
          optionsContent
        }
        if meeting.savedTranscript == nil { readingControls }
        Button("Start", action: meeting.startSelectedApplication)
          .buttonStyle(.borderedProminent)
          .disabled(meeting.selectedApplication == nil)
      }
      if let entry = meeting.savedTranscript {
        toolbar {
          if editingSavedID == entry.id {
            TranscriptTitleEditor(meeting: meeting, entry: entry) { editingSavedID = nil }
          } else {
            TranscriptTitleButton(title: entry.displayTitle, details: entry.sourceDetails) {
              editingSavedID = entry.id
            }
            sourceDetail(entry.title == nil ? "·" : "· \(entry.applicationName) ·")
            Button("Saved to Transcripts") { openSavedTranscript(entry) }
              .buttonStyle(.link)
              .font(.caption)
              .fixedSize()
              .help("Open the saved transcript")
            Spacer(minLength: 0)
            readingControls
          }
        }
      }
    } else {
      toolbar {
        if meeting.liveTitleDraft != nil {
          TranscriptTitleEditor(meeting: meeting) { meeting.liveTitleDraft = nil }
        } else {
          captureSource
          readingControls
        }
      }
    }
  }

  private func toolbar(@ViewBuilder content: () -> some View) -> some View {
    HStack(spacing: 8, content: content)
      .frame(minHeight: toolbarHeight)
      .padding(.horizontal, MeetingTranscriptStyle.horizontalPadding)
      .padding(.vertical, MeetingTranscriptStyle.toolbarVerticalPadding)
      .overlay(alignment: .bottom) { WorkspaceDivider() }
  }

  private func openSavedTranscript(_ entry: MeetingTranscriptArchive.Entry) {
    openError = nil
    Task {
      do {
        let data = try await meeting.archive.textData(for: entry)
        guard meeting.phase == .idle, meeting.savedTranscript == entry, isEnabled else { return }
        onOpen(ArchivedMeetingTranscript(entry: entry, data: data))
      } catch {
        openError = "Couldn’t open the saved transcript. \(error.localizedDescription)"
      }
    }
  }

  @ViewBuilder
  private var feedback: some View {
    if meeting.error != nil || meeting.processingNotice != nil || openError != nil {
      VStack(alignment: .leading, spacing: 8) {
        if let error = meeting.error ?? openError {
          Label(error, systemImage: "exclamationmark.triangle")
        }
        if let notice = meeting.processingNotice {
          Text(notice)
            .foregroundStyle(palette.secondaryText)
        }
      }
      .font(.caption)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, MeetingTranscriptStyle.horizontalPadding)
      .padding(.vertical, 8)
    }
  }

  private var sourcePicker: some View {
    HStack(spacing: 8) {
      Text("Speaker audio")
        .fixedSize()
        .accessibilityHidden(true)
      SpeakerAudioPicker(applications: applications, selection: $meeting.selectedApplication)
        .frame(width: 230)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private struct SpeakerAudioPicker: NSViewRepresentable {
    let applications: [NSRunningApplication]
    @Binding var selection: NSRunningApplication?
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> NSPopUpButton {
      let button = NSPopUpButton()
      button.target = context.coordinator
      button.action = #selector(Coordinator.selectApplication(_:))
      button.setAccessibilityLabel(String(localized: "Speaker audio"))
      button.toolTip = String(localized: "Captures audio from the whole selected app.")
      button.setAccessibilityHelp(button.toolTip)
      button.cell?.lineBreakMode = .byTruncatingTail
      return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
      context.coordinator.selection = $selection
      button.isEnabled = isEnabled
      let currentApplications = button.itemArray.compactMap { $0.representedObject as? NSRunningApplication }
      if button.numberOfItems == 0 || currentApplications != applications {
        button.removeAllItems()
        button.addItem(withTitle: String(localized: "Choose an app"))
        for application in applications {
          let item = NSMenuItem(title: application.localizedName ?? String(localized: "Unnamed app"),
            action: nil, keyEquivalent: "")
          item.representedObject = application
          if let icon = application.icon?.copy() as? NSImage {
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            #if compiler(>=6.4)
            if #available(macOS 27.0, *) {
              item.preferredImageVisibility = .visible
            }
            #endif
          }
          button.menu?.addItem(item)
        }
      }

      let selectedIndex = applications.firstIndex { $0 == selection }.map { $0 + 1 } ?? 0
      if button.indexOfSelectedItem != selectedIndex {
        button.selectItem(at: selectedIndex)
      }
    }

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    final class Coordinator {
      var selection: Binding<NSRunningApplication?>

      init(selection: Binding<NSRunningApplication?>) {
        self.selection = selection
      }

      @objc func selectApplication(_ button: NSPopUpButton) {
        selection.wrappedValue = button.selectedItem?.representedObject as? NSRunningApplication
      }
    }
  }

  private var captureSource: some View {
    let application = meeting.activeApplicationName ?? "Selected app"
    let source = meeting.includesMicrophone ? "Speaker audio and microphone" : "Speaker audio"
    let title = meeting.activeTitle ?? application
    let details = "\(application) · \(source)"
    return HStack(spacing: 8) {
      TranscriptTitleButton(title: title, details: details) { meeting.liveTitleDraft = title }
        .disabled(meeting.phase == .finishing)
      sourceDetail(meeting.activeTitle == nil ? "· \(source)" : "· \(details)")
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func sourceDetail(_ details: String) -> some View {
    Text(details)
      .font(.caption)
      .foregroundStyle(palette.secondaryText)
      .lineLimit(1)
      .layoutPriority(1)
  }

  private var readingControls: some View {
    HStack(spacing: 8) {
      if meeting.hasTranscript && !followsLive {
        Button {
          followsLive = true
          scrollToLatestRequest += 1
        } label: {
          Label("Jump to latest", systemImage: "arrow.down.to.line")
            .labelStyle(.iconOnly)
        }
        .help("Jump to latest")
      }
      Button("Copy Transcript", action: meeting.copy)
        .disabled(!meeting.hasTranscript)
    }
    .fixedSize(horizontal: true, vertical: false)
  }

  private var optionsContent: some View {
    let hasSource = meeting.selectedApplication != nil
    let echoDetail: LocalizedStringKey = hasSource
      ? "Calibrate echo cleanup for this microphone and speakers."
      : "Choose an app under Speaker audio to run the test."
    return Group {
      VStack(spacing: 10) {
        optionToggle("Include microphone",
          detail: "Record your voice along with the selected app.", isOn: $meeting.microphone)
        .help("Muting in Meet leaves Kbdcmd’s microphone on.")
        optionToggle("Neural echo on untested setups",
          detail: "Reduce playback echo picked up by your microphone.", isOn: $neuralEcho)
        .disabled(!meeting.microphone)
        .help("Use LocalVQE before testing this setup. A saved filter choice takes priority. The model downloads on first use.")
        optionToggle("Label speakers",
          detail: "Try to assign numbers to voices from the app.", isOn: $speakerLabels)
        .help("The speaker-labeling model downloads on first use.")
        optionToggle("Refine after Stop",
          detail: "Recheck transcript boundaries using temporary audio on this Mac.", isOn: $meeting.refineAfterStop)
      }
      Divider()
      optionToggle("Timestamps",
        detail: "Show elapsed time beside each turn and include it when copying.", isOn: $meeting.showsTimestamps)
      Divider()
      WorkspaceOptionRow(detail: Text(echoDetail)) {
        Button("Test echo setup…", action: prepareEchoTest)
          .buttonStyle(.bordered)
          .disabled(!hasSource)
          .help("Measure the selected app’s playback and your microphone for echo.")
      }
    }
    .disabled(meeting.phase != .idle)
  }

  private func optionToggle(_ title: LocalizedStringKey, detail: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
    WorkspaceOptionRow(title: title, detail: Text(detail)) {
      Toggle(title, isOn: isOn)
        .labelsHidden()
    }
  }

  private func prepareEchoTest() {
    guard meeting.phase == .idle, let application = meeting.selectedApplication,
      !meeting.echoTest.isRunning
    else { return }
    pendingEchoTestTarget = EchoTestTarget(application: application)
    showsOptions = false
  }

  private func showPendingEchoTest() {
    guard let target = pendingEchoTestTarget else { return }
    pendingEchoTestTarget = nil
    guard isEnabled, meeting.phase == .idle, !target.application.isTerminated else { return }
    meeting.echoTest.clear()
    echoTestTarget = target
  }

  @ViewBuilder
  private var transcript: some View {
    if meeting.hasTranscript {
      transcriptScrollView
    } else {
      Text("The transcript will appear here.")
        .foregroundStyle(palette.secondaryText)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private var transcriptScrollView: some View {
    ScrollViewReader { proxy in
      ScrollView {
        VStack(spacing: 0) {
          transcriptContent
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, MeetingTranscriptStyle.horizontalPadding)
            .padding(.vertical, MeetingTranscriptStyle.verticalPadding)
          Color.clear.frame(height: 1).id(ScrollTarget.latest)
            .accessibilityHidden(true)
        }
      }
      .defaultScrollAnchor(.top, for: .sizeChanges)
      .onScrollPhaseChange { old, new, context in
        scrollPhase = new
        if isEnabled && old.isUserScrolling && new == .idle {
          followsLive = LiveTranscriptViewport(context.geometry).isNearEnd
        }
      }
      .onScrollGeometryChange(for: LiveTranscriptViewport.self, of: LiveTranscriptViewport.init) { old, new in
        guard isEnabled else { return }
        if new.shouldScrollToEnd(from: old, userIsScrolling: scrollPhase.isUserScrolling, followsLive: &followsLive) {
          proxy.scrollTo(ScrollTarget.latest, anchor: .bottom)
        }
      }
      .onChange(of: scrollToLatestRequest) {
        proxy.scrollTo(ScrollTarget.latest, anchor: .bottom)
      }
      .onChange(of: isEnabled) { _, enabled in
        scrollPhase = .idle
        if enabled && followsLive { proxy.scrollTo(ScrollTarget.latest, anchor: .bottom) }
      }
      .onAppear {
        if isEnabled && followsLive { proxy.scrollTo(ScrollTarget.latest, anchor: .bottom) }
      }
      .frame(maxHeight: .infinity)
    }
  }

  @ViewBuilder
  private var transcriptContent: some View {
    if meeting.showsTimestamps {
      transcriptRows
    } else {
      VStack(alignment: .leading, spacing: MeetingTranscriptStyle.rowSpacing) {
        if !meeting.transcript.committed.isEmpty {
          Text(meeting.transcript.committedText)
        }
        if !meeting.transcript.preview.isEmpty {
          Text(meeting.transcript.previewText)
            .foregroundStyle(Color.primary.opacity(0.8))
        }
      }
    }
  }

  private var transcriptRows: some View {
    let timestampLength = max(
      meeting.transcript.committed.last?.timestamp.count ?? 5, meeting.transcript.preview.last?.timestamp.count ?? 5)
    let timeWidth = MeetingTranscriptStyle.timestampWidth(for: timestampLength, glyphWidth: timestampGlyphWidth)
    return LazyVStack(alignment: .leading, spacing: MeetingTranscriptStyle.rowSpacing) {
      ForEach(meeting.transcript.rows) { row in
        HStack(alignment: .firstTextBaseline, spacing: MeetingTranscriptStyle.timestampSpacing) {
          Text(row.timestamp)
            .font(.caption.monospacedDigit())
            .foregroundStyle(palette.secondaryText)
            .lineLimit(1)
            .frame(width: timeWidth, alignment: .leading)
          Text(row.text)
            .foregroundStyle(Color.primary.opacity(row.isPreview ? 0.8 : 1))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
  }

  private func refreshApplications() {
    applications = NSWorkspace.shared.runningApplications.filter {
      $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
    }.sorted {
      ($0.localizedName ?? "").localizedStandardCompare($1.localizedName ?? "") == .orderedAscending
    }
    meeting.refreshApplicationSelection(from: applications)
  }

  private enum ScrollTarget { case latest }
}

private extension LiveTranscriptViewport {
  init(_ geometry: ScrollGeometry) {
    self.init(contentSize: geometry.contentSize, viewportSize: geometry.containerSize,
      offset: geometry.contentOffset.y, visibleBottom: geometry.visibleRect.maxY)
  }
}

private extension ScrollPhase {
  var isUserScrolling: Bool {
    self == .tracking || self == .interacting || self == .decelerating
  }
}

struct MeetingCaptureControls: View {
  @ObservedObject var meeting: MeetingTranscription
  var showLive: (() -> Void)? = nil
  @ScaledMetric(relativeTo: .body) private var toolbarHeight = MeetingTranscriptStyle.toolbarContentHeight

  var body: some View {
    let activity = meterArea
      .padding(.leading, MeetingTranscriptStyle.horizontalPadding)
      .padding(.trailing, 12)
      .frame(minHeight: toolbarHeight)
      .padding(.vertical, MeetingTranscriptStyle.toolbarVerticalPadding)

    HStack(spacing: 0) {
      if let showLive {
        Button(action: showLive) {
          activity.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("OpenLiveTranscript")
        .accessibilityHint("Opens \(WorkspaceDestination.liveTranscript.title)")
        .help("Open \(WorkspaceDestination.liveTranscript.title)")
      } else {
        activity
      }

      MeetingSessionActions(meeting: meeting)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.trailing, MeetingTranscriptStyle.horizontalPadding)
    }
  }

  private var meterArea: some View {
    HStack(spacing: 12) {
      MeetingSessionStatus(meeting: meeting)
        .layoutPriority(1)
      if meeting.phase != .preparing {
        MeetingWaveforms(
          meters: meeting.meters, includeMicrophone: meeting.includesMicrophone,
          frozen: !meeting.phase.canPause)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct MeetingSessionStatus: View {
  @ObservedObject var meeting: MeetingTranscription
  @Environment(\.colorScheme) private var colorScheme
  @ScaledMetric(relativeTo: .body) private var labelWidth: CGFloat = 82

  private var label: String {
    if meeting.isRefining { return "Refining…" }
    switch meeting.phase {
    case .idle, .transcribing: return "Listening"
    case .preparing: return "Opening…"
    case .buffering: return "Buffering…"
    case .pausing: return "Pausing…"
    case .paused: return "Paused"
    case .resuming: return "Resuming…"
    case .finishing: return "Finishing…"
    }
  }

  private var detail: String {
    if meeting.isRefining { return "Refining transcript…" }
    if meeting.phase == .buffering && meeting.preparingProcessing {
      return "Recording while optional models load…"
    }
    return meeting.phase.progressLabel ?? label
  }

  var body: some View {
    HStack(spacing: 6) {
      Group {
        if meeting.phase.progressLabel != nil {
          ProgressView().controlSize(.small)
        } else {
          Circle()
            .fill(meeting.phase == .paused ? Color.orange : Color(nsColor: .systemGreen))
            .frame(width: 6, height: 6)
        }
      }
      .frame(width: 14, height: 16, alignment: .leading)
      .accessibilityHidden(true)
      Text(label)
        .lineLimit(1)
        .frame(width: labelWidth, alignment: .leading)
        .help(detail)
        .accessibilityLabel(detail)
      TimelineView(.periodic(from: .now, by: 1)) { _ in
        ZStack(alignment: .leading) {
          Text("00:00:00").hidden()
          if let elapsed = meeting.activeElapsedSeconds {
            Text(Duration.seconds(elapsed).formatted(.time(
              pattern: elapsed >= 3600 ? .hourMinuteSecond : .minuteSecond(padMinuteToLength: 2))))
          }
        }
        .font(.caption)
        .monospacedDigit()
        .fixedSize()
      }
    }
    .foregroundStyle(DesktopWindowPalette(colorScheme: colorScheme).secondaryText)
  }
}

private struct MeetingSessionActions: View {
  @ObservedObject var meeting: MeetingTranscription
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    ZStack(alignment: .trailing) {
      // Keep the meters the same width when Stop gives way to refinement.
      captureActions(showResume: true).hidden()
      cancelRefinement.hidden()
      if meeting.phase == .preparing {
        Button("Cancel", action: meeting.stop)
      } else if meeting.isRefining {
        cancelRefinement
      } else if meeting.phase.canStop {
        captureActions(showResume: meeting.phase == .paused || meeting.phase == .resuming)
      }
    }
  }

  private var cancelRefinement: some View {
    Button("Cancel refinement", action: meeting.cancelRefinement)
  }

  private func captureActions(showResume: Bool) -> some View {
    HStack(spacing: 8) {
      if showResume {
        pauseResumeButton("Resume", action: meeting.resume)
          .buttonStyle(.borderedProminent)
          .disabled(meeting.phase == .resuming)
      } else {
        pauseResumeButton("Pause", action: meeting.pause)
          .disabled(!meeting.phase.canPause)
      }
      Button(action: meeting.stop) {
        Text("Stop").foregroundStyle(DesktopWindowPalette(colorScheme: colorScheme).destructiveText)
      }
    }
  }

  private func pauseResumeButton(_ title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      ZStack {
        Text("Resume").hidden()
        Text(title)
      }
      .fixedSize()
    }
  }
}

private struct MeetingWaveforms: View {
  @ObservedObject var meters: MeetingAudioMeters
  let includeMicrophone: Bool
  let frozen: Bool
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    HStack(spacing: 14) {
      waveform(for: .call)
      if includeMicrophone { waveform(for: .microphone) }
    }
  }

  private func waveform(for source: MeetingAudioSource) -> some View {
    let tint = source.tint(in: colorScheme)
    return HStack(spacing: 8) {
      Text(source.label)
        .fontWeight(.semibold)
        .foregroundStyle(frozen ? DesktopWindowPalette(colorScheme: colorScheme).secondaryText : tint)
        .fixedSize(horizontal: true, vertical: false)
      WaveformBars(levels: meters.levels(for: source), frozen: frozen, tint: tint)
    }
    .frame(maxWidth: .infinity)
  }
}

extension MeetingAudioSource {
  func tint(in colorScheme: ColorScheme) -> Color {
    switch (self, colorScheme) {
    case (.call, .dark): return Color(red: 0.62, green: 0.77, blue: 1)
    case (.call, _): return Color(red: 0.13, green: 0.32, blue: 0.63)
    case (.microphone, _): return WaveformBars.microphoneTint(in: colorScheme)
    }
  }
}
