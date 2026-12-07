import AppKit
import Core
import SwiftUI

@MainActor
final class MeetingTranscription: ObservableObject {
  enum Phase {
    case idle, preparing, transcribing, pausing, paused, resuming, finishing

    var canStop: Bool {
      switch self {
      case .transcribing, .pausing, .paused, .resuming: return true
      case .idle, .preparing, .finishing: return false
      }
    }

    var progressLabel: String? {
      switch self {
      case .preparing: return "Preparing…"
      case .pausing: return "Pausing…"
      case .resuming: return "Resuming…"
      case .finishing: return "Finishing…"
      case .idle, .transcribing, .paused: return nil
      }
    }
  }

  private struct Session {
    let application: NSRunningApplication
    let microphone: Bool
    let precision: ParakeetEncoderPrecision
  }

  @Published private(set) var phase: Phase = .idle
  @Published private(set) var committed: [MeetingTranscriptLine] = []
  @Published private(set) var preview: [MeetingTranscriptLine] = []
  @Published private(set) var error: String?
  @Published var microphone = true
  @Published var selectedPID: pid_t?
  let meters = MeetingAudioMeters()

  private var task: Task<Void, Never>?
  private var meterTask: Task<Void, Never>?
  private var session: Session?
  private var capture: MeetingAudioCapture?
  private var captureStopTask: Task<Void, Never>?

  var hasTranscript: Bool { !committed.isEmpty || !preview.isEmpty }

  func start(application: NSRunningApplication) {
    guard phase == .idle else { return }
    beginCapture(Session(
      application: application, microphone: microphone, precision: DictationSettings.encoderPrecision),
      resuming: false)
  }

  func pause() {
    guard phase == .transcribing else { return }
    phase = .pausing
    stopCapture()
  }

  func resume() {
    guard phase == .paused, let session else { return }
    guard !session.application.isTerminated else {
      error = "The selected app has closed. Stop this transcript and start a new one."
      return
    }
    beginCapture(session, resuming: true)
  }

  private func beginCapture(_ session: Session, resuming: Bool) {
    guard ModelDownloader.modelsPresent(precision: session.precision) else {
      error = "Download the dictation model in Settings before transcribing."
      return
    }
    error = nil
    phase = resuming ? .resuming : .preparing
    self.session = session
    let capture = MeetingAudioCapture()
    self.capture = capture
    task = Task {
      let transcriber = ParakeetTranscriber.shared
      await transcriber.setMeetingActive(true)
      do {
        try Task.checkCancellation()
        try await transcriber.prepare(precision: session.precision)
        try Task.checkCancellation()
        try await capture.start(
          applicationPID: session.application.processIdentifier, microphone: session.microphone)
        try Task.checkCancellation()

        if !resuming { committed = [] }
        preview = []
        phase = .transcribing
        startMeters(capture)
        var previousRevision: UInt?
        while phase == .transcribing && !session.application.isTerminated && capture.failure == nil {
          let audio = capture.snapshot(finishing: false)
          if audio.frameCount > 0 && audio.revision != previousRevision {
            previousRevision = audio.revision
            let update = try await transcriber.transcribeMeetingAudio(audio, finishing: false)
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

        let captureFailure = phase == .transcribing ? capture.failure : nil
        if phase == .transcribing { phase = .finishing }
        stopCapture()
        await captureStopTask?.value
        var audio = capture.snapshot(finishing: true)
        while audio.frameCount > 0 {
          let update = try await transcriber.transcribeMeetingAudio(audio, finishing: true)
          capture.consume(update.consumedFrames)
          append(update.lines)
          preview = []
          audio = capture.snapshot(finishing: true)
        }
        error = captureFailure
      } catch is CancellationError {
        stopCapture()
        await captureStopTask?.value
      } catch {
        stopCapture()
        await captureStopTask?.value
        self.error = error.localizedDescription
        append(preview)
      }
      await transcriber.setMeetingActive(false)
      preview = []
      self.capture = nil
      captureStopTask = nil
      task = nil
      if phase == .pausing || phase == .resuming {
        phase = .paused
      } else {
        self.session = nil
        phase = .idle
      }
    }
  }

  func stop() {
    switch phase {
    case .preparing, .resuming:
      capture?.stopAcceptingAudio()
      phase = .finishing
      task?.cancel()
    case .transcribing:
      phase = .finishing
      stopCapture()
    case .pausing:
      phase = .finishing
    case .paused:
      session = nil
      phase = .idle
    case .idle, .finishing:
      break
    }
  }

  private func stopCapture() {
    guard captureStopTask == nil, let capture else { return }
    // Close the input immediately, even while the preview decoder is busy.
    // The session task waits for the same stop before it drains the buffer.
    capture.stopAcceptingAudio()
    meterTask?.cancel()
    meterTask = nil
    meters.reset()
    captureStopTask = Task { await capture.stop() }
  }

  private func startMeters(_ capture: MeetingAudioCapture) {
    meterTask = Task { [weak self] in
      while !Task.isCancelled {
        guard self?.phase == .transcribing else { return }
        self?.meters.push(capture.takeLevels())
        try? await Task.sleep(for: .milliseconds(50))
      }
    }
  }

  func copy() {
    guard hasTranscript else { return }
    let text = (committed + preview).map(\.formattedText).joined(separator: "\n\n")
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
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
  @ObservedObject var meeting: MeetingTranscription
  @State private var applications: [NSRunningApplication] = []

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if meeting.phase == .idle {
        sourceControls
      }
      transcript
      if meeting.phase != .idle {
        MeetingWaveforms(
          meters: meeting.meters, includeMicrophone: meeting.microphone,
          frozen: meeting.phase != .transcribing)
      }
      if let error = meeting.error {
        Label(error, systemImage: "exclamationmark.triangle")
          .font(.caption)
          .fixedSize(horizontal: false, vertical: true)
      }
      actions
    }
    .font(.callout)
    .controlSize(.small)
    .padding(14)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background {
      Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
    }
    .onAppear(perform: refreshApplications)
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
      if meeting.phase == .idle { refreshApplications() }
    }
    .onChange(of: meeting.phase) { _, phase in
      if phase == .idle { refreshApplications() }
    }
  }

