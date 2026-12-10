import Accelerate
import CoreML
import Foundation

// Adapted for the LS-EEND AMI 500 ms model from FluidAudio's LS-EEND and
// AudioMelSpectrogram code (Apache-2.0, revision 21da845be254c736aa7f02e68e0b5e129f8deb6f).
// https://github.com/FluidInference/FluidAudio
final class MeetingSpeakerDiarizer {
  private enum DiarizationError: Error {
    case incompatibleModel
    case invalidTimeline
    case cannotPrepareFeatures
  }

  private static let inputRate = 16_000
  private static let maximumInputGap = 30 * inputRate
  private static let speakerCount = 4
  private static let outputFramesPerChunk = 5
  private static let outputLookahead = 9
  private static let melBins = 23
  private static let melFramesPerChunk = 55
  private static let melFrameAdvance = 50
  private static let stateShapes: [String: [Int]] = [
    "enc_kv": [4, 1, 4, 64, 64],
    "enc_scale": [4, 1],
    "enc_conv_cache": [4, 1, 16, 256],
    "cnn_window": [1, 256, 18],
    "dec_kv": [2, 6, 4, 64, 64],
    "dec_scale": [2, 1],
  ]

  private let model: MLModel
  private let preprocessor: MeetingSpeakerFeatures
  private let features: MLMultiArray
  private let validMask: MLMultiArray
  private var state: [String: MLMultiArray]
  private var pendingMels = [Float](repeating: 0, count: 7 * melBins)
  private var warmupFrames = outputLookahead

  private var timeline = MeetingSpeakerTimeline()
  private var streamStart: Int?
  private var inputEnd: Int?
  private var finished = false

  /// The exclusive end of diarization output on the capture's sample clock.
  /// Padding used to flush the model never extends it beyond real input.
  var producedThroughSample: Int {
    guard let streamStart, let inputEnd else { return 0 }
    return min(inputEnd, MeetingAudioBuffer.advance(streamStart, by: timeline.producedThroughSample))
  }

  static func validateModel(_ model: MLModel) throws {
    let inputs = model.modelDescription.inputDescriptionsByName
    let outputs = model.modelDescription.outputDescriptionsByName
    var requiredInput = Self.stateShapes
    requiredInput["features"] = [1, Self.melFramesPerChunk, Self.melBins]
    requiredInput["valid_mask"] = [Self.outputFramesPerChunk]
    guard inputs.count == requiredInput.count,
      requiredInput.allSatisfy({ Self.matches(inputs[$0.key], shape: $0.value) }),
      Self.matches(outputs["probs"], shape: [1, Self.outputFramesPerChunk, Self.speakerCount]),
      Self.stateShapes.allSatisfy({ Self.matches(outputs[$0.key + "_new"], shape: $0.value) })
    else { throw DiarizationError.incompatibleModel }
  }

  init(model: MLModel) throws {
    self.model = model
    guard let preprocessor = MeetingSpeakerFeatures() else { throw DiarizationError.cannotPrepareFeatures }
    self.preprocessor = preprocessor
    features = try Self.zeros([1, Self.melFramesPerChunk, Self.melBins])
    validMask = try Self.zeros([Self.outputFramesPerChunk])
    state = try Self.stateShapes.mapValues(Self.zeros)
  }

  // Runs on the meeting transcriber's executor. A replayed preview can extend the
  // accepted range, but the model must see each actual playback sample only once.
  func append(_ samples: ArraySlice<Float>, at startSample: Int) throws {
    guard !samples.isEmpty else { return }
    let (end, overflow) = startSample.addingReportingOverflow(samples.count)
    guard !finished, !overflow else { throw DiarizationError.invalidTimeline }

    if let inputEnd {
      guard end > inputEnd else { return }
      if startSample > inputEnd {
        let (gap, gapOverflow) = startSample.subtractingReportingOverflow(inputEnd)
        guard !gapOverflow, gap <= Self.maximumInputGap else { throw DiarizationError.invalidTimeline }
        try pushSilence(gap)
      }
      try push(samples.dropFirst(max(0, inputEnd - startSample)))
    } else {
      streamStart = startSample
      try push(samples)
    }
    inputEnd = end
  }

  // Drain right context only on stop. A pause keeps the same model state.
  func finish() throws {
    guard !finished else { return }
    finished = true
    if inputEnd != nil {
      try pushSilence((Self.outputLookahead + Self.outputFramesPerChunk + 2) * MeetingSpeakerTimeline.frameSamples)
    }
  }

