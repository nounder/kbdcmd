@preconcurrency import CoreML
import Foundation

typealias MeetingModelPreparation =
  @Sendable (MeetingOptionalModel, URL?, @escaping @Sendable (ModelDownloadPhase) -> Void) async throws -> URL

// All model and preparation state is isolated to the ParakeetTranscriber actor.
final class MeetingModelLifecycle {
  enum LoadedModel {
    case echo(MeetingNeuralEcho)
    case diarization(CommunitySpeakerModels)

    var identity: ObjectIdentifier {
      switch self {
      case .echo(let model): return ObjectIdentifier(model)
      case .diarization(let model): return ObjectIdentifier(model)
      }
    }
  }

  fileprivate struct Waiter {
    let needsModel: Bool
    let continuation: CheckedContinuation<Void, Error>
  }

  fileprivate struct Preparation {
    let id: UUID
    let task: Task<Void, Never>
    var waiters: [UUID: Waiter]
    var verifiedOnDisk = false
  }

  fileprivate let cache: URL?
  fileprivate let prepare: MeetingModelPreparation
  fileprivate let status: MeetingModelStatus?
  fileprivate var states: [MeetingOptionalModel: MeetingModelStatus.State] = [:]
  fileprivate var inUse: Set<MeetingOptionalModel> = []
  fileprivate var deleting: Set<MeetingOptionalModel> = []
  fileprivate var preparations: [MeetingOptionalModel: Preparation] = [:]
  fileprivate var idleUnloads: [MeetingOptionalModel: Task<Void, Never>] = [:]
  fileprivate var policies: [MeetingOptionalModel: ModelHardwareBenchmark.Policy] = [:]
  fileprivate(set) var loaded: [MeetingOptionalModel: LoadedModel] = [:]

  init(
    cache: URL? = nil, prepare: MeetingModelPreparation? = nil, status: MeetingModelStatus? = nil,
    loaded: [MeetingOptionalModel: LoadedModel] = [:]
  ) {
    self.cache = cache
    self.prepare = prepare ?? { model, cache, phase in
      if let cache { return try await model.preparedURL(in: cache, phase: phase) }
      return try await model.preparedURL(phase: phase)
    }
    self.status = status
    self.loaded = loaded
  }

  var isManagingModels: Bool { !preparations.isEmpty || !deleting.isEmpty }

  func modelsRequiringPolicyChange(
    to policy: ModelHardwareBenchmark.Policy, for workload: ModelHardwareBenchmark.Workload
  ) -> [MeetingOptionalModel]? {
    let models = workload.optionalModels
    guard models.allSatisfy({ preparations[$0] == nil && !deleting.contains($0) }) else { return nil }
    let units = policy.computeUnits(default: .cpuOnly)
    let changes = models.filter { (policies[$0] ?? policy).computeUnits(default: .cpuOnly) != units }
    guard changes.allSatisfy({ !inUse.contains($0) }) else { return nil }
    return changes
  }

  static func loadModel(
    _ model: MeetingOptionalModel, from url: URL, policy: ModelHardwareBenchmark.Policy
  ) async throws -> LoadedModel {
    let configuration = MLModelConfiguration()
    configuration.computeUnits = policy.computeUnits(default: .cpuOnly)
    switch model {
    case .neuralEcho:
      let loadedModel = try await MLModel.load(contentsOf: url, configuration: configuration)
      try Task.checkCancellation()
      return .echo(try MeetingNeuralEcho(model: loadedModel))
    case .speakerDiarization:
      return .diarization(try await CommunitySpeakerModels(directory: url, configuration: configuration))
    }
  }

  fileprivate func diskState(for model: MeetingOptionalModel) -> MeetingModelStatus.State {
    let isDownloaded = cache.map { model.isDownloaded(in: $0) } ?? model.isDownloaded
    return isDownloaded ? .notLoaded : .notDownloaded
  }

  fileprivate func setState(_ state: MeetingModelStatus.State, for model: MeetingOptionalModel) {
    states[model] = state
    status?.set(state, for: model)
  }
}

extension ParakeetTranscriber {
  public func downloadMeetingModel(_ model: MeetingOptionalModel) async throws {
    try await prepareMeetingModel(model, needsModel: false)
  }

