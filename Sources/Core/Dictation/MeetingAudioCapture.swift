import Accelerate
import AppKit
import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

public enum MeetingAudioSource: CaseIterable, Sendable {
  case call
  case microphone

  public var label: String {
    switch self {
    case .call: return "Speaker"
    case .microphone: return "You"
    }
  }
}

struct MeetingAudioCoverage: Sendable {
  let packetCount: Int
  let missingRanges: [Range<Int>]

  var gapFrames: Int { gapFrames(through: .max) }

  func gapFrames(through frame: Int) -> Int {
    let end = max(0, frame)
    return missingRanges.reduce(0) { total, range in
      let missing = min(end, range.upperBound) - range.lowerBound
      // Allow for small discrepancies from timestamp rounding and resampling.
      return missing > MeetingAudioBuffer.sampleRate / 1_000 ? total + missing : total
    }
  }
}

public struct MeetingAudioWindow: Sendable {
  let tracks: [MeetingAudioSource: [Float]]
  let playbackHistory: [Float]
  let microphoneHistory: [Float]
  let coverage: [MeetingAudioSource: MeetingAudioCoverage]
  let captureStartSample: Int
  let bufferStartSample: Int
  public let frameCount: Int
  public let revision: UInt

  public var endSample: Int { elapsedSample(atOffset: frameCount) }

  var firstEncoderFrame: Int { bufferStartSample / ParakeetConstants.samplesPerEncoderFrame }

  func elapsedSample(atEncoderFrame frame: Int) -> Int {
    let (offset, overflow) = max(0, frame).multipliedReportingOverflow(by: ParakeetConstants.samplesPerEncoderFrame)
    guard !overflow else { return Int.max }
    return elapsedSample(atOffset: offset)
  }

  private func elapsedSample(atOffset offset: Int) -> Int {
    max(captureStartSample, MeetingAudioBuffer.advance(bufferStartSample, by: offset))
  }
}

// Keep both sources on the same timeline while retaining independent samples.
// A missing packet leaves silence in its slot on that track.
struct MeetingAudioBuffer {
  static let sampleRate = ParakeetConstants.sampleRate
  static let maximumFrames = 30 * sampleRate
  private static let alignmentPadding = sampleRate / 4

  private let captureStartSample: Int
  private var bufferStartSample: Int
  private var firstFrame: Int64?
  private var pending: [MeetingAudioSource: [Float]] = [:]
  private var history: [MeetingAudioSource: [Float]] = [:]
  private var receivedRanges: [MeetingAudioSource: [Range<Int>]]?
  private var endOffset = 0
  private var revision: UInt = 0
  private(set) var exceededCapacity = false

  init(startingAtSample: Int = 0, measuresCoverage: Bool = false) {
    captureStartSample = max(0, startingAtSample)
    receivedRanges = measuresCoverage ? [:] : nil
    // The leading alignment space comes before this capture's elapsed time.
    bufferStartSample = captureStartSample - Self.alignmentPadding
  }

  static func advance(_ sample: Int, by offset: Int) -> Int {
    let (advanced, overflow) = sample.addingReportingOverflow(offset)
    return overflow ? Int.max : advanced
  }

  var endSample: Int { max(captureStartSample, Self.advance(bufferStartSample, by: endOffset)) }

  mutating func append(
    _ samples: UnsafeBufferPointer<Float>, from source: MeetingAudioSource, at timestamp: CMTime
  ) {
    guard timestamp.isNumeric, samples.count > 0, !exceededCapacity else { return }
    let frame = timestamp.convertScale(Int32(Self.sampleRate), method: .roundHalfAwayFromZero).value
    // Allow the other source to deliver an earlier first packet.
    let (initialFrame, initialOverflow) = frame.subtractingReportingOverflow(Int64(Self.alignmentPadding))
    guard !initialOverflow else { return }
    let origin = firstFrame ?? initialFrame
    let (offset, overflow) = frame.subtractingReportingOverflow(origin)
    guard !overflow, offset > -Int64(samples.count) else { return }
    guard offset <= Int64(Self.maximumFrames),
      samples.count <= Self.maximumFrames - Int(offset)
    else {
      exceededCapacity = true
      return
    }

    let start = Int(offset)
    let end = start + samples.count
    guard !origin.addingReportingOverflow(Int64(end)).overflow else { return }
    firstFrame = origin
    let gap = end - (pending[source]?.count ?? 0)
    if gap > 0 {
      pending[source, default: []].append(contentsOf: repeatElement(0, count: gap))
    }
    pending[source, default: []].withUnsafeMutableBufferPointer { track in
      for index in max(0, start)..<end {
        let sample = samples[index - start]
        track[index] = sample.isFinite ? min(1, max(-1, sample)) : 0
      }
    }
    receivedRanges?[source, default: []].append(max(0, start)..<end)
    endOffset = max(endOffset, end)
    revision &+= 1
  }

