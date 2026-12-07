import AVFoundation
import Foundation
import Testing

@testable import Core

struct DictationAudioFileTests {
  @Test func budgetCountsEveryChannelPlane() {
    #expect(DictationAudioFile.fitsDecodedMemoryBudget(channelCount: 2))
    #expect(!DictationAudioFile.fitsDecodedMemoryBudget(channelCount: 256))
  }

  @Test(arguments: [false, true]) func longStereoFilesDecodeInSmallChunks(compressed: Bool) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent(compressed ? "audio.m4a" : "audio.caf")
    let rate = 48_000.0
    let duration = 20
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)))
    buffer.frameLength = buffer.frameCapacity
    for channel in 0..<2 {
      let samples = try #require(buffer.floatChannelData?[channel])
      for i in 0..<Int(buffer.frameLength) { samples[i] = 0.1 * sin(Float(i) * 0.04) }
    }

    do {
      let settings: [String: Any] = compressed
        ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2]
        : format.settings
      let file = try AVAudioFile(
        forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
      for _ in 0..<duration { try file.write(from: buffer) }
      file.close()
    }

    let reader = try DictationAudioFile(url: url)
    var frames = 0
    var peak: Float = 0
    for _ in 0..<200 {
      guard let chunk = try reader.next() else { break }
      #expect(chunk.count <= DictationAudioFile.chunkFrames)
      frames += chunk.count
      peak = max(peak, chunk.reduce(0) { max($0, abs($1)) })
    }
    #expect(try reader.next() == nil)
    #expect(abs(frames - duration * 16_000) < 1_024)
    #expect(peak > 0.05)
  }
}