  public func loadMeetingModel(_ model: MeetingOptionalModel) async throws {
    try await prepareMeetingModel(model, needsModel: true)
  }

  @discardableResult
  public func unloadMeetingModel(_ model: MeetingOptionalModel) -> Bool {
    guard !meetingModels.inUse.contains(model), meetingModels.preparations[model] == nil,
      !meetingModels.deleting.contains(model), meetingModels.loaded.removeValue(forKey: model) != nil
    else { return false }
    meetingModels.policies.removeValue(forKey: model)
    meetingModels.idleUnloads.removeValue(forKey: model)?.cancel()
    meetingModels.setState(meetingModels.diskState(for: model), for: model)
    return true
  }

  public func deleteMeetingModel(_ model: MeetingOptionalModel) async throws {
    try Task.checkCancellation()
    guard !meetingModels.inUse.contains(model) else {
      throw DictationError.processingFailed("end the meeting before deleting \(model.displayName)")
    }
    guard meetingModels.preparations[model] == nil, meetingModels.deleting.insert(model).inserted else {
      throw DictationError.processingFailed("\(model.displayName) is busy")
    }
    meetingModels.idleUnloads.removeValue(forKey: model)?.cancel()
    meetingModels.loaded.removeValue(forKey: model)
    meetingModels.policies.removeValue(forKey: model)
    meetingModels.setState(.deleting, for: model)
    defer {
      meetingModels.deleting.remove(model)
      meetingModels.setState(meetingModels.diskState(for: model), for: model)
    }
    if let cache = meetingModels.cache { try await model.deleteDownloadedModel(in: cache) }
    else { try await model.deleteDownloadedModel() }
  }

  public func updateMeetingModelUnloadDelay(_ model: MeetingOptionalModel) {
    scheduleMeetingModelUnload(model)
  }

  func meetingModelState(_ model: MeetingOptionalModel) -> MeetingModelStatus.State {
    meetingModels.states[model] ?? meetingModels.diskState(for: model)
  }

  func meetingModelIsInUse(_ model: MeetingOptionalModel) -> Bool {
    meetingModels.inUse.contains(model)
  }

  func loadedMeetingModelIdentity(_ model: MeetingOptionalModel) -> ObjectIdentifier? {
    meetingModels.loaded[model]?.identity
  }

  func reserveMeetingModels(_ options: MeetingProcessingOptions) {
    var requested: Set<MeetingOptionalModel> = []
    if options.contains(.neuralEcho) { requested.insert(.neuralEcho) }
    if options.contains(.speakerLabels) { requested.insert(.speakerDiarization) }
    let changed = meetingModels.inUse.symmetricDifference(requested)
    meetingModels.inUse = requested
    meetingModels.status?.setModelsInUse(requested)
    for model in changed { scheduleMeetingModelUnload(model) }
  }