  func snapshot(finishing: Bool) -> MeetingAudioWindow {
    // Give the other source time to deliver packets for the same interval.
    let holdback = finishing ? 0 : Self.alignmentPadding
    let count = min(max(endOffset - holdback, 0), ParakeetConstants.maxModelSamples)
    let tracks = pending.mapValues { samples in
      var track = Array(samples.prefix(count))
      track.append(contentsOf: repeatElement(0, count: count - track.count))
      return track
    }
    return MeetingAudioWindow(
      tracks: tracks, playbackHistory: history[.call] ?? [], microphoneHistory: history[.microphone] ?? [],
      coverage: captureCoverage(through: count),
      captureStartSample: captureStartSample, bufferStartSample: bufferStartSample,
      frameCount: count, revision: revision)
  }

  private func captureCoverage(through count: Int) -> [MeetingAudioSource: MeetingAudioCoverage] {
    guard let receivedRanges else { return [:] }
    // Samples reserved for the initial synchronization are outside this capture.
    let active = min(count, max(0, captureStartSample - bufferStartSample))..<count
    return Dictionary(uniqueKeysWithValues: MeetingAudioSource.allCases.map { source in
      let packets = receivedRanges[source, default: []].filter { $0.overlaps(active) }
        .sorted { $0.lowerBound < $1.lowerBound }
      var previousEnd = active.lowerBound
      var missing: [Range<Int>] = []
      for packet in packets {
        if previousEnd < packet.lowerBound { missing.append(previousEnd..<packet.lowerBound) }
        previousEnd = max(previousEnd, min(active.upperBound, packet.upperBound))
      }
      if previousEnd < active.upperBound { missing.append(previousEnd..<active.upperBound) }
      return (source, MeetingAudioCoverage(packetCount: packets.count, missingRanges: missing))
    })
  }

  mutating func consume(_ count: Int) {
    guard let firstFrame, count > 0, count <= endOffset else { return }
    let keep = min(count, MeetingEchoSuppressor.historyLength)
    for source in MeetingAudioSource.allCases {
      let samples = pending[source] ?? []
      var sourceHistory = Array(
        (history[source] ?? []).suffix(MeetingEchoSuppressor.historyLength - keep))
      sourceHistory.append(contentsOf: (count - keep..<count).map { index in
        index < samples.count ? samples[index] : 0
      })
      history[source] = sourceHistory
      if let available = pending[source]?.count { pending[source]?.removeFirst(min(count, available)) }
    }
    receivedRanges = receivedRanges?.mapValues { packets in
      packets.compactMap { packet in
        guard packet.upperBound > count else { return nil }
        return max(0, packet.lowerBound - count)..<(packet.upperBound - count)
      }
    }
    endOffset -= count
    bufferStartSample = Self.advance(bufferStartSample, by: count)
    self.firstFrame = firstFrame + Int64(count)
    revision &+= 1
  }
}

