import Accelerate
@preconcurrency import CoreML
import CoreVideo
import Foundation

/// Cohere Transcribe 2 Nano, pinned q8 encoder v3 and external-cache decoder v4.
/// Prompt, masking and cache conventions adapted from FluidAudio 0.18.7 (Apache-2.0).
struct CohereNanoRecognizer: TimedSpeechRecognizer {
  private let snapshot: ParakeetModelCache.LoadSnapshot
  private let encoder: MLModel
  private let decoder: MLModel
  private let alignment: CohereWordAlignment
  private let vocabulary: [String]
  private var prompt = Self.prompt(for: .verbatim)

  init(snapshot: ParakeetModelCache.LoadSnapshot) async throws {
    self.snapshot = snapshot
    vocabulary = try snapshot.speechVocabulary("vocab.json", size: 16_384)
    encoder = try await snapshot.speechNetwork("cohere_encoder_v3.mlmodelc")
    decoder = try await snapshot.speechNetwork("cohere_decoder_cache_external_v4.mlmodelc")
    alignment = try await CohereWordAlignment(snapshot: snapshot)
  }

  func configured(for selection: SpeechSelection) -> Self {
    var session = self
    session.prompt = Self.prompt(for: selection.cohereMode)
    return session
  }

  func recognize(_ samples: [Float], timed: Bool) async throws -> SpeechRecognitionResult {
    try Task.checkCancellation()
    let frames = samples.count / ParakeetConstants.melHopSize
    guard frames > 0 else { return SpeechRecognitionResult(text: "", words: []) }
    guard frames <= 3500 else { throw DictationError.invalidAudio("Cohere input exceeds 35 seconds.") }
    let features = try SpeechLogMel.cohere(samples)
    let mel = try MLMultiArray.speechZeros([1, 128, 3500])
    mel.withUnsafeMutableBufferPointer(ofType: Float.self) { target, _ in
      for band in 0..<SpeechLogMel.bands {
        for t in 0..<frames { target[band * 3500 + t] = features[band * frames + t] }
      }
    }
    let length = try MLMultiArray.speechInteger(frames)
    let input = try MLDictionaryFeatureProvider(dictionary: ["input_features": mel, "feature_length": length])
    let encoded = try await encoder.prediction(from: input)
    let hidden = try encoded.speechOutput("hidden_states")
    // Bound a looping preview on faint sound. A capped window gets the full
    // cache and repetition controls on retry, reusing the acoustic evidence.
    let budget = 24 + samples.count / (ParakeetConstants.sampleRate / 16)
    let valid = (frames + 7) / 8
    let ids = try decode(hidden, valid: valid, budget: budget, retry: false)
      ?? decode(hidden, valid: valid, budget: 256, retry: true)
    guard let ids else { throw RecognitionOutputLimit(model: .cohereNano) }
    try Task.checkCancellation()
    let text = transcript(ids)
    guard timed, !text.isEmpty else { return SpeechRecognitionResult(text: text, words: []) }
    let words = try alignment.words(for: text, encoded: encoded, mel: mel, length: length, samples: samples)
    try Task.checkCancellation()
    return SpeechRecognitionResult(text: text, words: words)
  }

  private func transcript(_ ids: [Int]) -> String {
    // SentencePiece byte fallbacks can span several tokens in one character.
    var bytes: [UInt8] = []
    for id in ids where id > 4 {
      let piece = vocabulary[id]
      if piece.hasPrefix("<|") { continue }
      if piece.utf8.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">"),
        let byte = UInt8(piece.dropFirst(3).dropLast(), radix: 16)
      {
        bytes.append(byte)
      } else {
        bytes.append(contentsOf: piece.utf8)
      }
    }
    return String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "▁", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // Word boundary, context, transcript, punctuation, style, auto language.
  static func prompt(for mode: CohereTranscriptMode) -> [Int] {
    [13764, 7, 4, 5, mode == .clean ? 222 : 221, 21]
  }

  private static let cacheKeys = (0..<4).flatMap { ["k_cache_\($0)", "v_cache_\($0)"] }

