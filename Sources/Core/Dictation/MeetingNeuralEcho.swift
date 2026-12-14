import Accelerate
@preconcurrency import CoreML
import Foundation

final class MeetingNeuralEcho {
  private static let hop = 256
  private static let samplesPerCall = 4_096
  // The v1.3 export attends to 64 past 16 ms render frames.
  private static let delayLimit = 64 * hop
  private static let delayTolerance = 3 * ParakeetConstants.sampleRate / 1_000
  private static let renderFloor: Float = 0.000_000_32 // Approximately −65 dBFS RMS.
  private static let audibleReferencePower: Float = 0.000_01 // −50 dBFS RMS.
  private static let nearSilentPower: Float = 0.000_000_063 // −72 dBFS RMS.

  private struct State {
    let input: String
    let output: String
    let shape: [NSNumber]
  }

  private let model: MLModel
  private let states: [State]

  init(model: MLModel) throws {
    let inputs = model.modelDescription.inputDescriptionsByName
    let outputs = model.modelDescription.outputDescriptionsByName
    let audioShape = [NSNumber(value: 1), NSNumber(value: Self.samplesPerCall)]
    guard let mic = inputs["mic"]?.multiArrayConstraint, let render = inputs["ref"]?.multiArrayConstraint,
      let enhanced = outputs["enhanced"]?.multiArrayConstraint,
      [mic, render, enhanced].allSatisfy({ $0.shape == audioShape && $0.dataType == .float32 })
    else { throw DictationError.modelIntegrityFailed("neural echo audio tensors") }

    let stateInputs = inputs.keys.filter { $0.hasPrefix("in_") }.sorted()
    guard stateInputs.count == 33, inputs.count == 35, outputs.count == 34 else {
      throw DictationError.modelIntegrityFailed("neural echo state tensors")
    }
    self.states = try stateInputs.map { name in
      let output = "out_" + name.dropFirst(3)
      guard let inputTensor = inputs[name]?.multiArrayConstraint,
        let outputTensor = outputs[output]?.multiArrayConstraint,
        inputTensor.dataType == .float32, outputTensor.dataType == .float32,
        inputTensor.shape == outputTensor.shape
      else { throw DictationError.modelIntegrityFailed("neural echo state \(name)") }
      return State(input: name, output: output, shape: inputTensor.shape)
    }
    self.model = model
  }

  func clean(_ audio: MeetingAudioWindow, preferredDelaySamples: Int?) throws -> [Float]? {
    guard let microphone = audio.tracks[.microphone], let playback = audio.tracks[.call],
      audio.frameCount > 0, audio.frameCount <= ParakeetConstants.maxModelSamples,
      microphone.count == audio.frameCount, playback.count == audio.frameCount,
      microphone.allSatisfy(\.isFinite), playback.allSatisfy(\.isFinite),
      microphone.contains(where: { abs($0) > 0.000_01 }),
      preferredDelaySamples.map(Self.supportsDelay) ?? true
    else { return nil }

    // A snapshot can include samples already processed for an earlier preview.
    // Rebuild state from raw, committed history rather than advancing it twice.
    let historyCount = min(audio.playbackHistory.count, audio.microphoneHistory.count,
      MeetingEchoSuppressor.historyLength) / Self.hop * Self.hop
    let renderHistory = Array(audio.playbackHistory.suffix(historyCount))
    let microphoneHistory = audio.microphoneHistory.suffix(historyCount)
    guard renderHistory.allSatisfy(\.isFinite), microphoneHistory.allSatisfy(\.isFinite) else { return nil }
    let render = renderHistory + playback
    let activity = Self.renderActivity(render)
    guard activity.dropFirst(historyCount / Self.hop).contains(true) else { return nil }

    try Task.checkCancellation()
    let matches = MeetingEchoSuppressor.diagnosticMatches(microphone, playback: playback, history: renderHistory)
    let outsideModel = matches.filter { !Self.supportsDelay($0.delay) }
    guard !outsideModel.contains(where: { Self.agrees($0, with: outsideModel) }) else { return nil }
    // Weak acoustic correlation can occur with loudspeaker distortion. The
    // selected app's aligned playback remains a usable model reference.
    let input = Array(microphoneHistory) + microphone
    var cleaned = try enhance(microphone: input, render: render)

    // Keep near-silent neural residuals out of ASR only when playback is
    // audible and the model has already attenuated the mic by over 30 dB.
    // Apply this before restoring mic audio outside plausible echo intervals.
    for start in stride(from: historyCount, to: input.count, by: ParakeetConstants.sampleRate) {
      let end = min(start + ParakeetConstants.sampleRate, input.count)
      let range = start..<end
      let alignedRender = render[max(0, start - Self.delayLimit)..<end]
      let residual = vDSP.sumOfSquares(cleaned[range])
      if residual < Self.nearSilentPower * Float(range.count),
        residual * 1_000 < vDSP.sumOfSquares(input[range]),
        vDSP.sumOfSquares(alignedRender) >= Self.audibleReferencePower * Float(alignedRender.count)
      {
        cleaned.replaceSubrange(range, with: repeatElement(0, count: range.count))
      }
    }

    for block in (historyCount / Self.hop)..<activity.count {
      let start = block * Self.hop
      let range = start..<min(start + Self.hop, input.count)
      if !activity[block] {
        cleaned.replaceSubrange(range, with: input[range])
        continue
      }
      let fadeIn = block > 0 && !activity[block - 1]
      let fadeOut = block + 1 < activity.count && !activity[block + 1]
      if fadeIn || fadeOut {
        for index in range {
          let fromStart = Float(index - range.lowerBound) / Float(Self.hop)
          let mix = min(fadeIn ? fromStart : 1, fadeOut ? 1 - fromStart : 1)
          cleaned[index] = input[index] + (cleaned[index] - input[index]) * mix
        }
      }
    }
    return Array(cleaned.dropFirst(historyCount))
  }

