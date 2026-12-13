import Foundation
@preconcurrency import CoreML

/// The four networks in Fluid Inference's Community-1 conversion share one cache entry.
/// Only the networks are reused across meetings. Voice identities belong to a single session.
final class CommunitySpeakerModels {
  private static let windowSeconds = 10
  static let samples = windowSeconds * ParakeetConstants.sampleRate
  static let frames = 589
  static func frameCount(seconds: Double) -> Int {
    Int((seconds * Double(frames) / Double(windowSeconds)).rounded())
  }

  private static let minimumSpeech = frameCount(seconds: 0.1)
  private static let maximumPause = frameCount(seconds: 0.8)
  private let segmentation: MLModel
  private let filterBank: MLModel
  private let embedding: MLModel
  private let projection: MLModel
  let variance: [Float]

  private struct Parameters: Decodable {
    struct Tensor: Decodable { let data_base64: Data }
    struct Tensors: Decodable { let psi: Tensor }
    let tensors: Tensors
  }

  init(directory: URL, configuration: MLModelConfiguration) async throws {
    func load(_ name: String) async throws -> MLModel {
      try Task.checkCancellation()
      return try await MLModel.load(contentsOf: directory.appendingPathComponent(name + ".mlmodelc"),
        configuration: configuration)
    }
    let data = try Data(contentsOf: directory.appendingPathComponent("plda-parameters.json"))
    let bytes = try JSONDecoder().decode(Parameters.self, from: data).tensors.psi.data_base64
    var psi = [Float](repeating: 0, count: 128)
    guard bytes.count == psi.count * MemoryLayout<Float>.size else { throw Self.incompatible }
    _ = psi.withUnsafeMutableBytes { bytes.copyBytes(to: $0) }
    guard psi.allSatisfy({ $0.isFinite && $0 > 0 }) else { throw Self.incompatible }
    variance = psi
    segmentation = try await load("Segmentation")
    filterBank = try await load("FBank")
    embedding = try await load("Embedding")
    projection = try await load("PldaRho")
    try Task.checkCancellation()
  }

  struct Window {
    /// Each bit is one of three local voices. Slot numbers can change in the next window.
    let activity: [UInt8]
    let voices: [Voice]
  }

  struct Voice {
    let mask: UInt8
    let frames: [Int]
    let vector: [Float]
    let rho: [Float]
  }

  func analyze(_ samples: [Float]) throws -> Window {
    try Task.checkCancellation()
    guard samples.count <= Self.samples else { throw Self.incompatible }
    let valid = (samples.count * Self.frames + Self.samples - 1) / Self.samples
    guard samples.contains(where: { $0 != 0 }) else {
      return Window(activity: Array(repeating: 0, count: valid), voices: [])
    }
    let audio = try MLMultiArray.speechZeros([1, 1, NSNumber(value: Self.samples)])
    audio.withUnsafeMutableBytes { storage, _ in samples.withUnsafeBytes { storage.copyMemory(from: $0) } }
    let activity = try segment(audio, frames: valid)
    let stretches = Self.soloSpeech(in: activity)
    guard !stretches.isEmpty else { return Window(activity: activity, voices: []) }
    let bank = try Self.predict(filterBank, ["audio": audio], output: "fbank_features", shape: [1, 1, 80, 998])
    Self.centerFeatures(bank, samples: samples)
    let voices = try stretches.compactMap { frames in
      try identify(mask: activity[frames[0]], frames: frames, bank: bank)
    }
    return Window(activity: activity, voices: voices)
  }

  private func segment(_ audio: MLMultiArray, frames valid: Int) throws -> [UInt8] {
    let logits = try Self.predict(segmentation, ["audio": audio], output: "log_probs", shape: [1, Self.frames, 7])
    // Community-1 powerset order: silence, A, B, C, AB, AC, BC.
    let masks: [UInt8] = [0, 1, 2, 4, 3, 5, 6]
    let stride = logits.strides[1].intValue
    return logits.withUnsafeBufferPointer(ofType: Float.self) { values in
      (0..<valid).map { frame in
        let base = frame * stride
        var best = 0
        for index in 1..<7 where values[base + index] > values[base + best] { best = index }
        return masks[best]
      }
    }
  }

