import Core
import SwiftUI

struct MeetingModelPerformanceSettings: View {
  let meeting: MeetingTranscription
  let workload: ModelHardwareBenchmark.Workload
  let speechModelsBusy: Bool

  @Environment(\.colorScheme) private var colorScheme
  @ObservedObject private var speechStatus: DictationModelStatus
  @ObservedObject private var meetingModelStatus = MeetingModelStatus.shared
  @ViewState private var meetingIsIdle: Bool
  @ViewState private var echoTestIsRunning: Bool
  @ViewState private var savedResult: ModelHardwareBenchmark.Result?
  @ViewState private var task: Task<Void, Never>?
  @ViewState private var runID: UUID?
  @ViewState private var testingPolicy: ModelHardwareBenchmark.Policy?
  @ViewState private var isCancelling = false
  @ViewState private var isResetting = false
  @ViewState private var error: String?

  init(meeting: MeetingTranscription, workload: ModelHardwareBenchmark.Workload, speechModelsBusy: Bool) {
    self.meeting = meeting
    self.workload = workload
    self.speechModelsBusy = speechModelsBusy
    self.speechStatus = DictationModelStatus.forModel(workload.selection.model)
    _meetingIsIdle = ViewState(initialValue: meeting.phase == .idle)
    _echoTestIsRunning = ViewState(initialValue: meeting.echoTest.isRunning)
  }

  private var palette: DesktopWindowPalette { DesktopWindowPalette(colorScheme: colorScheme) }
  private var result: ModelHardwareBenchmark.Result? {
    guard savedResult?.workload == workload else { return nil }
    return savedResult
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 5) {
          Text("Model performance")
          Text(detail)
            .font(.caption)
            .foregroundStyle(palette.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 0)
        if task != nil {
          ProgressView().controlSize(.small)
          Button("Cancel", action: cancel)
            .disabled(isCancelling)
        } else {
          if let result, result.policy != .standard {
            Button("Use defaults", action: reset)
              .disabled(!canChangeProfile || isResetting)
          }
          Button("Test performance", action: start)
            .help("The first test may take longer while Core ML prepares the models.")
            .disabled(!canChangeProfile || !missingModels.isEmpty || isResetting)
        }
      }
      if let error {
        Label(error, systemImage: "exclamationmark.triangle")
          .font(.caption)
          .foregroundStyle(palette.secondaryText)
          .fixedSize(horizontal: false, vertical: true)
      }
      if let result, task == nil {
        measurements(result)
      }
    }
    .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
    .padding(.vertical, 8)
    .task(id: workload) { await refreshResult() }
    .onReceive(meeting.$phase.map { $0 == .idle }.removeDuplicates()) { meetingIsIdle = $0 }
    .onReceive(meeting.echoTest.$phase.map { $0 != .idle }.removeDuplicates()) { echoTestIsRunning = $0 }
    .onChange(of: canChangeProfile) { _, available in
      if !available { cancel() }
    }
    .onChange(of: workload) { _, _ in cancel() }
    .onDisappear(perform: cancel)
  }

  private var canChangeProfile: Bool {
    meetingIsIdle && !echoTestIsRunning && !speechModelsBusy
      && !MeetingOptionalModel.allCases.contains { meetingModelStatus.state(for: $0).isBusy }
  }

  private var missingModels: [String] {
    var models: [String] = []
    if speechStatus.fileAvailability(for: workload.precision) != .ready { models.append(workload.selection.model.displayName) }
    if workload.options.contains(.neuralEcho), meetingModelStatus.fileAvailability(for: .neuralEcho) != .ready {
      models.append("LocalVQE")
    }
    if workload.options.contains(.speakerLabels), meetingModelStatus.fileAvailability(for: .speakerDiarization) != .ready {
      models.append(MeetingOptionalModel.speakerDiarization.displayName)
    }
    return models
  }

  private var detail: String {
    if isCancelling { return "Cancelling performance test…" }
    if let testingPolicy { return "Testing \(label(for: testingPolicy))…" }
    if task != nil { return "Preparing local sample audio…" }
    let missing = missingModels
    if !missing.isEmpty { return "Download \(missing.formatted()) to run the test." }
    if !canChangeProfile { return "Run the test when recording and model preparation are idle." }
    if let result {
      if result.policy == .standard { return "App defaults selected for these models." }
      return "\(label(for: result.policy)) selected for the next meeting with these models."
    }
    return "Use local sample audio to test and select a compute setting for the enabled models."
  }

  private func measurements(_ result: ModelHardwareBenchmark.Result) -> some View {
    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
      GridRow {
        Text("Compute setting")
        Text("Load")
        Text("Replay")
      }
      .fontWeight(.semibold)
      ForEach(result.measurements, id: \.policy) { measurement in
        GridRow {
          Text(label(for: measurement.policy))
            .fontWeight(measurement.policy == result.policy ? .semibold : .regular)
          Text(seconds(measurement.loadSeconds))
          if let failure = measurement.failure {
            Text("Unavailable").help(failure)
          } else {
            Text(measurement.outputMatched ? seconds(measurement.inferenceSeconds) : "Output differed")
          }
        }
      }
    }
    .font(.caption)
    .monospacedDigit()
    .foregroundStyle(palette.secondaryText)
  }

  private func seconds(_ value: Double?) -> String {
    value.map { "\($0.formatted(.number.precision(.fractionLength(2)))) s" } ?? "—"
  }

  private func label(for policy: ModelHardwareBenchmark.Policy) -> String {
    switch policy {
    case .standard: return "App defaults"
    case .all: return "All compute units"
    case .cpuOnly: return "CPU only"
    }
  }

  private func refreshResult() async {
    let saved = await ModelHardwareBenchmark.shared.savedResult(for: workload)
    if !Task.isCancelled { savedResult = saved }
  }

  private func start() {
    guard task == nil, !isResetting, canChangeProfile, missingModels.isEmpty,
      meeting.phase == .idle, !meeting.echoTest.isRunning, !DictationController.shared.isEngaged
    else { return }
    let id = UUID()
    runID = id
    error = nil
    task = Task {
      defer {
        task = nil
        runID = nil
        testingPolicy = nil
        isCancelling = false
      }
      do {
        let fixture = try await MeetingBenchmarkAudio.synthesize()
        let replay = ModelHardwareBenchmark.Replay(playback: fixture.playback, microphone: fixture.microphone)
        let tested = try await ModelHardwareBenchmark.shared.run(workload, replay: replay) { policy in
          Task { @MainActor in
            if runID == id, !isCancelling { testingPolicy = policy }
          }
        }
        try Task.checkCancellation()
        guard meeting.phase == .idle, !meeting.echoTest.isRunning, !DictationController.shared.isEngaged else { return }
        try await ModelHardwareBenchmark.shared.save(tested, for: workload)
        try Task.checkCancellation()
        savedResult = tested
      } catch is CancellationError {
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
    }
  }

  private func cancel() {
    guard let task, !isCancelling else { return }
    isCancelling = true
    task.cancel()
  }

  private func reset() {
    guard canChangeProfile, !isResetting else { return }
    isResetting = true
    error = nil
    Task {
      defer { isResetting = false }
      do {
        try await ModelHardwareBenchmark.shared.reset(workload)
        if savedResult?.workload == workload { savedResult = nil }
      } catch {
        self.error = error.localizedDescription
      }
    }
  }
}
