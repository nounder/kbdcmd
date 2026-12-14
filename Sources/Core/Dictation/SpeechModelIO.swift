@preconcurrency import CoreML
import Foundation

extension ParakeetModelCache.LoadSnapshot {
  /// Only open files from the verified snapshot. The recognizer holds its
  /// lease for the lifetime of the Core ML models.
  func speechNetwork(_ name: String, units: MLComputeUnits = .cpuAndNeuralEngine) async throws -> MLModel {
    try Task.checkCancellation()
    let config = MLModelConfiguration()
    config.computeUnits = units
    let model = try await MLModel.load(contentsOf: directory.appendingPathComponent(name), configuration: config)
    try Task.checkCancellation()
    return model
  }

  func speechVocabulary(_ filename: String, size: Int) throws -> [String] {
    let data = try Data(contentsOf: directory.appendingPathComponent(filename))
    let pieces = try JSONDecoder().decode([Int: String].self, from: data)
    guard pieces.count == size else { throw DictationError.modelIntegrityFailed(filename) }
    return try (0..<size).map { index in
      guard let piece = pieces[index] else { throw DictationError.modelIntegrityFailed(filename) }
      return piece
    }
  }
}

extension MLMultiArray {
  static func speechInteger(_ value: Int, shape: [NSNumber] = [1]) throws -> MLMultiArray {
    let input = try MLMultiArray(shape: shape, dataType: .int32)
    input[0] = NSNumber(value: value)
    return input
  }

  static func speechZeros(_ shape: [NSNumber], type: MLMultiArrayDataType = .float32) throws -> MLMultiArray {
    let array = try MLMultiArray(shape: shape, dataType: type)
    array.withUnsafeMutableBytes { bytes, _ in
      if let base = bytes.baseAddress { memset(base, 0, bytes.count) }
    }
    return array
  }

  /// Decoder logits are contiguous along the vocabulary axis. Ignore any
  /// extra storage Core ML reserves past the logical end of that axis.
  func speechToken(
    count size: Int, model: SpeechModel, select: (UnsafeBufferPointer<Float>) -> Int
  ) throws -> Int {
    guard dataType == .float32, count == size, shape.last?.intValue == size, strides.last == 1 else {
      throw DictationError.modelIntegrityFailed("\(model.displayName) decoder logits")
    }
    return withUnsafeBufferPointer(ofType: Float.self) { values in
      select(UnsafeBufferPointer(rebasing: values.prefix(size)))
    }
  }
}

extension MLFeatureProvider {
  func speechOutput(_ name: String) throws -> MLMultiArray {
    guard let value = featureValue(for: name)?.multiArrayValue else {
      throw DictationError.processingFailed("Missing speech model output \(name).")
    }
    return value
  }
}
