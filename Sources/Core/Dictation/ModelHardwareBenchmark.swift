@preconcurrency import CoreML
import Darwin
import Foundation

public actor ModelHardwareBenchmark {
  public static let shared = ModelHardwareBenchmark()

  public struct Workload: Codable, Equatable, Sendable {
    public let precision: ParakeetEncoderPrecision
    private let optionBits: UInt8
    // Older v3 profiles have no model field.
    private let model: SpeechModel?

    public var selection: SpeechSelection {
      SpeechSelection(model: model ?? .parakeetV3, precision: precision)
    }

    public var options: MeetingProcessingOptions { MeetingProcessingOptions(rawValue: optionBits) }

    public init(precision: ParakeetEncoderPrecision, options: MeetingProcessingOptions, model: SpeechModel = .parakeetV3) {
      self.model = model == .parakeetV3 ? nil : model
      self.precision = model == .parakeetV3 ? precision : .int8
      optionBits = options.intersection([.neuralEcho, .speakerLabels]).rawValue
    }

    var optionalModels: [MeetingOptionalModel] {
      MeetingOptionalModel.allCases.filter { model in
        switch model {
        case .neuralEcho: return options.contains(.neuralEcho)
        case .speakerDiarization: return options.contains(.speakerLabels)
        }
      }
    }

    fileprivate var storageKey: String {
      let base = "meetingTranscript.hardwareBenchmark.\(precision.rawValue).\(optionBits)"
      return model.map { base + "." + $0.rawValue } ?? base
    }
  }

  public struct Replay: Sendable {
    public let playback: [Float]
    public let microphone: [Float]

    public init(playback: [Float], microphone: [Float]) {
      self.playback = playback
      self.microphone = microphone
    }

    fileprivate func window() throws -> MeetingAudioWindow {
      guard playback.count == microphone.count,
        (ParakeetConstants.minimumSamples...(10 * ParakeetConstants.sampleRate)).contains(playback.count),
        [playback, microphone].allSatisfy({ track in
          track.allSatisfy { $0.isFinite && abs($0) <= 1 }
            && track.contains { abs($0) > 0.000_01 }
        })
      else { throw DictationError.invalidAudio("Provide up to 10 seconds of 16 kHz audio with speech on both tracks.") }
      return MeetingAudioWindow(tracks: [.call: playback, .microphone: microphone],
        playbackHistory: [], microphoneHistory: [], coverage: [:], captureStartSample: 0,
        bufferStartSample: 0, frameCount: playback.count, revision: 1)
    }
  }

  public enum Policy: String, Codable, Sendable, CaseIterable {
    case standard
    case all
    case cpuOnly

    func computeUnits(default standard: MLComputeUnits) -> MLComputeUnits {
      switch self {
      case .standard: return standard
      case .all: return .all
      case .cpuOnly: return .cpuOnly
      }
    }
  }

  public struct Measurement: Codable, Equatable, Sendable {
    public let policy: Policy
    public let loadSeconds: TimeInterval?
    public let inferenceSeconds: TimeInterval?
    public let outputMatched: Bool
    public let failure: String?
  }

  public struct Result: Codable, Equatable, Sendable {
    public let workload: Workload
    public let policy: Policy
    public let measurements: [Measurement]
    public let completedAt: Date
    fileprivate let fingerprint: ModelHardwareFingerprint

    init(workload: Workload, measurements: [Measurement], completedAt: Date = Date()) {
      self.workload = workload
      self.policy = ModelHardwareBenchmark.preferredPolicy(in: measurements)
      self.measurements = measurements
      self.completedAt = completedAt
      self.fingerprint = ModelHardwareFingerprint.current(for: workload)
    }
  }

  private var active: Task<Result, Error>?

  private init() {}

  public func run(
    _ workload: Workload, replay: Replay, progress: @escaping @Sendable (Policy) -> Void = { _ in }
  ) async throws -> Result {
    try Task.checkCancellation()
    guard active == nil else { throw DictationError.processingFailed("A model test is already running.") }
    let task = Task.detached(priority: .utility) {
      try await Self.measure(workload, audio: replay.window(), progress: progress)
    }
    active = task
    defer { active = nil }
    return try await withTaskCancellationHandler {
      let result = try await task.value
      try Task.checkCancellation()
      return result
    } onCancel: {
      task.cancel()
    }
  }

  public func cancel() {
    active?.cancel()
  }

  public func savedResult(for workload: Workload) -> Result? {
    ModelHardwareProfileStore.result(for: workload)
  }

  public func save(_ result: Result, for workload: Workload) async throws {
    try await Self.requireIdle()
    guard active == nil, result.workload == workload,
      result.fingerprint == ModelHardwareFingerprint.current(for: workload)
    else { throw DictationError.processingFailed("The workload changed. Run the model test again.") }
    try ModelHardwareProfileStore.save(result)
  }

  public func reset(_ workload: Workload) throws {
    guard active == nil else { throw DictationError.processingFailed("Wait for the model test to finish.") }
    ModelHardwareProfileStore.reset(workload)
  }

  private struct Word: Equatable {
    let source: MeetingAudioSource
    let speaker: String
    let text: Substring
  }

  private static func measure(
    _ workload: Workload, audio: MeetingAudioWindow, progress: @Sendable (Policy) -> Void
  ) async throws -> Result {
    try await requireIdle()
    guard workload.selection.model.isParakeet else {
      throw DictationError.processingFailed("Compute settings can only be tested with Parakeet.")
    }
    guard ModelDownloader.modelsPresent(workload.selection) else {
      throw DictationError.modelsMissing("Download the selected speech model in Settings before testing.")
    }
    var optionalURLs: [MeetingOptionalModel: URL] = [:]
    for model in workload.optionalModels {
      guard let url = try await model.cachedURL() else {
        throw DictationError.modelsMissing("Download \(model.displayName) in Settings before testing.")
      }
      optionalURLs[model] = url
    }

    progress(.standard)
    let baseline = try await measure(.standard, workload: workload, audio: audio, optionalURLs: optionalURLs)
    guard baseline.measurement.outputMatched else {
      throw DictationError.processingFailed("The replay output varied using the default model settings.")
    }
    var measurements = [baseline.measurement]
    for policy in [Policy.all, .cpuOnly] {
      try await requireIdle()
      progress(policy)
      do {
        let candidate = try await measure(
          policy, workload: workload, audio: audio, optionalURLs: optionalURLs, reference: baseline.words)
        measurements.append(candidate.measurement)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        measurements.append(Measurement(
          policy: policy, loadSeconds: nil, inferenceSeconds: nil, outputMatched: false,
          failure: error.localizedDescription))
      }
    }
    try await requireIdle()
    return Result(workload: workload, measurements: measurements)
  }

  private static func measure(
    _ policy: Policy, workload: Workload, audio: MeetingAudioWindow, optionalURLs: [MeetingOptionalModel: URL],
    reference: [Word]? = nil
  ) async throws -> (measurement: Measurement, words: [Word]) {
    try await requireIdle()
    let started = ContinuousClock.now
    let models = try await SpeechEngine.load(workload.selection, policy: policy)
    var optionals: [MeetingOptionalModel: MeetingModelLifecycle.LoadedModel] = [:]
    for model in workload.optionalModels {
      try Task.checkCancellation()
      guard let url = optionalURLs[model] else { throw DictationError.modelsMissing(model.displayName) }
      optionals[model] = try await MeetingModelLifecycle.loadModel(model, from: url, policy: policy)
    }
    let loadTime = seconds(started.duration(to: .now))
    let transcriber = ParakeetTranscriber(benchmarkSpeech: models, selection: workload.selection, optionals: optionals)
    let warmup = try await transcriber.runBenchmarkReplay(audio, options: workload.options)
    let words = words(in: warmup)
    guard Set(words.map(\.source)).count == MeetingAudioSource.allCases.count else {
      throw DictationError.processingFailed("The model did not recognize both replay tracks.")
    }
    let expected = reference ?? words
    var outputMatched = words == expected
    var timings: [TimeInterval] = []
    for _ in 0..<3 {
      try await requireIdle()
      let started = ContinuousClock.now
      let lines = try await transcriber.runBenchmarkReplay(audio, options: workload.options)
      timings.append(seconds(started.duration(to: .now)))
      outputMatched = (Self.words(in: lines) == expected) && outputMatched
    }
    let inferenceTime = timings.sorted()[timings.count / 2]
    return (Measurement(policy: policy, loadSeconds: loadTime, inferenceSeconds: inferenceTime,
      outputMatched: outputMatched, failure: nil), words)
  }

  private static func words(in lines: [MeetingTranscriptLine]) -> [Word] {
    lines.flatMap { line in
      line.text.lowercased().split { !$0.isLetter && !$0.isNumber }.map {
        Word(source: line.source, speaker: line.speakerLabel, text: $0)
      }
    }
  }

  static func preferredPolicy(in measurements: [Measurement]) -> Policy {
    guard let baseline = measurements.first(where: { $0.policy == .standard }),
      let baselineLoad = baseline.loadSeconds, let baselineInference = baseline.inferenceSeconds,
      baseline.outputMatched
    else { return .standard }
    let minimumReplayGain = max(0.030, baselineInference * 0.10)
    let maximumLoadRegression = max(0.20, baselineLoad * 0.15)
    let minimumLoadGain = max(1, baselineLoad * 0.25)
    let maximumReplayRegression = max(0.030, baselineInference * 0.15)
    // Compare the cost of loading once and processing several replay-sized chunks.
    let representativeReplayCount = 6.0
    var bestCost = baselineLoad + representativeReplayCount * baselineInference
    var chosen = Policy.standard
    for candidate in measurements where candidate.policy != .standard && candidate.outputMatched {
      guard let load = candidate.loadSeconds, let inference = candidate.inferenceSeconds else { continue }
      let replayWin = baselineInference - inference >= minimumReplayGain
        && load <= baselineLoad + maximumLoadRegression
      let loadWin = baselineLoad - load >= minimumLoadGain
        && inference <= baselineInference + maximumReplayRegression
      guard replayWin || loadWin else { continue }
      let cost = load + representativeReplayCount * inference
      if cost < bestCost {
        bestCost = cost
        chosen = candidate.policy
      }
    }
    return chosen
  }

  private static func seconds(_ duration: Duration) -> TimeInterval {
    let parts = duration.components
    return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
  }

  private static func requireIdle() async throws {
    try Task.checkCancellation()
    guard await ParakeetTranscriber.shared.isIdleForHardwareBenchmark else { throw CancellationError() }
    try Task.checkCancellation()
  }
}

