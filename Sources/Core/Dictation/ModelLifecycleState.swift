/// Installed files and loaded model memory have independent lifetimes.
public enum ModelFileAvailability: Equatable, Sendable {
  case missing, incomplete, ready
}

public enum ModelLifecycleState: Equatable, Sendable {
  case notDownloaded
  case preparingDownload
  case downloading(Int)
  case verifyingDownload
  case notLoaded
  case checkingFiles
  case loading
  case loaded
  case deleting

  public var isDownloading: Bool {
    switch self {
    case .preparingDownload, .downloading, .verifyingDownload: return true
    default: return false
    }
  }

  public var isLoading: Bool { self == .checkingFiles || self == .loading }

  public var isBusy: Bool { isDownloading || isLoading || self == .deleting }
}

extension ModelDownloadPhase {
  var lifecycleState: ModelLifecycleState {
    switch self {
    case .checkingFiles: return .checkingFiles
    case .preparingDownload: return .preparingDownload
    case .downloading(let percent, _): return .downloading(min(99, max(0, percent)))
    case .verifyingDownload: return .verifyingDownload
    }
  }
}
