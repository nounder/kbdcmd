import Foundation

// Observable model lifecycle state for UI. Updated from the transcriber and
// downloader; always mutated on the main queue.
public final class DictationModelStatus: ObservableObject, @unchecked Sendable {
  public static let shared = DictationModelStatus()

  public typealias State = ModelLifecycleState

  @Published public private(set) var state: State = .notDownloaded
  @Published public private(set) var isInUse = false
  private var lifecycleState: State = .notDownloaded
  private var downloadState: State?

  private init() {
    refresh()
  }

  // Sync disk state without downgrading an active download/load/loaded state.
  public func refresh() {
    onMain {
      guard !self.state.isBusy, self.state != .loaded else { return }
      self.lifecycleState = ModelDownloader.modelsPresent(precision: DictationSettings.encoderPrecision)
        ? .notLoaded : .notDownloaded
      self.publish()
    }
  }

  func set(_ newState: State) {
    onMain {
      self.lifecycleState = newState
      self.publish()
    }
  }

  func setDownloadPhase(_ phase: ModelDownloadPhase) {
    onMain {
      self.downloadState = phase.lifecycleState
      self.publish()
    }
  }

  func finishDownload(available: Bool) {
    onMain {
      if self.lifecycleState == .notDownloaded || self.lifecycleState == .notLoaded {
        self.lifecycleState = available ? .notLoaded : .notDownloaded
      }
      self.downloadState = nil
      self.publish()
    }
  }

  func setInUse(_ inUse: Bool) {
    onMain { self.isInUse = inUse }
  }

  private func publish() {
    let updated = downloadState ?? lifecycleState
    if state != updated { state = updated }
  }

  private func onMain(_ work: @escaping () -> Void) {
    if Thread.isMainThread {
      work()
    } else {
      DispatchQueue.main.async(execute: work)
    }
  }
}