  // The same local slot can represent different people across a pause.
  // Extract each stretch separately, excluding frames with overlapping voices.
  private static func soloSpeech(in activity: [UInt8]) -> [[Int]] {
    var stretches: [[Int]] = []
    for mask: UInt8 in [1, 2, 4] {
      var frames: [Int] = []
      for i in activity.indices where activity[i] == mask {
        if let last = frames.last, i - last > maximumPause {
          if frames.count >= minimumSpeech { stretches.append(frames) }
          frames = []
        }
        frames.append(i)
      }
      if frames.count >= minimumSpeech { stretches.append(frames) }
    }
    return stretches.sorted(by: { $0[0] < $1[0] })
  }

  private func identify(mask: UInt8, frames: [Int], bank: MLMultiArray) throws -> Voice? {
    try Task.checkCancellation()
    let weights = try MLMultiArray.speechZeros([1, NSNumber(value: Self.frames)])
    weights.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
      for i in frames { buffer[i] = 1 }
    }
    let encoded = try Self.predict(embedding, ["fbank_features": bank, "weights": weights],
      output: "embedding", shape: [1, 256])
    let vector = encoded.withUnsafeBufferPointer(ofType: Float.self) { Array($0.prefix(256)) }
    let length = sqrt(vector.reduce(Float(0)) { $0 + $1 * $1 })
    guard length.isFinite, length > 0 else { return nil }
    let projected = try Self.predict(projection, ["embeddings": encoded], output: "rho", shape: [1, 128])
    let rho = projected.withUnsafeBufferPointer(ofType: Float.self) { Array($0.prefix(128)) }
    guard rho.allSatisfy(\.isFinite) else { return nil }
    return Voice(mask: mask, frames: frames, vector: vector.map { $0 / length }, rho: rho)
  }

  private static var incompatible: DictationError { .modelIntegrityFailed("pyannote Community-1") }

  private static func predict(
    _ model: MLModel, _ inputs: [String: MLMultiArray], output: String, shape: [Int]
  ) throws -> MLMultiArray {
    let provider = try MLDictionaryFeatureProvider(dictionary: inputs)
    let value = try model.prediction(from: provider).speechOutput(output)
    guard value.dataType == .float32, value.shape.map(\.intValue) == shape, value.strides.last == 1
    else { throw incompatible }
    return value
  }

  // Adapted from FluidAudio's SilenceAwareFbank (Apache-2.0, a4a2679591e9c9c2fa73c417f60c5cdc1930bdfb).
  // https://github.com/FluidInference/FluidAudio
  // The graph subtracts a per-band mean over ten seconds. Remove the bias
  // from zero padding and muted playback when only part of the window has signal.
  private static func centerFeatures(_ bank: MLMultiArray, samples: [Float]) {
    var signal: [Int] = []
    var lastSignal = -1
    for frame in 0..<998 {
      let start = frame * 160
      let end = min(start + 400, samples.count)
      guard start < end else { break }
      if lastSignal < start, let nonzero = samples[start..<end].lastIndex(where: { $0 != 0 }) {
        lastSignal = nonzero
      }
      if lastSignal >= start { signal.append(frame) }
    }
    guard !signal.isEmpty, signal.count < 998 else { return }
    bank.withUnsafeMutableBufferPointer(ofType: Float.self) { values, strides in
      for band in 0..<80 {
        let base = band * strides[2]
        let mean = signal.reduce(Float(0)) { $0 + values[base + $1] } / Float(signal.count)
        for t in 0..<998 { values[base + t] -= mean }
      }
    }
  }
}
