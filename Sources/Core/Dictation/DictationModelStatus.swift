import Foundation

// Observable model lifecycle state for UI. Updated from the transcriber and
// downloader; always mutated on the main queue.
public final class DictationModelStatus: ObservableObject, @unchecked Sendable {
  public static let shared = DictationModelStatus()

  public typealias State = ModelLifecycleState

  @Published public private(set) var state: State = .notDownloaded
  @Published public private(set) var isInUse = false
  @Published private var installed: (precision: ParakeetEncoderPrecision, files: ModelFileAvailability)?
  private var fileRefresh: Task<Void, Never>?
  private var lifecycleState: State = .notDownloaded
  private var downloadState: State?

  private init() {
    refresh()
  }

  public func fileAvailability(for precision: ParakeetEncoderPrecision) -> ModelFileAvailability {
    guard let installed, installed.precision == precision else { return .missing }
    return installed.files
  }

  public func refresh() {
    onMain {
      self.fileRefresh?.cancel()
      self.fileRefresh = Task { @MainActor in
        let precision = DictationSettings.encoderPrecision
        let files = await ModelDownloader.fileAvailability(precision: precision)
        guard !Task.isCancelled, precision == DictationSettings.encoderPrecision else { return }
        if self.installed?.precision != precision || self.installed?.files != files {
          self.installed = (precision, files)
        }
        if !self.state.isBusy, self.state != .loaded {
          self.lifecycleState = files == .ready ? .notLoaded : .notDownloaded
          self.publish()
        }
      }
    }
  }

  func set(_ newState: State) {
    onMain {
      self.lifecycleState = newState
      self.publish()
      if !newState.isBusy { self.refresh() }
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
      self.refresh()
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
