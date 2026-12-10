import Foundation

public final class MeetingModelStatus: ObservableObject, @unchecked Sendable {
  public static let shared = MeetingModelStatus()

  public typealias State = ModelLifecycleState

  @Published private var states: [MeetingOptionalModel: State] = [:]
  @Published private var modelsInUse: Set<MeetingOptionalModel> = []

  private init() { refresh() }

  public func state(for model: MeetingOptionalModel) -> State { states[model, default: .notDownloaded] }

  public func isInUse(_ model: MeetingOptionalModel) -> Bool { modelsInUse.contains(model) }

  public func refresh() {
    onMain {
      for model in MeetingOptionalModel.allCases {
        let state = self.state(for: model)
        guard !state.isBusy, state != .loaded else { continue }
        self.states[model] = model.isDownloaded ? .notLoaded : .notDownloaded
      }
    }
  }

  func set(_ state: State, for model: MeetingOptionalModel) {
    onMain { self.states[model] = state }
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