  private var sourceControls: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 10) {
        Picker("Speaker audio", selection: $meeting.selectedPID) {
          Text("Choose an app").tag(nil as pid_t?)
          ForEach(applications, id: \.processIdentifier) { app in
            Text(app.localizedName ?? "Unnamed app").tag(Optional(app.processIdentifier))
          }
        }
        Toggle("Include microphone", isOn: $meeting.microphone)
      }
      Text("Captures the whole app. Muting in Meet leaves Kbdcmd’s microphone on.")
        .font(.caption)
        .foregroundStyle(Color.primary.opacity(0.76))
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var transcript: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 8) {
        if !meeting.hasTranscript {
          Text(meeting.phase == .transcribing ? "Listening…" : "The transcript will appear here.")
            .foregroundStyle(Color.primary.opacity(0.76))
        } else {
          if !meeting.committed.isEmpty {
            transcriptText(meeting.committed)
          }
          if !meeting.preview.isEmpty {
            transcriptText(meeting.preview)
              .foregroundStyle(Color.primary.opacity(0.8))
          }
        }
      }
      .textSelection(.enabled)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .defaultScrollAnchor(.bottom, for: .sizeChanges)
    .frame(maxHeight: .infinity)
  }

  private func transcriptText(_ lines: [MeetingTranscriptLine]) -> Text {
    var transcript = AttributedString()
    for (index, line) in lines.enumerated() {
      if index > 0 { transcript += AttributedString("\n\n") }
      var label = AttributedString("\(line.source.label):")
      label.inlinePresentationIntent = .stronglyEmphasized
      transcript += label
      transcript += AttributedString(" \(line.text)")
    }
    return Text(transcript)
  }

  private var actions: some View {
    HStack(spacing: 8) {
      if meeting.phase == .transcribing {
        Circle()
          .fill(Color.accentColor)
          .frame(width: 10, height: 10)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel("Listening")
      } else if meeting.phase == .paused {
        Label("Paused", systemImage: "pause.circle")
          .foregroundStyle(.secondary)
      } else if let progressLabel = meeting.phase.progressLabel {
        ProgressView().controlSize(.small)
        Text(progressLabel)
          .foregroundStyle(.secondary)
      }

      Spacer()
      Button("Copy Transcript", action: meeting.copy)
        .disabled(!meeting.hasTranscript)
      if meeting.phase == .idle {
        Button("Start") {
          guard let app = applications.first(where: { $0.processIdentifier == meeting.selectedPID })
          else { return }
          meeting.start(application: app)
        }
        .buttonStyle(.borderedProminent)
        .disabled(meeting.selectedPID == nil)
      } else if meeting.phase == .preparing {
        Button("Cancel", action: meeting.stop)
      } else {
        if meeting.phase == .transcribing {
          Button("Pause", action: meeting.pause)
        } else if meeting.phase == .paused {
          Button("Resume", action: meeting.resume)
            .buttonStyle(.borderedProminent)
        }
        if meeting.phase.canStop {
          Button("Stop", action: meeting.stop)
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
    if meeting.phase == .idle && !applications.contains(where: { $0.processIdentifier == meeting.selectedPID }) {
      meeting.selectedPID = nil
    }
  }
}

private struct MeetingWaveforms: View {
  @ObservedObject var meters: MeetingAudioMeters
  let includeMicrophone: Bool
  let frozen: Bool

  var body: some View {
    HStack(spacing: 14) {
      waveform(for: .call)
      if includeMicrophone { waveform(for: .microphone) }
    }
  }

  private func waveform(for source: MeetingAudioSource) -> some View {
    HStack(spacing: 6) {
      Text(source.label)
        .font(.caption.bold())
        .foregroundStyle(.primary)
      WaveformBars(levels: meters.levels(for: source), frozen: frozen)
    }
  }
}