fileprivate struct ModelHardwareFingerprint: Codable, Equatable, Sendable {
  let schema: Int
  let operatingSystem: String
  let hardware: String
  let parakeetRevision: String
  let optionalRevisions: [String: String]

  static func current(for workload: ModelHardwareBenchmark.Workload) -> Self {
    Self(schema: 1, operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString, hardware: hardwareModel,
      parakeetRevision: workload.selection.package?.revision ?? "",
      optionalRevisions: Dictionary(uniqueKeysWithValues: workload.optionalModels.map { ($0.rawValue, $0.revision) }))
  }

  private static let hardwareModel: String = {
    var length = 0
    guard sysctlbyname("hw.model", nil, &length, nil, 0) == 0, length > 0 else { return "unknown" }
    var bytes = [CChar](repeating: 0, count: length)
    guard sysctlbyname("hw.model", &bytes, &length, nil, 0) == 0 else { return "unknown" }
    return String(cString: bytes)
  }()
}

enum ModelHardwareProfileStore {
  static func result(
    for workload: ModelHardwareBenchmark.Workload, defaults: UserDefaults = .standard
  ) -> ModelHardwareBenchmark.Result? {
    guard let data = defaults.data(forKey: workload.storageKey),
      let result = try? JSONDecoder().decode(ModelHardwareBenchmark.Result.self, from: data),
      result.workload == workload, result.fingerprint == ModelHardwareFingerprint.current(for: workload)
    else { return nil }
    return result
  }

  static func save(_ result: ModelHardwareBenchmark.Result, defaults: UserDefaults = .standard) throws {
    let data = try JSONEncoder().encode(result)
    defaults.set(data, forKey: result.workload.storageKey)
  }

  static func reset(_ workload: ModelHardwareBenchmark.Workload, defaults: UserDefaults = .standard) {
    defaults.removeObject(forKey: workload.storageKey)
  }
}
