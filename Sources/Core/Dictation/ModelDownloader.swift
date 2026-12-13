import Foundation

public actor ModelDownloader {
  public static let shared = ModelDownloader()
  private var pending: Set<SpeechModel> = []

  public static func modelsDirectory() -> URL {
    SpeechModelPackage.parakeetV3(.int8).directory
  }

  public static var hasDownloadedFiles: Bool {
    (try? ParakeetModelCache.requireDirectory(modelsDirectory())) != nil
  }

  static func fileAvailability(
    precision: ParakeetEncoderPrecision, model: SpeechModel = .parakeetV3, in directory: URL? = nil
  ) async -> ModelFileAvailability {
    guard let package = SpeechSelection(model: model, precision: precision).package else { return .missing }
    let location = directory ?? package.directory
    guard (try? ParakeetModelCache.requireDirectory(location)) != nil else { return .missing }
    return modelsPresent(package, in: location) ? .ready : .incomplete
  }

  public static func downloadSizeBytes(precision: ParakeetEncoderPrecision) -> Int {
    SpeechModelPackage.parakeetV3(precision).download.byteSize
  }

  public static func modelsPresent(precision: ParakeetEncoderPrecision) -> Bool {
    modelsPresent(SpeechSelection(model: .parakeetV3, precision: precision))
  }

  public static func modelsPresent(_ selection: SpeechSelection) -> Bool {
    guard let package = selection.package else { return false }
    return modelsPresent(package, in: package.directory)
  }

  private static func modelsPresent(_ package: SpeechModelPackage, in directory: URL) -> Bool {
    // This also runs on the Fn path. Loading verifies all pinned files before use.
    guard hasCompletionMarker(for: package, in: directory) else { return false }
    return package.required.allSatisfy {
      FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
    }
  }

  static func discardCompletionMarker(for package: SpeechModelPackage) {
    guard (try? ParakeetModelCache.requireDirectory(package.directory)) != nil else { return }
    try? FileManager.default.removeItem(at: completionMarker(for: package.precision, in: package.directory))
  }

  private static func hasCompletionMarker(for package: SpeechModelPackage, in directory: URL) -> Bool {
    let marker = completionMarker(for: package.precision, in: directory)
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: marker.path),
      attributes[.type] as? FileAttributeType == .typeRegular,
      attributes[.size] as? Int == package.revision.utf8.count else { return false }
    return (try? Data(contentsOf: marker)) == Data(package.revision.utf8)
  }

  private static func completionMarker(for precision: ParakeetEncoderPrecision, in directory: URL) -> URL {
    directory.appendingPathComponent(".complete-\(precision.rawValue)")
  }

  public func download(
    precision: ParakeetEncoderPrecision = .int8,
    force: Bool = false,
    progress: @escaping @Sendable (Double, String) -> Void = { _, _ in }
  ) async throws {
    try await download(SpeechSelection(model: .parakeetV3, precision: precision), force: force, progress: progress)
  }

  public func download(
    _ selection: SpeechSelection, force: Bool = false,
    progress: @escaping @Sendable (Double, String) -> Void = { _, _ in }
  ) async throws {
    guard let package = selection.package else {
      throw DictationError.downloadFailed("Apple speech languages are managed by macOS.")
    }
    if let reason = selection.model.unavailableReason { throw DictationError.downloadFailed(reason) }
    guard pending.insert(package.model).inserted else {
      throw DictationError.downloadFailed("another model operation is in progress")
    }
    defer { pending.remove(package.model) }
    try Task.checkCancellation()

    let directory = package.directory
    let download = package.download
    let status = DictationModelStatus.forModel(selection.model)
    defer { status.finishDownload(available: Self.modelsPresent(selection)) }
    if !force, Self.modelsPresent(selection) {
      status.setDownloadPhase(.checkingFiles)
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
        Self.discardCompletionMarker(for: package)
      }
    }

    try await download.stage(for: directory, reuse: !force, report: { phase in
      status.setDownloadPhase(phase)
      switch phase {
      case .preparingDownload:
        progress(0, "Preparing download")
      case .downloading(let percent, let file):
        progress(Double(percent) / 100, file)
      case .checkingFiles, .verifyingDownload:
        break
      }
    }) { staging in
      if selection.model == .parakeetV3 {
        try Self.retainOtherEncoders(excluding: package.precision, from: directory, in: staging)
      }
      try Task.checkCancellation()
      try Self.writeCompletionMarker(for: package.precision, in: staging, revision: package.revision)
      try ParakeetModelCache.publish(staging, at: directory)
    }
    progress(1.0, "done")
  }

  public func deleteModels(_ selection: SpeechSelection = .init(model: .parakeetV3)) async throws {
    guard let package = selection.package else {
      throw DictationError.processingFailed("Apple speech languages are managed by macOS.")
    }
    guard pending.insert(selection.model).inserted else {
      throw DictationError.downloadFailed("wait for the current model operation to finish")
    }
    defer { pending.remove(selection.model) }
    try await ParakeetTranscriber.shared.removeDownloadedDictationModels(package)
  }

  // Keep the other encoder when it still verifies, even if a shared file
  // needed repair. The new stage already has a verified copy of shared data.
  private static func retainOtherEncoders(
    excluding precision: ParakeetEncoderPrecision, from cache: URL, in staging: URL
  ) throws {
    for other in ParakeetEncoderPrecision.allCases where other != precision {
      guard hasCompletionMarker(for: .parakeetV3(other), in: cache) else { continue }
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

  private static func writeCompletionMarker(
    for precision: ParakeetEncoderPrecision, in directory: URL, revision: String = ParakeetModelManifest.revision
  ) throws {
    try Data(revision.utf8).write(
      to: completionMarker(for: precision, in: directory), options: .atomic)
  }
}
