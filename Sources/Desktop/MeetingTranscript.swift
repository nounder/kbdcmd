import AppKit
import Core
import SwiftUI

enum MeetingTranscriptPreferences {
  static let neuralEchoKey = "meetingTranscript.neuralEcho"
  static let speakerLabelsKey = "meetingTranscript.speakerLabels"
}

enum MeetingTranscriptStyle {
  static let horizontalPadding: CGFloat = 15
  static let verticalPadding: CGFloat = 12
  static let rowSpacing: CGFloat = 10
  static let timestampSpacing: CGFloat = 9
  static let timestampGlyphWidth: CGFloat = 7

  static func timestampWidth(for length: Int, glyphWidth: CGFloat = timestampGlyphWidth) -> CGFloat {
    glyphWidth * CGFloat(length) + 4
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
    let precision: ParakeetEncoderPrecision
    let processing: MeetingProcessingOptions
    let neuralEchoFallback: Bool
    let refinementRequested: Bool
    let refinementAudio: MeetingRefinementAudio?
    var startedAt: Date?
    var stopRequested = false
    var optionalPreparationCompleted = false
  }

  @Published private(set) var phase: Phase = .idle
  @Published private(set) var committed: [MeetingTranscriptLine] = []
  @Published private(set) var preview: [MeetingTranscriptLine] = []
  @Published private(set) var error: String?
  @Published private(set) var processingNotice: String?
  @Published private(set) var preparingProcessing = false
  @Published private(set) var lastArchivedTranscriptID: UUID?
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

  var hasTranscript: Bool { !committed.isEmpty || !preview.isEmpty }
  var isRefining: Bool { refinementTask != nil }
  var activeApplicationName: String? { session?.application.localizedName }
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
      let neuralEchoFallback = defaults.bool(forKey: MeetingTranscriptPreferences.neuralEchoKey)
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
      if defaults.bool(forKey: MeetingTranscriptPreferences.speakerLabelsKey) {
        processing.insert(.speakerLabels)
      }
      beginCapture(Session(
        application: application, applicationName: application.localizedName ?? "Unnamed app",
        microphoneUID: microphoneUID, precision: DictationSettings.encoderPrecision,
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
    guard ModelDownloader.modelsPresent(precision: session.precision) else {
      error = "Download the dictation model in Settings before transcribing."
      return
    }
    error = nil
    // Keep the previous transcript available if the new capture never starts.
    var previousTranscript: [MeetingTranscriptLine]?
    if !resuming {
      previousTranscript = committed
      committed = []
      preview = []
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

        await transcriber.setMeetingActive(true)
        try await transcriber.prepare(precision: session.precision, meetingOptions: session.processing)
        try Task.checkCancellation()
        speechPrepared = true
        if !resuming {
          self.session?.startedAt = capturedAt
          UserDefaults.standard.set(Self.applicationIdentity(session.application), forKey: Self.lastApplicationKey)
        }
        previousTranscript = nil
        preview = []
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
              append(update.lines)
              preview = []
            } else {
              preview = update.lines
            }
          }
          if phase == .transcribing { try await Task.sleep(for: .milliseconds(750)) }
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
        append(preview)
      }

