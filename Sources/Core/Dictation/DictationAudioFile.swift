import AVFoundation
import Foundation

/// Reads a file in bounded 16 kHz mono chunks for Parakeet.
final class DictationAudioFile {
  static let chunkFrames: AVAudioFrameCount = 4_096
  private static let decodedMemoryBudget = 8 * 1024 * 1024
  private static let targetFormat = AVAudioFormat(
    commonFormat: .pcmFormatFloat32, sampleRate: Double(ParakeetConstants.sampleRate),
    channels: 1, interleaved: false)!

  private let file: AVAudioFile
  private let inputFrames: AVAudioFramePosition
  private let input: AVAudioPCMBuffer
  private let output: AVAudioPCMBuffer
  private let converter: AVAudioConverter?
  private var inputEnded = false
  private var outputEnded = false

  init(url: URL) throws {
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    let format = file.processingFormat
    let inputFrames = file.length
    guard inputFrames > 0, (1_000...768_000).contains(format.sampleRate),
      Self.fitsDecodedMemoryBudget(channelCount: format.channelCount)
    else { throw DictationError.invalidAudio("Audio is empty or its format exceeds the decoding limits.") }

    guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.chunkFrames),
      let output = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: Self.chunkFrames)
    else { throw DictationError.invalidAudio("Could not allocate audio buffers.") }

    let converter = format == Self.targetFormat ? nil : AVAudioConverter(from: format, to: Self.targetFormat)
    guard format == Self.targetFormat || converter != nil else {
      throw DictationError.invalidAudio("Unsupported audio format: \(format)")
    }

    self.file = file
    self.inputFrames = inputFrames
    self.input = input
    self.output = output
    self.converter = converter
  }

  static func fitsDecodedMemoryBudget(channelCount: AVAudioChannelCount) -> Bool {
    // Cover every input plane, conversion output and returned chunk, plus
    // the rolling audio, model chunk, and temporary copies made by padding.
    let chunkFrames = UInt64(Self.chunkFrames)
    let bufferedFrames = UInt64(6 * ParakeetConstants.maxModelSamples) + 6 * chunkFrames
    let workingFrames = UInt64(channelCount) * chunkFrames + bufferedFrames
    return channelCount > 0 && workingFrames * UInt64(MemoryLayout<Float>.stride) <= Self.decodedMemoryBudget
  }

  func next() throws -> [Float]? {
    guard !outputEnded else { return nil }
    guard let converter else {
      guard try readInput(upTo: Self.chunkFrames) else {
        outputEnded = true
        return nil
      }
      return Self.samples(from: input)
    }

    let position = file.framePosition
    var readError: Error?
    var conversionError: NSError?
    output.frameLength = 0
    let status = converter.convert(to: output, error: &conversionError) { packets, inputStatus in
      if self.inputEnded || readError != nil {
        inputStatus.pointee = .endOfStream
        return nil
      }
      do {
        let count = min(packets, Self.chunkFrames)
        guard count > 0 else {
          inputStatus.pointee = .noDataNow
          return nil
        }
        if try self.readInput(upTo: count) {
          inputStatus.pointee = .haveData
          return self.input
        }
        self.inputEnded = true
      } catch {
        readError = error
      }
      inputStatus.pointee = .endOfStream
      return nil
    }
    if let readError { throw readError }
    if let conversionError { throw conversionError }
    guard status != .error else { throw DictationError.invalidAudio("Audio conversion failed.") }
    outputEnded = status == .endOfStream
    if output.frameLength > 0 { return Self.samples(from: output) }
    if outputEnded { return nil }
    guard file.framePosition > position else {
      throw DictationError.invalidAudio("Audio conversion stopped making progress.")
    }
    return []
  }

  private func readInput(upTo count: AVAudioFrameCount) throws -> Bool {
    let position = file.framePosition
    guard position >= 0 else { throw DictationError.invalidAudio("Invalid audio frame position.") }
    guard position < inputFrames else { return false }
    let remaining = inputFrames - position
    try file.read(into: input, frameCount: AVAudioFrameCount(min(remaining, AVAudioFramePosition(count))))
    return input.frameLength > 0
  }

  private static func samples(from buffer: AVAudioPCMBuffer) -> [Float] {
    guard let channel = buffer.floatChannelData?[0] else { return [] }
    return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
  }
}