  private func scheduleMeetingModelUnload(_ model: MeetingOptionalModel) {
    meetingModels.idleUnloads.removeValue(forKey: model)?.cancel()
    guard meetingModels.loaded[model] != nil, !meetingModels.inUse.contains(model) else { return }
    let delay = MeetingModelSettings.unloadDelay(for: model).rawValue
    guard delay >= 0 else { return }
    if delay == 0 {
      unloadMeetingModel(model)
      return
    }
    meetingModels.idleUnloads[model] = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      await self?.unloadMeetingModelWhenIdle(model)
    }
  }

  private func unloadMeetingModelWhenIdle(_ model: MeetingOptionalModel) {
    guard !Task.isCancelled else { return }
    unloadMeetingModel(model)
  }

  private func prepareMeetingModel(_ model: MeetingOptionalModel, needsModel: Bool) async throws {
    try Task.checkCancellation()
    guard !meetingModels.deleting.contains(model) else {
      throw DictationError.processingFailed("\(model.displayName) is being deleted")
    }
    if meetingModels.loaded[model] != nil {
      scheduleMeetingModelUnload(model)
      return
    }
    if !needsModel, meetingModels.preparations[model]?.verifiedOnDisk == true { return }

    let waiterID = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        guard !Task.isCancelled else {
          continuation.resume(throwing: CancellationError())
          return
        }
        let waiter = MeetingModelLifecycle.Waiter(needsModel: needsModel, continuation: continuation)
        if meetingModels.preparations[model] != nil {
          meetingModels.preparations[model]?.waiters[waiterID] = waiter
        } else {
          startMeetingModelPreparation(model, waiters: [waiterID: waiter])
        }
      }
    } onCancel: {
      Task { await self.cancelMeetingModelPreparation(model, waiterID: waiterID) }
    }
    try Task.checkCancellation()
  }

  private func startMeetingModelPreparation(
    _ model: MeetingOptionalModel, waiters: [UUID: MeetingModelLifecycle.Waiter]
  ) {
    let id = UUID()
    let task = Task { await runMeetingModelPreparation(model, id: id) }
    meetingModels.preparations[model] = .init(id: id, task: task, waiters: waiters)
    let hasModel = meetingModels.diskState(for: model) == .notLoaded
    meetingModels.setState(hasModel ? .checkingFiles : .preparingDownload, for: model)
  }

  private func cancelMeetingModelPreparation(_ model: MeetingOptionalModel, waiterID: UUID) {
    guard let waiter = meetingModels.preparations[model]?.waiters.removeValue(forKey: waiterID) else { return }
    if let preparation = meetingModels.preparations[model], preparation.waiters.isEmpty {
      preparation.task.cancel()
    }
    waiter.continuation.resume(throwing: CancellationError())
  }

  private func runMeetingModelPreparation(_ model: MeetingOptionalModel, id: UUID) async {
    do {
      try Task.checkCancellation()
      let url = try await meetingModels.prepare(model, meetingModels.cache) { [weak self] phase in
        Task { await self?.recordMeetingModelDownload(phase, for: model, preparationID: id) }
      }
      try Task.checkCancellation()
      // The verified bundle is ready even if a separate caller also needs Core ML to load it.
      if let waiters = meetingModels.preparations[model]?.waiters {
        meetingModels.preparations[model]?.verifiedOnDisk = true
        for (waiterID, waiter) in waiters where !waiter.needsModel {
          meetingModels.preparations[model]?.waiters.removeValue(forKey: waiterID)
          waiter.continuation.resume()
        }
      }
      if meetingModels.preparations[model]?.waiters.isEmpty == false {
        meetingModels.setState(.loading, for: model)
        let policy = computePolicy(for: model)
        do {
          meetingModels.loaded[model] = try await MeetingModelLifecycle.loadModel(model, from: url, policy: policy)
          meetingModels.policies[model] = policy
        } catch {
          try Task.checkCancellation()
          guard policy != .standard else { throw error }
          meetingModels.loaded[model] = try await MeetingModelLifecycle.loadModel(model, from: url, policy: .standard)
          meetingModels.policies[model] = .standard
        }
      }
      finishMeetingModelPreparation(model, result: .success(()))
    } catch {
      finishMeetingModelPreparation(model, result: .failure(error))
    }
  }

  private func finishMeetingModelPreparation(_ model: MeetingOptionalModel, result: Result<Void, Error>) {
    guard let preparation = meetingModels.preparations.removeValue(forKey: model) else { return }
    if preparation.task.isCancelled, !preparation.waiters.isEmpty {
      // New callers arrived while the cancelled preparation was releasing the cache.
      startMeetingModelPreparation(model, waiters: preparation.waiters)
      return
    }
    let state: MeetingModelStatus.State =
      meetingModels.loaded[model] == nil ? meetingModels.diskState(for: model) : .loaded
    meetingModels.setState(state, for: model)
    scheduleMeetingModelUnload(model)
    for waiter in preparation.waiters.values { waiter.continuation.resume(with: result) }
  }

  private func recordMeetingModelDownload(
    _ phase: ModelDownloadPhase, for model: MeetingOptionalModel, preparationID: UUID
  ) {
    guard let preparation = meetingModels.preparations[model],
      preparation.id == preparationID, !preparation.verifiedOnDisk,
      !preparation.task.isCancelled, let state = meetingModels.states[model], state != .verifyingDownload
    else { return }
    let updated = phase.lifecycleState
    switch (state, updated) {
    case (_, .checkingFiles): return
    case (.checkingFiles, .preparingDownload): break
    case (_, .preparingDownload): return
    case (.downloading(let current), .downloading(let percent)) where current >= percent: return
    default: break
    }
    meetingModels.setState(updated, for: model)
  }
}