      stopCapture()
      await captureStopTask?.value
      if shouldDrain {
        do {
          var audio = capture.snapshot(finishing: true)
          while audio.frameCount > 0 {
            let update = try await transcribe(audio, finishing: true)
            capture.consume(update.consumedFrames)
            append(update.lines)
            preview = []
            audio = capture.snapshot(finishing: true)
          }
        } catch is CancellationError {
        } catch {
          captureError = error.localizedDescription
          append(preview)
        }
      }
      error = captureError
      let canResume = resuming || speechPrepared
      if canResume && (phase == .pausing || phase == .resuming) { await transcriber.setMeetingActive(false) }
      preparingProcessing = false
      preview = []
      self.capture = nil
      captureStopTask = nil
      task = nil
      let endingAtSample = resuming && !speechPrepared ? resumeAtSample : capture.endSample
      if canResume && (phase == .pausing || phase == .resuming) {
        resumeAtSample = endingAtSample
        phase = .paused
      } else {
        if let previousTranscript { committed = previousTranscript }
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
    if session.stopRequested && session.startedAt != nil && !committed.isEmpty
      && session.refinementRequested && replyAfterRefinementArchive == nil
    {
      await refineTranscript(session)
    }
    session.refinementAudio?.close()
    await transcriber.setMeetingActive(false)
    if session.stopRequested, let startedAt = session.startedAt, !committed.isEmpty {
      do {
        let duration = Self.duration(through: endingAtSample)
        let text = Self.plainText(committed, includingTimestamps: true)
        if let entry = try await archive.save(
          id: id, applicationName: session.applicationName, startedAt: startedAt, duration: duration, text: text,
          turns: committed)
        {
          lastArchivedTranscriptID = entry.id
        }
      } catch {
        let failure = "Couldn’t save the transcript. \(error.localizedDescription) Use Copy Transcript to keep a copy."
        self.error = [self.error, failure].compactMap { $0 }.joined(separator: "\n")
      }
    }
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
    let work = Task(priority: .utility) { [lines = committed] in
      try await ParakeetTranscriber.shared.refineMeetingTranscript(
        lines, using: audio, precision: session.precision, processing: session.processing)
    }
    refinementTask = work
    defer { refinementTask = nil }
    do {
      let refined = try await work.value
      if !work.isCancelled { committed = refined }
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
    MeetingTranscriptRevision.apply(revisions, to: &committed)
  }

  private func stopCapture() {
    guard captureStopTask == nil, let capture else { return }
    // Close the input immediately, even while the preview decoder is busy.
    // The session task waits for the same stop before it drains the buffer.
    capture.stopAcceptingAudio()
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
    let text = Self.plainText(committed + preview, includingTimestamps: showsTimestamps)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  private static func plainText(_ lines: [MeetingTranscriptLine], includingTimestamps: Bool) -> String {
    lines.map { $0.plainText(includingTimestamp: includingTimestamps) }.joined(separator: "\n\n")
  }

  private static func duration(through sample: Int) -> TimeInterval {
    Double(sample) / Double(MeetingAudioCapture.sampleRate)
  }

  private func append(_ lines: [MeetingTranscriptLine]) {
    guard !lines.isEmpty else { return }
    committed.append(contentsOf: lines)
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
  @AppStorage(MeetingTranscriptPreferences.neuralEchoKey) private var neuralEcho = false
  @AppStorage(MeetingTranscriptPreferences.speakerLabelsKey) private var speakerLabels = false
  @State private var applications: [NSRunningApplication] = []
  @State private var echoTestTarget: EchoTestTarget?
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @ScaledMetric(relativeTo: .caption) private var timestampGlyphWidth = MeetingTranscriptStyle.timestampGlyphWidth

  private var palette: DesktopWindowPalette { DesktopWindowPalette(colorScheme: colorScheme) }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if meeting.phase == .idle {
        sourceControls
          .padding(.horizontal, 15)
          .padding(.top, 12)
      } else {
        sessionHeader
      }
      transcript
      if let error = meeting.error {
        Label(error, systemImage: "exclamationmark.triangle")
          .font(.caption)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 15)
          .padding(.bottom, 8)
      }
      if let notice = meeting.processingNotice {
        Text(notice)
          .font(.caption)
          .foregroundStyle(palette.secondaryText)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 15)
          .padding(.bottom, 8)
      }
      footer
    }
    .font(.callout)
    .controlSize(.small)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background { DesktopWindowSurface().ignoresSafeArea() }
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
      if phase == .idle { refreshApplications() }
    }
    .sheet(item: $echoTestTarget, onDismiss: {
      meeting.echoTest.cancel()
      meeting.echoTest.clear()
    }) { target in
      MeetingEchoTestView(test: meeting.echoTest, application: target.application)
    }
  }

  private var sourceControls: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 10) {
        Picker("Speaker audio", selection: $meeting.selectedApplication) {
          Text("Choose an app").tag(nil as NSRunningApplication?)
          ForEach(applications, id: \.self) { app in
            Text(app.localizedName ?? "Unnamed app").tag(Optional(app))
          }
        }
        Toggle("Include microphone", isOn: $meeting.microphone)
          .toggleStyle(.checkbox)
          .fixedSize(horizontal: true, vertical: false)
      }
      Text("Captures the whole app. Muting in Meet leaves Kbdcmd’s microphone on.")
        .font(.caption)
        .foregroundStyle(palette.secondaryText)
        .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 14) {
        Toggle("Neural echo on untested setups", isOn: $neuralEcho)
          .disabled(!meeting.microphone)
          .help("Use LocalVQE before testing this setup. A saved filter choice takes priority. The model downloads on first use.")
        Toggle("Label speakers", isOn: $speakerLabels)
          .help("Try numbered labels for voices from the selected app. The model downloads on first use.")
        Toggle("Refine after Stop", isOn: $meeting.refineAfterStop)
          .help("Use temporary audio on this Mac to check words at transcript boundaries after recording.")
      }
      .toggleStyle(.checkbox)
      .padding(.top, 4)
      if meeting.refineAfterStop {
        Text("Uses temporary audio on this Mac to check transcript boundaries.")
          .font(.caption)
          .foregroundStyle(palette.secondaryText)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var sessionHeader: some View {
    HStack(spacing: 10) {
      Text(meeting.activeApplicationName ?? "Speaker audio")
        .fontWeight(.semibold)
        .lineLimit(1)
      Spacer(minLength: 0)
      HStack(spacing: 6) {
        if meeting.isRefining {
          ProgressView().controlSize(.small)
          Text("Refining transcript…")
        } else if let progressLabel = meeting.phase.progressLabel {
          ProgressView().controlSize(.small)
          Text(meeting.phase == .buffering && meeting.preparingProcessing
            ? "Recording while optional models load…" : progressLabel)
        } else {
          let paused = meeting.phase == .paused
          Circle()
            .fill(paused ? Color.orange : Color.accentColor)
            .frame(width: 6, height: 6)
            .accessibilityHidden(true)
          Text(paused ? "Paused" : "Listening")
        }
      }
      .foregroundStyle(palette.secondaryText)
      .fixedSize(horizontal: true, vertical: false)
    }
    .font(.caption)
    .padding(.horizontal, 15)
    .padding(.top, 10)
  }

  @ViewBuilder
  private var transcript: some View {
    if meeting.hasTranscript {
      ScrollView {
        VStack(alignment: .leading, spacing: MeetingTranscriptStyle.rowSpacing) {
          transcriptSection(meeting.committed)
          transcriptSection(meeting.preview)
            .foregroundStyle(Color.primary.opacity(0.8))
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, MeetingTranscriptStyle.horizontalPadding)
        .padding(.vertical, MeetingTranscriptStyle.verticalPadding)
      }
      .defaultScrollAnchor(.bottom, for: .sizeChanges)
      .frame(maxHeight: .infinity)
    } else {
      Text("The transcript will appear here.")
        .foregroundStyle(palette.secondaryText)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  @ViewBuilder
  private func transcriptSection(_ lines: [MeetingTranscriptLine]) -> some View {
    if !lines.isEmpty {
      if meeting.showsTimestamps {
        transcriptRows(lines)
      } else {
        transcriptText(lines)
      }
    }
  }

  private func transcriptRows(_ lines: [MeetingTranscriptLine]) -> some View {
    let timestampLength = max(
      meeting.committed.last?.timestamp.count ?? 5, meeting.preview.last?.timestamp.count ?? 5)
    let timeWidth = MeetingTranscriptStyle.timestampWidth(for: timestampLength, glyphWidth: timestampGlyphWidth)
    return LazyVStack(alignment: .leading, spacing: MeetingTranscriptStyle.rowSpacing) {
      ForEach(lines.indices, id: \.self) { index in
        let line = lines[index]
        HStack(alignment: .firstTextBaseline, spacing: MeetingTranscriptStyle.timestampSpacing) {
          Text(line.timestamp)
            .font(.caption.monospacedDigit())
            .foregroundStyle(palette.secondaryText)
            .lineLimit(1)
            .frame(width: timeWidth, alignment: .leading)
          Text(attributedLine(line))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
  }

  private func transcriptText(_ lines: [MeetingTranscriptLine]) -> Text {
    var transcript = AttributedString()
    for (index, line) in lines.enumerated() {
      if index > 0 { transcript += AttributedString("\n\n") }
      transcript += attributedLine(line)
    }
    return Text(transcript)
  }

  private func attributedLine(_ line: MeetingTranscriptLine) -> AttributedString {
    var label = AttributedString("\(line.speakerLabel):")
    label.inlinePresentationIntent = .stronglyEmphasized
    label.foregroundColor = line.source.tint(in: colorScheme)
    return label + AttributedString(" \(line.text)")
  }

  private var footer: some View {
    VStack(spacing: 8) {
      if meeting.phase != .idle && meeting.phase != .preparing {
        MeetingWaveforms(
          meters: meeting.meters, includeMicrophone: meeting.includesMicrophone,
          frozen: !meeting.phase.canPause)
      }
      actions
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background(palette.insetFill)
    .overlay(alignment: .top) {
      Rectangle()
        .fill(palette.separator)
        .frame(height: 1 / displayScale)
    }
  }

  private var actions: some View {
    HStack(spacing: 8) {
      Button("Copy Transcript", action: meeting.copy)
        .disabled(!meeting.hasTranscript)
      Spacer()
      if meeting.phase == .idle {
        Button("Test echo setup…") {
          guard let application = meeting.selectedApplication, !meeting.echoTest.isRunning else { return }
          meeting.echoTest.clear()
          echoTestTarget = EchoTestTarget(application: application)
        }
        .disabled(meeting.selectedApplication == nil)
        .help("Measure the selected app’s playback and your microphone for echo.")
        Button("Start", action: meeting.startSelectedApplication)
        .buttonStyle(.borderedProminent)
        .disabled(meeting.selectedApplication == nil)
      } else if meeting.phase == .preparing {
        Button("Cancel", action: meeting.stop)
      } else if meeting.isRefining {
        Button("Cancel refinement", action: meeting.cancelRefinement)
      } else {
        if meeting.phase.canPause {
          Button("Pause", action: meeting.pause)
        } else if meeting.phase == .paused {
          Button("Resume", action: meeting.resume)
            .buttonStyle(.borderedProminent)
        }
        if meeting.phase.canStop {
          Button(action: meeting.stop) {
            Text("Stop").foregroundStyle(
              colorScheme == .dark ? Color(red: 1, green: 0.75, blue: 0.74) : Color(nsColor: .systemRed))
          }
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
        .font(.caption.bold())
        .foregroundStyle(frozen ? DesktopWindowPalette(colorScheme: colorScheme).secondaryText : tint)
      WaveformBars(levels: meters.levels(for: source), frozen: frozen, tint: tint)
    }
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
