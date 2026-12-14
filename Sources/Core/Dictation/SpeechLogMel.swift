import Accelerate
import Foundation

/// Front end for the pinned 16 kHz Cohere export.
/// The FFT is centered on each 10 ms hop. It uses a symmetric 25 ms
/// Hann window, a Slaney filter bank and an additive log floor of 2^-24.
enum SpeechLogMel {
  static let bands = 128
  private static let fftOrder: vDSP_Length = 9
  private static let fftSize: Int = 1 << fftOrder
  private static let bins = fftSize / 2 + 1
  private static let window = (0..<400).map { i in
    Float(0.5) * (1 - cos(2 * Float.pi * Float(i) / 399))
  }

  private static let cohereFilters = filters()

  // Keep the order of the floating-point operations used by the export.
  // Even small differences here can change a greedy decoder's next token.
  private static func filters() -> [Float] {
    let logStep: Float = 0.06875177742
    let pivot: Float = 15
    let upperMel = pivot + log(Float(8)) / logStep
    let step = upperMel / Float(bands + 1)
    let edges: [Float] = (0..<(bands + 2)).map { i in
      let mel = Float(i) * step
      return mel < pivot ? mel * (200 / 3) : 1000 * exp((mel - pivot) * logStep)
    }
    var weights = [Float](repeating: 0, count: bands * bins)
    for band in 0..<bands {
      let left = edges[band], center = edges[band + 1], right = edges[band + 2]
      let scale = 2 / (right - left)
      for bin in 0..<bins {
        let hz = Float(bin * ParakeetConstants.sampleRate) / Float(fftSize)
        guard hz >= left, hz <= right else { continue }
        let rise = hz < center
        let distance = rise ? hz - left : right - hz
        let width = rise ? center - left : right - center
        weights[band * bins + bin] = (distance / width) * scale
      }
    }
    return weights
  }

  private static func paddedAudio(_ samples: [Float]) -> [Float] {
    var padded = [Float](repeating: 0, count: samples.count + window.count)
    var previous: Float = 0
    for (i, sample) in samples.enumerated() {
      padded[window.count / 2 + i] = sample - 0.97 * previous
      previous = sample
    }
    return padded
  }

  /// Cohere uses a packed real FFT and per-band normalization over valid frames.
  static func cohere(_ samples: [Float]) throws -> [Float] {
    let valid = samples.count / ParakeetConstants.melHopSize
    guard valid > 0 else { return [] }
    let frames = valid + 1
    let half = fftSize / 2
    guard let fft = vDSP.FFT(log2n: fftOrder, radix: .radix2, ofType: DSPSplitComplex.self) else {
      throw DictationError.processingFailed("Could not initialize the Cohere FFT.")
    }
    let padded = paddedAudio(samples)
    var even = [Float](repeating: 0, count: half)
    var odd = even
    var power = [Float](repeating: 0, count: bins * frames)
    let offset = (fftSize - window.count) / 4
    for frame in 0..<frames {
      if frame % 64 == 0 { try Task.checkCancellation() }
      vDSP_vclr(&even, 1, vDSP_Length(half))
      vDSP_vclr(&odd, 1, vDSP_Length(half))
      let start = frame * ParakeetConstants.melHopSize
      for i in 0..<(window.count / 2) {
        even[offset + i] = padded[start + i * 2] * window[i * 2]
        odd[offset + i] = padded[start + i * 2 + 1] * window[i * 2 + 1]
      }
      // The packed FFT stores DC and Nyquist together, with a factor of two.
      even.withUnsafeMutableBufferPointer { a in
        odd.withUnsafeMutableBufferPointer { b in
          guard let re = a.baseAddress, let im = b.baseAddress else { return }
          var split = DSPSplitComplex(realp: re, imagp: im)
          fft.forward(input: split, output: &split)
        }
      }
      power[frame] = even[0] * even[0] * 0.25
      power[half * frames + frame] = odd[0] * odd[0] * 0.25
      for i in 1..<half {
        power[i * frames + frame] = (even[i] * even[i] + odd[i] * odd[i]) * 0.25
      }
    }
    var features = [Float](repeating: 0, count: bands * frames)
    vDSP_mmul(cohereFilters, 1, power, 1, &features, 1, vDSP_Length(bands), vDSP_Length(frames), vDSP_Length(bins))
    var floor: Float = 0x1p-24
    var count = Int32(features.count)
    features.withUnsafeMutableBufferPointer { buffer in
      guard let base = buffer.baseAddress else { return }
      vDSP_vsadd(base, 1, &floor, base, 1, vDSP_Length(buffer.count))
      vvlogf(base, base, &count)
    }
    var result = [Float](repeating: 0, count: bands * valid)
    for band in 0..<bands {
      let row = (band * frames)..<(band * frames + valid)
      if valid == 1 {
        result[band] = features[row.lowerBound]
        continue
      }
      let mean = features[row].reduce(0, +) / Float(valid)
      var squares: Float = 0
      for i in row {
        features[i] -= mean
        squares += features[i] * features[i]
      }
      let scale = sqrt(squares / Float(valid - 1)) + 1e-5
      for i in 0..<valid { result[band * valid + i] = features[band * frames + i] / scale }
    }
    return result
  }
}