  // Bounds are half-open in the same 16 kHz timeline as append.
  func speaker(at startSample: Int, through endSample: Int) -> Int? {
    guard let streamStart, let inputEnd, startSample >= streamStart, endSample <= inputEnd else { return nil }
    let (start, startOverflow) = startSample.subtractingReportingOverflow(streamStart)
    let (end, endOverflow) = endSample.subtractingReportingOverflow(streamStart)
    guard !startOverflow, !endOverflow else { return nil }
    return timeline.speaker(in: start, through: end)
  }

  private func pushSilence(_ count: Int) throws {
    let block = [Float](repeating: 0, count: min(count, Self.inputRate))
    for offset in stride(from: 0, to: count, by: Self.inputRate) {
      try push(block.prefix(min(block.count, count - offset)))
    }
  }

  private func push(_ samples: ArraySlice<Float>) throws {
    let chunkSize = Self.melFramesPerChunk * Self.melBins
    let advance = Self.melFrameAdvance * Self.melBins
    for start in stride(from: samples.startIndex, to: samples.endIndex, by: Self.inputRate) {
      try Task.checkCancellation()
      let end = start + min(Self.inputRate, samples.endIndex - start)
      preprocessor.append(samples[start..<end], to: &pendingMels)
      var cursor = 0
      while pendingMels.count - cursor >= chunkSize {
        let warmup = min(Self.outputFramesPerChunk, warmupFrames)
        try predict(pendingMels[cursor..<(cursor + chunkSize)], ignoring: warmup)
        warmupFrames -= warmup
        cursor += advance
      }
      pendingMels.removeFirst(cursor)
    }
  }

  private func predict(_ mel: ArraySlice<Float>, ignoring warmup: Int) throws {
    try autoreleasepool {
      features.withUnsafeMutableBufferPointer(ofType: Float.self) { target, _ in
        _ = target.update(from: mel)
      }
      validMask.withUnsafeMutableBufferPointer(ofType: Float.self) { target, _ in
        for index in target.indices { target[index] = index < warmup ? 0 : 1 }
      }
      var inputs = state.mapValues { MLFeatureValue(multiArray: $0) }
      inputs["features"] = MLFeatureValue(multiArray: features)
      inputs["valid_mask"] = MLFeatureValue(multiArray: validMask)
      let prediction = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
      guard let probabilities = prediction.featureValue(for: "probs")?.multiArrayValue else {
        throw DiarizationError.incompatibleModel
      }
      var nextState: [String: MLMultiArray] = [:]
      for name in Self.stateShapes.keys {
        guard let value = prediction.featureValue(for: name + "_new")?.multiArrayValue else {
          throw DiarizationError.incompatibleModel
        }
        nextState[name] = value
      }
      state = nextState
      for frame in warmup..<Self.outputFramesPerChunk {
        let active = (0..<Self.speakerCount).filter { speaker in
          probabilities[[0, NSNumber(value: frame), NSNumber(value: speaker)]].floatValue >= 0.5
        }
        timeline.append(active: active)
      }
    }
  }

  private static func matches(_ feature: MLFeatureDescription?, shape: [Int]) -> Bool {
    guard let constraint = feature?.multiArrayConstraint else { return false }
    return constraint.dataType == .float32 && constraint.shape.map(\.intValue) == shape
  }

  private static func zeros(_ shape: [Int]) throws -> MLMultiArray {
    let array = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: .float32)
    array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
      buffer.initialize(repeating: 0)
    }
    return array
  }
}

// Track activity rather than guessing a primary speaker during overlap.
struct MeetingSpeakerTimeline {
  static let frameSamples = 1_600
  private static let maximumFrames = 600

  private enum Activity {
    case silence
    case overlap
    case speaker(Int)
  }

  private var frames: [Activity] = []
  private var firstFrame = 0

  var producedThroughSample: Int { (firstFrame + frames.count) * Self.frameSamples }

  mutating func append(active: [Int]) {
    if active.isEmpty {
      frames.append(.silence)
    } else if active.count == 1, let speaker = active.first {
      frames.append(.speaker(speaker))
    } else {
      frames.append(.overlap)
    }
    if frames.count > Self.maximumFrames {
      let excess = frames.count - Self.maximumFrames
      frames.removeFirst(excess)
      firstFrame += excess
    }
  }

  func speaker(in start: Int, through end: Int) -> Int? {
    guard start >= 0, end > start else { return nil }
    let first = start / Self.frameSamples
    let last = (end - 1) / Self.frameSamples
    guard first >= firstFrame, last - firstFrame < frames.count else { return nil }

    var speaker: Int?
    var covered = 0
    for frame in first...last {
      switch frames[frame - firstFrame] {
      case .overlap:
        return nil
      case .silence:
        continue
      case .speaker(let candidate):
        if let speaker, speaker != candidate { return nil }
        speaker = candidate
        let lower = frame == first ? start % Self.frameSamples : 0
        let upper = frame == last ? (end - 1) % Self.frameSamples + 1 : Self.frameSamples
        covered += upper - lower
      }
    }
    return Double(covered) / Double(end - start) >= 0.6 ? speaker : nil
  }
}

