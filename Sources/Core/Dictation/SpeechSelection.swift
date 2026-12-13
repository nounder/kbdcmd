import Foundation

public enum SpeechModel: String, CaseIterable, Identifiable, Codable, Sendable {
  case parakeetV3 = "parakeet-tdt-0.6b-v3"
  case parakeetUltra = "parakeet-ultra"
  case cohereNano = "cohere-transcribe-2-nano"
  case apple = "apple-speech-analyzer"

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .parakeetV3: return "Parakeet TDT v3"
    case .parakeetUltra: return "Parakeet Ultra"
    case .cohereNano: return "Cohere Transcribe 2 Nano"
    case .apple: return "Apple Speech Analyzer"
    }
  }

  public var isParakeet: Bool { self == .parakeetV3 || self == .parakeetUltra }

  public var unavailableReason: String? {
    if self == .apple && !AppleSpeechLanguages.isAvailable {
      return "Apple Speech Analyzer requires macOS 26 or later on a supported Mac."
    }
    return nil
  }
}

public enum SpeechUse: String, Sendable {
  case dictation
  case liveTranscribe

  public var modelKey: String { "\(rawValue).speechModel" }
  public var languageKey: String { "\(rawValue).appleSpeechLanguage" }

  public func selection(in defaults: UserDefaults = .standard) -> SpeechSelection {
    SpeechSelection(
      model: SpeechModel(rawValue: defaults.string(forKey: modelKey) ?? "") ?? .parakeetV3,
      precision: ParakeetEncoderPrecision(rawValue: defaults.string(forKey: DictationSettings.encoderPrecisionKey) ?? "") ?? .int8,
      appleLanguage: defaults.string(forKey: languageKey) ?? "")
  }
}

/// Capture once when recording starts. A pause, a preview, and the final pass
/// must use the same recognizer even if the other feature changes its settings.
public struct SpeechSelection: Hashable, Sendable {
  public let model: SpeechModel
  public let precision: ParakeetEncoderPrecision
  public let appleLanguage: String

  public init(model: SpeechModel, precision: ParakeetEncoderPrecision = .int8, appleLanguage: String = "") {
    self.model = model
    self.precision = model == .parakeetV3 ? precision : .int8
    self.appleLanguage = model == .apple ? appleLanguage : ""
  }

  /// System language installation is checked asynchronously during preparation.
  public var canPrepare: Bool {
    guard model.unavailableReason == nil else { return false }
    return model == .apple ? AppleSpeechLanguages.canPrepare(appleLanguage) : ModelDownloader.modelsPresent(self)
  }

  public var downloadSizeBytes: Int? { package?.download.byteSize }

  var package: SpeechModelPackage? {
    switch model {
    case .parakeetV3: return .parakeetV3(precision)
    case .parakeetUltra: return .ultra
    case .cohereNano: return .nano
    case .apple:
      return nil
    }
  }
}

struct SpeechModelPackage: Sendable {
  // Do not reconstruct a file manifest on the keyboard event path.
  private static let v3Int8 = v3(precision: .int8)
  private static let v3Int4 = v3(precision: .int4)

  static func parakeetV3(_ precision: ParakeetEncoderPrecision) -> Self {
    precision == .int8 ? v3Int8 : v3Int4
  }

  private static func v3(precision: ParakeetEncoderPrecision) -> Self {
    SpeechModelPackage(selection: .init(model: .parakeetV3, precision: precision), repo: ParakeetModelFiles.repo,
      revision: ParakeetModelManifest.revision, files: ParakeetModelManifest.files(for: precision))
  }

  static let ultra = SpeechModelPackage(selection: .init(model: .parakeetUltra), repo: ParakeetUltraManifest.repo,
    revision: ParakeetUltraManifest.revision, files: ParakeetUltraManifest.files)
  static let nano = SpeechModelPackage(selection: .init(model: .cohereNano), repo: CohereNanoManifest.repo,
    revision: CohereNanoManifest.revision, files: CohereNanoManifest.files, subdirectory: "q8/")

  let selection: SpeechSelection
  let required: Set<String>
  let revision: String
  let download: ModelArtifactDownload

  fileprivate init(
    selection: SpeechSelection, repo: String, revision: String, files: [ModelArtifact], subdirectory: String = ""
  ) {
    required = Set(files.compactMap { $0.path.split(separator: "/").first.map(String.init) })
    self.selection = selection
    self.revision = revision
    let baseURL = URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(subdirectory)")!
    download = ModelArtifactDownload(baseURL: baseURL, files: files, allowsCurlFallback: true)
  }

  var model: SpeechModel { selection.model }
  var precision: ParakeetEncoderPrecision { selection.precision }

  var directory: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .resolvingSymlinksInPath().appendingPathComponent("kbdcmd/models/\(model.rawValue)")
  }

  var snapshotRoot: URL {
    let root = ParakeetModelCache.snapshotRoot
    return model == .parakeetV3 ? root : root.appendingPathExtension(model.rawValue)
  }

  func verifiedSnapshot(from directory: URL) throws -> ParakeetModelCache.LoadSnapshot {
    try ParakeetModelCache.LoadSnapshot(cache: directory, files: download.files,
      key: "\(revision)-\(precision.rawValue)", root: snapshotRoot)
  }
}
