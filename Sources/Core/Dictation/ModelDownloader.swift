import Foundation

public actor ModelDownloader {
  public static let shared = ModelDownloader()
  private var operationInProgress = false

  private static let modelDirectory = FileManager.default
    .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .resolvingSymlinksInPath()
    .appendingPathComponent("kbdcmd/models/parakeet-tdt-0.6b-v3")

  private static let baseURL = URL(string:
    "https://huggingface.co/\(ParakeetModelFiles.repo)/resolve/\(ParakeetModelManifest.revision)/")!

  public static func modelsDirectory() -> URL { modelDirectory }

  public static var hasDownloadedFiles: Bool {
    hasDownloadedFiles(in: modelsDirectory())
  }

  private static func hasDownloadedFiles(in directory: URL) -> Bool {
    (try? ParakeetModelCache.requireDirectory(directory)) != nil
  }

  static func fileAvailability(
    precision: ParakeetEncoderPrecision, in directory: URL = modelsDirectory()
  ) async -> ModelFileAvailability {
    guard hasDownloadedFiles(in: directory) else { return .missing }
    return modelsPresent(precision: precision, in: directory) ? .ready : .incomplete
  }

  public static func downloadSizeBytes(precision: ParakeetEncoderPrecision) -> Int {
    artifacts(for: precision).byteSize
  }

  public static func modelsPresent(precision: ParakeetEncoderPrecision) -> Bool {
    modelsPresent(precision: precision, in: modelsDirectory())
  }

  private static func modelsPresent(precision: ParakeetEncoderPrecision, in directory: URL) -> Bool {
    // This also runs on the Fn path. Loading verifies all pinned files before use.
    guard hasCompletionMarker(for: precision, in: directory) else { return false }
    return ParakeetModelFiles.required(precision: precision).allSatisfy {
      FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
    }
  }

  static func discardCompletionMarker(for precision: ParakeetEncoderPrecision) {
    let directory = modelsDirectory()
    guard (try? ParakeetModelCache.requireDirectory(directory)) != nil else { return }
    try? FileManager.default.removeItem(at: completionMarker(for: precision, in: directory))
  }

  private static func artifacts(for precision: ParakeetEncoderPrecision) -> ModelArtifactDownload {
    ModelArtifactDownload(baseURL: baseURL, files: ParakeetModelManifest.files(for: precision))
  }

  private static func hasCompletionMarker(for precision: ParakeetEncoderPrecision, in directory: URL) -> Bool {
    let path = completionMarker(for: precision, in: directory).path
    return (try? FileManager.default.attributesOfItem(atPath: path)[.type]) as? FileAttributeType == .typeRegular
  }

  private static func completionMarker(for precision: ParakeetEncoderPrecision, in directory: URL) -> URL {
    directory.appendingPathComponent(".complete-\(precision.rawValue)")
  }

  public func download(
    precision: ParakeetEncoderPrecision = .int8,
    force: Bool = false,
    progress: @escaping @Sendable (Double, String) -> Void = { _, _ in }
  ) async throws {
    guard !operationInProgress else {
      throw DictationError.downloadFailed("another model operation is in progress")
    }
    operationInProgress = true
    defer { operationInProgress = false }
    try Task.checkCancellation()

    let directory = Self.modelsDirectory()
    let download = Self.artifacts(for: precision)
    defer { DictationModelStatus.shared.finishDownload(available: Self.modelsPresent(precision: precision)) }
    if !force, Self.modelsPresent(precision: precision) {
      DictationModelStatus.shared.setDownloadPhase(.checkingFiles)
      do {
        try ParakeetModelCache.verify(at: directory, files: download.files)
        try Task.checkCancellation()
        progress(1.0, "already downloaded")
        return
      } catch let error as ParakeetModelCache.ChangedDuringLoad {
        throw error
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        Self.discardCompletionMarker(for: precision)
      }
    }

    try await download.stage(for: directory, reuse: !force, report: { phase in
      DictationModelStatus.shared.setDownloadPhase(phase)
      switch phase {
      case .preparingDownload:
        progress(0, "Preparing download")
      case .downloading(let percent, let file):
        progress(Double(percent) / 100, file)
      case .checkingFiles, .verifyingDownload:
        break
      }
    }) { staging in
      try Self.retainOtherEncoders(excluding: precision, from: directory, in: staging)
      try Task.checkCancellation()
      try Self.writeCompletionMarker(for: precision, in: staging)
      try ParakeetModelCache.publish(staging, at: directory)
    }
    progress(1.0, "done")
  }

  public func deleteModels() async throws {
    guard !operationInProgress else {
      throw DictationError.downloadFailed("wait for the current model operation to finish")
    }
    operationInProgress = true
    defer { operationInProgress = false }
    try await ParakeetTranscriber.shared.removeDownloadedDictationModels()
  }

  // Keep the other encoder when it still verifies, even if a shared file
  // needed repair. The new stage already has a verified copy of shared data.
  private static func retainOtherEncoders(
    excluding precision: ParakeetEncoderPrecision, from cache: URL, in staging: URL
  ) throws {
    for other in ParakeetEncoderPrecision.allCases where other != precision {
      guard hasCompletionMarker(for: other, in: cache) else { continue }
      let files = ParakeetModelManifest.files(for: other).filter { $0.path.hasPrefix(other.encoderFileName + "/") }
      let copied = try files.allSatisfy { file in
        try Task.checkCancellation()
        let destination = try file.location(in: staging)
        try ParakeetModelCache.createDirectory(destination.deletingLastPathComponent())
        return ParakeetModelCache.copyVerified(file, from: cache, into: destination)
      }
      if copied {
        try writeCompletionMarker(for: other, in: staging)
      } else {
        try FileManager.default.removeItem(at: staging.appendingPathComponent(other.encoderFileName))
      }
    }
  }

  private static func writeCompletionMarker(for precision: ParakeetEncoderPrecision, in directory: URL) throws {
    try Data(ParakeetModelManifest.revision.utf8).write(
      to: completionMarker(for: precision, in: directory), options: .atomic)
  }
}