// The model expects 8 kHz, centered periodic-Hann power spectra, and
// 23 Slaney mel bands in log10 with causal cumulative mean normalization.
private final class MeetingSpeakerFeatures {
  private static let fftSize = 256
  private static let windowSize = 200
  private static let hop = 80
  private static let binCount = fftSize / 2 + 1
  private static let bandCount = 23
  private static let halfFilterWidth = 24

  private let fft: vDSP_DFT_Setup
  private let hann = (0..<windowSize).map { index in
    0.5 * (1 - cos(2 * Float.pi * Float(index) / Float(windowSize)))
  }
  private let filterbank = makeFilterbank()
  private let decimator = makeDecimator()
  private var raw = [Float](repeating: 0, count: halfFilterWidth)
  private var audio = [Float](repeating: 0, count: fftSize / 2)
  private var mean = [Float](repeating: 0, count: bandCount)
  private var numberOfFrames = 0
  private var real = [Float](repeating: 0, count: fftSize)
  private let zeroImaginary = [Float](repeating: 0, count: fftSize)
  private var fftReal = [Float](repeating: 0, count: fftSize)
  private var fftImaginary = [Float](repeating: 0, count: fftSize)
  private var power = [Float](repeating: 0, count: binCount)
  private var energy = [Float](repeating: 0, count: bandCount)

  init?() {
    guard let fft = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(Self.fftSize), .FORWARD) else { return nil }
    self.fft = fft
  }

  deinit { vDSP_DFT_DestroySetup(fft) }

  func append(_ samples: ArraySlice<Float>, to mels: inout [Float]) {
    raw.append(contentsOf: samples.lazy.map { $0.isFinite ? min(1, max(-1, $0)) : 0 })
    guard raw.count >= decimator.count else { return }
    let outputCount = (raw.count - decimator.count) / 2 + 1
    var downsampled = [Float](repeating: 0, count: outputCount)
    vDSP_desamp(raw, 2, decimator, &downsampled, vDSP_Length(outputCount), vDSP_Length(decimator.count))
    raw.removeFirst(outputCount * 2)
    audio.append(contentsOf: downsampled)

    var offset = 0
    while audio.count - offset >= Self.fftSize {
      appendMelFrame(at: offset, to: &mels)
      offset += Self.hop
    }
    audio.removeFirst(offset)
  }

  private func appendMelFrame(at offset: Int, to mels: inout [Float]) {
    let center = (Self.fftSize - Self.windowSize) / 2
    for index in hann.indices {
      real[center + index] = audio[offset + center + index] * hann[index]
    }
    vDSP_DFT_Execute(fft, real, zeroImaginary, &fftReal, &fftImaginary)
    for bin in power.indices {
      power[bin] = fftReal[bin] * fftReal[bin] + fftImaginary[bin] * fftImaginary[bin]
    }
    vDSP_mmul(filterbank, 1, power, 1, &energy, 1, vDSP_Length(Self.bandCount), 1, vDSP_Length(Self.binCount))
    numberOfFrames += 1
    let alpha = 1 / Float(numberOfFrames)
    for band in energy.indices {
      let value = log10(max(energy[band], 1e-10))
      mean[band] += (value - mean[band]) * alpha
      mels.append(value - mean[band])
    }
  }

  private static func makeDecimator() -> [Float] {
    // Windowed-sinc low-pass before keeping one sample for each 16 kHz pair.
    let cutoff: Float = 3_600 / 16_000
    let taps = (-halfFilterWidth...halfFilterWidth).map { index -> Float in
      let x = Float(index)
      let sinc = index == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * x) / (.pi * x)
      return sinc * 0.5 * (1 + cos(.pi * x / Float(halfFilterWidth)))
    }
    let sum = taps.reduce(0, +)
    return taps.map { $0 / sum }
  }

  private static func makeFilterbank() -> [Float] {
    let scale: Float = log(6.4) / 27
    let maximumMel: Float = 15 + log(4) / scale
    let edges: [Float] = (0..<(bandCount + 2)).map { index in
      let mel = maximumMel * Float(index) / Float(bandCount + 1)
      return mel < 15 ? mel * (200 / 3) : 1_000 * exp(scale * (mel - 15))
    }
    return (0..<bandCount).flatMap { band in
      let left = edges[band]
      let middle = edges[band + 1]
      let right = edges[band + 2]
      return (0..<binCount).map { bin in
        let hz = Float(bin) * 8_000 / Float(fftSize)
        let slope = min((hz - left) / (middle - left), (right - hz) / (right - middle))
        return max(0, slope) * 2 / (right - left)
      }
    }
  }
}
