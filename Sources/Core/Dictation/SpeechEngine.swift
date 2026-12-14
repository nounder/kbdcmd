import Foundation

/// The two Parakeet variants share a tokenizer and TDT decoder. The other
/// recognizers supply their own timings without a second ASR pass.
enum SpeechEngine: Sendable {
  case parakeet(ParakeetModels)
  case timed(any TimedSpeechRecognizer)

  var parakeet: ParakeetModels? {
    guard case .parakeet(let models) = self else { return nil }
    return models
  }

  static func load(
    _ selection: SpeechSelection, policy: ModelHardwareBenchmark.Policy = .standard,
    onVerified: @Sendable () -> Void = {}
  ) async throws -> Self {
    try Task.checkCancellation()
    if let reason = selection.model.unavailableReason { throw DictationError.processingFailed(reason) }
    switch selection.model {
    case .apple:
      return .timed(try await AppleSpeechRecognizer.load(language: selection.appleLanguage))
    case .cohereNano:
      return .timed(try await CohereNanoRecognizer(snapshot: verifiedSnapshot(selection, onVerified)))
    case .parakeetV3, .parakeetUltra:
      let snapshot = try verifiedSnapshot(selection, onVerified)
      return .parakeet(try ParakeetModels.load(snapshot: snapshot, precision: selection.precision, policy: policy))
    }
  }

  private static func verifiedSnapshot(
    _ selection: SpeechSelection, _ onVerified: @Sendable () -> Void
  ) throws -> ParakeetModelCache.LoadSnapshot {
    guard let package = selection.package, ModelDownloader.modelsPresent(selection) else {
      throw DictationError.modelsMissing("Download \(selection.model.displayName) in Settings first.")
    }
    let snapshot: ParakeetModelCache.LoadSnapshot
    do {
      snapshot = try package.verifiedSnapshot(from: package.directory)
    } catch DictationError.modelIntegrityFailed(let detail) {
      ModelDownloader.discardCompletionMarker(for: package)
      throw DictationError.modelIntegrityFailed(detail)
    }
    try Task.checkCancellation()
    onVerified()
    return snapshot
  }
}
