import Foundation

public final class MeetingModelStatus: ObservableObject, @unchecked Sendable {
  public static let shared = MeetingModelStatus()

  public typealias State = ModelLifecycleState

  @Published private var states: [MeetingOptionalModel: State] = [:]
  @Published private var modelsInUse: Set<MeetingOptionalModel> = []
  @Published private var installed: [MeetingOptionalModel: ModelFileAvailability] = [:]
  private var fileRefresh: Task<Void, Never>?

  private init() { refresh() }

  public func state(for model: MeetingOptionalModel) -> State { states[model, default: .notDownloaded] }

  public func isInUse(_ model: MeetingOptionalModel) -> Bool { modelsInUse.contains(model) }

  public func fileAvailability(for model: MeetingOptionalModel) -> ModelFileAvailability {
    installed[model, default: .missing]
  }

  public func refresh() {
    onMain {
      self.fileRefresh?.cancel()
      self.fileRefresh = Task { @MainActor in
        let files = await MeetingOptionalModel.installedFiles()
        guard !Task.isCancelled else { return }
        if self.installed != files { self.installed = files }
        for (model, availability) in files {
          let state = self.state(for: model)
          guard !state.isBusy, state != .loaded else { continue }
          let diskState: State = availability == .ready ? .notLoaded : .notDownloaded
          if state != diskState { self.states[model] = diskState }
        }
      }
    }
  }

  func set(_ state: State, for model: MeetingOptionalModel) {
    onMain {
      self.states[model] = state
      if !state.isBusy { self.refresh() }
    }
  }

  func setModelsInUse(_ models: Set<MeetingOptionalModel>) {
    onMain { self.modelsInUse = models }
  }

  private func onMain(_ work: @escaping () -> Void) {
    if Thread.isMainThread { work() }
    else { DispatchQueue.main.async(execute: work) }
  }
}

public enum MeetingModelSettings {
  public static let neuralEchoKey = "meetingTranscript.neuralEcho"
  public static let speakerLabelsKey = "meetingTranscript.speakerLabels"
  public static let defaultNeuralEcho = true

  public static func neuralEchoEnabled(in defaults: UserDefaults = .standard) -> Bool {
    defaults.object(forKey: neuralEchoKey) as? Bool ?? defaultNeuralEcho
  }

  public static func unloadDelay(for model: MeetingOptionalModel) -> DictationSettings.ModelUnloadDelay {
    let value = UserDefaults.standard.object(forKey: unloadDelayKey(for: model)) as? Int
    return value.flatMap(DictationSettings.ModelUnloadDelay.init(rawValue:)) ?? .fiveMinutes
  }

  public static func setUnloadDelay(_ delay: DictationSettings.ModelUnloadDelay, for model: MeetingOptionalModel) {
    UserDefaults.standard.set(delay.rawValue, forKey: unloadDelayKey(for: model))
  }

  private static func unloadDelayKey(for model: MeetingOptionalModel) -> String {
    "meetingTranscript.modelUnloadDelay.\(model.rawValue)"
  }
}