  private static func supportsDelay(_ samples: Int) -> Bool {
    (0..<delayLimit).contains(samples)
  }

  private static func agrees(
    _ candidate: MeetingEchoSuppressor.DiagnosticMatch, with matches: [MeetingEchoSuppressor.DiagnosticMatch]
  ) -> Bool {
    matches.count { abs($0.delay - candidate.delay) <= delayTolerance && $0.gain.sign == candidate.gain.sign } >= 3
  }

  private static func renderActivity(_ render: [Float]) -> [Bool] {
    var lastAudible: Int?
    return stride(from: 0, to: render.count, by: hop).map { start in
      let block = render[start..<min(start + hop, render.count)]
      if vDSP.sumOfSquares(block) >= renderFloor * Float(block.count) { lastAudible = start }
      return lastAudible.map { start - $0 <= delayLimit + hop } ?? false
    }
  }

  private func enhance(microphone: [Float], render: [Float]) throws -> [Float] {
    let shape = [NSNumber(value: 1), NSNumber(value: Self.samplesPerCall)]
    let micInput = try MLMultiArray(shape: shape, dataType: .float32)
    let renderInput = try MLMultiArray(shape: shape, dataType: .float32)
    var features: [String: MLFeatureValue] = [
      "mic": MLFeatureValue(multiArray: micInput), "ref": MLFeatureValue(multiArray: renderInput),
    ]
    for state in states {
      let array = try MLMultiArray(shape: state.shape, dataType: .float32)
      _ = array.withUnsafeMutableBytes { bytes, _ in
        bytes.initializeMemory(as: UInt8.self, repeating: 0)
      }
      features[state.input] = MLFeatureValue(multiArray: array)
    }

    var output: [Float] = []
    output.reserveCapacity(microphone.count + Self.samplesPerCall)
    // Flush one extra hop and discard the model's leading 16 ms output so
    // every output sample stays on the microphone's exact timeline.
    for start in stride(from: 0, to: microphone.count + Self.hop, by: Self.samplesPerCall) {
      try Task.checkCancellation()
      Self.fill(micInput, with: microphone, startingAt: start)
      Self.fill(renderInput, with: render, startingAt: start)
      let prediction = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: features))
      for state in states {
        guard let value = prediction.featureValue(for: state.output), let array = value.multiArrayValue,
          array.dataType == .float32, array.shape == state.shape
        else { throw DictationError.processingFailed("neural echo state \(state.output)") }
        features[state.input] = value
      }
      guard let enhanced = prediction.featureValue(for: "enhanced")?.multiArrayValue,
        enhanced.dataType == .float32, enhanced.count == Self.samplesPerCall,
        enhanced.strides.last?.intValue == 1
      else { throw DictationError.processingFailed("neural echo output") }
      enhanced.withUnsafeBufferPointer(ofType: Float.self) {
        output.append(contentsOf: $0.prefix(Self.samplesPerCall))
      }
    }
    let aligned = output.dropFirst(Self.hop).prefix(microphone.count)
    guard aligned.count == microphone.count, aligned.allSatisfy(\.isFinite) else {
      throw DictationError.processingFailed("invalid neural echo samples")
    }
    return Array(aligned)
  }

  private static func fill(_ destination: MLMultiArray, with samples: [Float], startingAt start: Int) {
    destination.withUnsafeMutableBufferPointer(ofType: Float.self) { target, _ in
      let count = max(0, min(target.count, samples.count - start))
      for index in 0..<count { target[index] = samples[start + index] }
      for index in count..<target.count { target[index] = 0 }
    }
  }
}
