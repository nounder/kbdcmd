import Foundation

// Observable model lifecycle state for UI. Updated from the transcriber and
// downloader; always mutated on the main queue.
public final class DictationModelStatus: ObservableObject, @unchecked Sendable {
  public static let shared = DictationModelStatus()

  public enum State: Equatable {
    case notDownloaded
    case preparingDownload
    case downloading(Int)
    case notLoaded
    case checkingFiles
    case loading
    case loaded

    public var isDownloading: Bool {
      switch self {
      case .preparingDownload, .downloading: return true
      default: return false
      }
    }

    public var isLoading: Bool { self == .checkingFiles || self == .loading }
  }

  @Published public private(set) var state: State = .notDownloaded
  @Published public private(set) var isInUse = false

  private init() {
    refresh()
  }

  // Sync disk state without downgrading an active download/load/loaded state.
  public func refresh() {
    onMain {
      switch self.state {
      case .preparingDownload, .downloading, .checkingFiles, .loading, .loaded:
        return
      case .notDownloaded, .notLoaded:
        self.state =
          ModelDownloader.modelsPresent(precision: DictationSettings.encoderPrecision)
          ? .notLoaded : .notDownloaded
      }
    }
  }

  func set(_ newState: State) {
    onMain { self.state = newState }
  }

  func setInUse(_ inUse: Bool) {
    onMain { self.isInUse = inUse }
  }

  private func onMain(_ work: @escaping () -> Void) {
    if Thread.isMainThread {
      work()
    } else {
      DispatchQueue.main.async(execute: work)
    }
  }
}