  private func decode(_ hidden: MLMultiArray, valid: Int, budget: Int, retry: Bool) throws -> [Int]? {
    let token = try MLMultiArray.speechInteger(prompt[0], shape: [1, 1])
    let position = try MLMultiArray.speechInteger(0, shape: [1, 1])
    let crossMask = try MLMultiArray.speechZeros([1, 1, 1, 438], type: .float16)
    let mask = try MLMultiArray.speechZeros([1, 1, 1, 256], type: .float16)
    for i in valid..<438 { crossMask[i] = -10_000 }
    for i in 0..<256 { mask[i] = -10_000 }
    var inputs = [
      "encoder_hidden_states": hidden, "input_id": token, "position_id": position,
      "attention_mask": mask, "cross_attention_mask": crossMask,
    ]
    // The encoder is shared. These buffers belong only to this request.
    // Alternate read and write banks so a prediction never overwrites its inputs.
    let initial = try CacheBank(clear: true)
    let outputs = try [CacheBank(clear: false).options, initial.options]
    for (key, tensor) in initial.inputs { inputs[key] = tensor }
    var history: [Int] = []
    var current = prompt[0]
    for step in 0..<min(256, budget + prompt.count - 1) {
      try Task.checkCancellation()
      token[0] = NSNumber(value: current)
      position[0] = NSNumber(value: step)
      mask[step] = 0
      let next = try autoreleasepool { () throws -> Int in
        let input = try MLDictionaryFeatureProvider(dictionary: inputs)
        let result = try decoder.prediction(from: input, options: outputs[step % 2])
        // Core ML can choose its own backing. Always take the returned tensors.
        for key in Self.cacheKeys { inputs[key] = try result.speechOutput(key + "_out") }
        if step + 1 < prompt.count { return prompt[step + 1] }
        let logits = try result.speechOutput("logits")
        return try logits.speechToken(count: vocabulary.count, model: .cohereNano) { scores in
          if !retry { return Int(vDSP.indexOfMaximum(scores).0) }
          return Self.retryToken(scores, history: history)
        }
      }
      history.append(current)
      if next == 3 { return Array(history.dropFirst(prompt.count)) }
      current = next
    }
    return nil
  }

  private struct CacheBank {
    let inputs: [String: MLMultiArray]
    let options = MLPredictionOptions()

    init(clear: Bool) throws {
      let shape: [NSNumber] = [1, 4, 256, 128]
      var arrays: [String: MLMultiArray] = [:]
      var backings: [String: MLMultiArray] = [:]
      for key in cacheKeys {
        if let buffer = Self.surface(clear: clear) {
          let tensor = MLMultiArray(pixelBuffer: buffer, shape: shape)
          arrays[key] = tensor
          backings[key + "_out"] = tensor
        } else if clear {
          // Core ML can allocate subsequent outputs without a backing.
          arrays[key] = try .speechZeros(shape, type: .float16)
        }
      }
      inputs = arrays
      options.outputBackings = backings
    }

    private static func surface(clear: Bool) -> CVPixelBuffer? {
      let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary
      var buffer: CVPixelBuffer?
      let status = CVPixelBufferCreate(nil, 128, 4 * 256, kCVPixelFormatType_OneComponent16Half, attributes, &buffer)
      guard status == kCVReturnSuccess, let buffer else { return nil }
      // Zero the first inputs before wrapping them. A locked pixel buffer
      // cannot serve as an output backing on the next decoder step.
      if clear {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        memset(base, 0, CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
      }
      return buffer
    }
  }

  private static func retryToken(_ scores: UnsafeBufferPointer<Float>, history: [Int]) -> Int {
    var adjusted = Array(scores)
    for id in Set(history) {
      adjusted[id] = adjusted[id] < 0 ? adjusted[id] * 1.1 : adjusted[id] / 1.1
    }
    if history.count >= 3 {
      let tail = history.suffix(2)
      for start in 0..<(history.count - 2) where history[start..<(start + 2)] == tail {
        adjusted[history[start + 2]] = -.infinity
      }
    }
    return Int(vDSP.indexOfMaximum(adjusted).0)
  }
}