public final class MeetingAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
  public static var sampleRate: Int { MeetingAudioBuffer.sampleRate }

  private struct AudioLevel {
    var energy: Float = 0
    var frames = 0

    var rms: Float { frames > 0 ? sqrt(energy / Float(frames)) : 0 }

    mutating func append(_ samples: UnsafeBufferPointer<Float>) {
      guard let data = samples.baseAddress, !samples.isEmpty else { return }
      var sum: Float = 0
      vDSP_svesq(data, 1, &sum, vDSP_Length(samples.count))
      guard sum.isFinite else { return }
      energy += sum
      frames += samples.count
    }
  }

  private let audioQueue = DispatchQueue(label: "org.libred.kbdcmd.meeting-audio", qos: .userInitiated)
  private let targetFormat = AVAudioFormat(
    commonFormat: .pcmFormatFloat32, sampleRate: Double(MeetingAudioBuffer.sampleRate),
    channels: 1, interleaved: false)!
  private var stream: SCStream?
  private var isStarting = false
  private var isStopping = false
  private let startingAtSample: Int
  private let measuresCoverage: Bool
  // The callback queue keeps its own stream identity so late samples can be ignored.
  private var audioStream: SCStream?
  private var converters: [SCStreamOutputType: AVAudioConverter] = [:]
  private var audio: MeetingAudioBuffer
  private var levels: [MeetingAudioSource: AudioLevel] = [:]
  private var streamFailure: String?
  private var acceptingAudio = true

  public init(startingAtSample: Int = 0, measuresCoverage: Bool = false) {
    self.startingAtSample = startingAtSample
    self.measuresCoverage = measuresCoverage
    audio = MeetingAudioBuffer(startingAtSample: startingAtSample, measuresCoverage: measuresCoverage)
    super.init()
  }

  @MainActor
  public func start(applicationPID: pid_t, microphoneUID: String?) async throws {
    guard let application = NSRunningApplication(processIdentifier: applicationPID) else {
      throw DictationError.invalidAudio("Open the call in the selected app and try again.")
    }
    try await start(application: application, microphoneUID: microphoneUID)
  }

  @MainActor
  public func start(application: NSRunningApplication, microphoneUID: String?) async throws {
    guard !isStarting, !isStopping, stream == nil else {
      throw DictationError.invalidAudio("Stop the current audio capture before starting another.")
    }
    isStarting = true
    defer { isStarting = false }
    audioQueue.sync {
      audio = MeetingAudioBuffer(startingAtSample: startingAtSample, measuresCoverage: measuresCoverage)
      converters.removeAll()
      levels.removeAll()
      streamFailure = nil
      audioStream = nil
      acceptingAudio = true
    }
    let processID = application.processIdentifier
    let launchDate = application.launchDate
    let bundleID = application.bundleIdentifier
    let bundleURL = application.bundleURL
    func isSameApplicationRunning() -> Bool {
      guard !application.isTerminated,
        let current = NSRunningApplication(processIdentifier: processID),
        !current.isTerminated
      else { return false }
      return current == application
        && current.launchDate == launchDate
        && current.bundleIdentifier == bundleID
        && current.bundleURL == bundleURL
    }
    let appClosed = DictationError.invalidAudio("The selected app has closed. Select it again to start capture.")
    guard isSameApplicationRunning() else { throw appClosed }
    guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
      throw DictationError.invalidAudio("Allow Kbdcmd in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen Kbdcmd.")
    }
    if let microphoneUID {
      try MicrophoneDevices.requireAvailable(microphoneUID)
      guard await AVCaptureDevice.requestAccess(for: .audio) else {
        throw DictationError.invalidAudio("Allow Kbdcmd in System Settings → Privacy & Security → Microphone.")
      }
    }
    try Task.checkCancellation()

    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
    guard isSameApplicationRunning() else { throw appClosed }
    guard let app = content.applications.first(where: {
      $0.processID == processID && (bundleID == nil || $0.bundleIdentifier == bundleID)
    }),
      let display = content.displays.first
    else {
      throw DictationError.invalidAudio("Open the call in the selected app and try again.")
    }
    let filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
    let config = SCStreamConfiguration()
    config.capturesAudio = true
    config.excludesCurrentProcessAudio = true
    config.sampleRate = MeetingAudioBuffer.sampleRate
    config.channelCount = 1
    config.captureMicrophone = microphoneUID != nil
    if let microphoneUID {
      try MicrophoneDevices.requireAvailable(microphoneUID)
      config.microphoneCaptureDeviceID = microphoneUID
    }

    try Task.checkCancellation()
    guard isSameApplicationRunning() else { throw appClosed }
    guard audioQueue.sync(execute: { acceptingAudio }) else { throw CancellationError() }
    let stream = SCStream(filter: filter, configuration: config, delegate: self)
    try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
    if microphoneUID != nil {
      try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: audioQueue)
    }
    self.stream = stream
    audioQueue.sync { audioStream = stream }
    do {
      try await stream.startCapture()
    } catch {
      await stop()
      throw error
    }
    guard self.stream === stream else {
      try? await stream.stopCapture()
      throw CancellationError()
    }
    guard isSameApplicationRunning() else {
      await stop()
      throw appClosed
    }
  }

  @MainActor
  public func stop() async {
    stopAcceptingAudio()
    guard !isStopping else { return }
    if let stream {
      isStopping = true
      defer { isStopping = false }
      self.stream = nil
      try? await stream.stopCapture()
      try? stream.removeStreamOutput(self, type: .audio)
      try? stream.removeStreamOutput(self, type: .microphone)
      audioQueue.sync { audioStream = nil }
    }
  }

  public func stopAcceptingAudio() {
    audioQueue.sync { acceptingAudio = false }
  }

  public func snapshot(finishing: Bool) -> MeetingAudioWindow {
    audioQueue.sync { audio.snapshot(finishing: finishing) }
  }

  public func takeDiagnosticWindow() -> MeetingAudioWindow {
    audioQueue.sync {
      // The next diagnostic stage is still recording. Leave late packets the
      // same alignment time as live decoding at this boundary.
      let window = audio.snapshot(finishing: false)
      audio.consume(window.frameCount)
      return window
    }
  }

  public func consume(_ frames: Int) {
    audioQueue.sync { audio.consume(frames) }
  }

  public var endSample: Int { audioQueue.sync { audio.endSample } }

  public func takeLevels() -> [MeetingAudioSource: Float] {
    audioQueue.sync {
      let current = levels.mapValues(\.rms)
      levels.removeAll(keepingCapacity: true)
      return current
    }
  }

  public var failure: String? {
    audioQueue.sync {
      if audio.exceededCapacity { return "Transcription fell behind and capture stopped." }
      return streamFailure
    }
  }

  public func stream(_ stream: SCStream, didStopWithError error: any Error) {
    audioQueue.async {
      guard self.audioStream === stream else { return }
      self.streamFailure = error.localizedDescription
    }
  }

  public func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
    guard acceptingAudio, !audio.exceededCapacity, audioStream === stream, type == .audio || type == .microphone,
      buffer.isValid, buffer.numSamples > 0,
      let description = buffer.formatDescription,
      let frameCount = Int32(exactly: buffer.numSamples)
    else { return }
    let inputFormat = AVAudioFormat(cmAudioFormatDescription: description)
    guard
      let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frameCount))
    else { return }

    input.frameLength = AVAudioFrameCount(frameCount)
    guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
      buffer, at: 0, frameCount: frameCount, into: input.mutableAudioBufferList) == noErr
    else { return }

    let output: AVAudioPCMBuffer
    if inputFormat == targetFormat {
      output = input
    } else {
      if converters[type]?.inputFormat != inputFormat {
        converters[type] = AVAudioConverter(from: inputFormat, to: targetFormat)
      }
      let estimate = ceil(Double(frameCount) * targetFormat.sampleRate / inputFormat.sampleRate)
      guard let converter = converters[type],
        let capacity = AVAudioFrameCount(exactly: estimate + 64),
        let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity)
      else { return }
      var suppliedInput = false
      let result = converter.convert(to: converted, error: nil) { _, status in
        status.pointee = suppliedInput ? .noDataNow : .haveData
        if suppliedInput { return nil }
        suppliedInput = true
        return input
      }
      guard result != .error else { return }
      output = converted
    }

    guard let channel = output.floatChannelData?[0] else { return }
    let samples = UnsafeBufferPointer(start: channel, count: Int(output.frameLength))
    let source: MeetingAudioSource = type == .microphone ? .microphone : .call
    levels[source, default: AudioLevel()].append(samples)
    audio.append(samples, from: source, at: buffer.presentationTimeStamp)
  }
}
