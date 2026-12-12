import Accelerate
import AVFoundation
import AudioToolbox
import Foundation

// Captures the selected (or default) input device, converts to 16 kHz mono Float32, and
// accumulates samples.
//
// All engine work happens on a private serial queue: a cold AVAudioEngine
// start can take hundreds of milliseconds, and blocking the main thread stalls
// the CGEvent tap past its watchdog, silently dropping keyboard events.
// A fresh AVAudioEngine is created per engine start: reusing an engine across
// a device change leaves it with stale IO state, and installTap then raises an
// NSException that Swift cannot catch. On a configuration change mid-recording
// the engine is rebuilt and accumulated samples are kept.
final class AudioCapture {
  var onLevel: ((UInt, Float) -> Void)?
  var onFailure: ((UInt, String) -> Void)?

  struct RunningInput {
    let id = UUID()
    let source: NSObject
    let stop: () -> Void
  }

  typealias StartInput = (
    _ microphoneUID: String, _ isCurrent: () -> Bool,
    _ process: @escaping (AVAudioPCMBuffer, AVAudioConverter) -> Void
  ) throws -> RunningInput?

  private static let maxRetries = 3
  private let queue: DispatchQueue
  private let selectedMicrophone: () throws -> String
  private let startInput: StartInput
  private var engine: RunningInput?
  private var configurationObserver: NSObjectProtocol?
  private var samples: [Float] = []
  private var activeGeneration: UInt?
  private var lock = os_unfair_lock_s()

  private static let targetFormat = AVAudioFormat(
    commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

  init(
    queue: DispatchQueue = DispatchQueue(label: "org.libred.kbdcmd.audio", qos: .userInitiated),
    selectedMicrophone: @escaping () throws -> String = MicrophoneDevices.selectedUID,
    startInput: @escaping StartInput = AudioCapture.startMicrophone
  ) {
    self.queue = queue
    self.selectedMicrophone = selectedMicrophone
    self.startInput = startInput
  }

  var isRunning: Bool {
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return activeGeneration != nil
  }

  func start(generation: UInt) {
    os_unfair_lock_lock(&lock)
    let alreadyRunning = activeGeneration != nil
    if !alreadyRunning { activeGeneration = generation }
    os_unfair_lock_unlock(&lock)
    guard !alreadyRunning else { return }

    queue.async { [weak self] in
      guard let self, self.isCurrent(generation) else { return }
      // Resolve Core Audio devices off the event tap and pin the same input across restarts.
      do {
        let uid = try self.selectedMicrophone()
        self.startEngineOnQueue(microphoneUID: uid, generation: generation, retriesLeft: Self.maxRetries)
      } catch {
        self.failOnQueue(generation: generation, message: "Select an available microphone in Dictation settings.")
      }
    }
  }

  func stop(_ completion: (([Float]) -> Void)? = nil) {
    os_unfair_lock_lock(&lock)
    activeGeneration = nil
    let collected = completion == nil ? [] : samples
    samples = []
    os_unfair_lock_unlock(&lock)

    queue.async { [weak self] in
      guard let self else { return }
      self.teardownEngineOnQueue()
      if let completion {
        DispatchQueue.main.async { completion(collected) }
      }
    }
  }

  func snapshot() -> [Float] {
    os_unfair_lock_lock(&lock)
    let copy = samples
    os_unfair_lock_unlock(&lock)
    return copy
  }

  func resetBuffer() {
    os_unfair_lock_lock(&lock)
    samples.removeAll(keepingCapacity: true)
    os_unfair_lock_unlock(&lock)
  }

  private func isCurrent(_ generation: UInt) -> Bool {
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return activeGeneration == generation
  }

  private func startEngineOnQueue(microphoneUID: String, generation: UInt, retriesLeft: Int) {
    guard isCurrent(generation), engine == nil else { return }
    let samplesAtStart = snapshot().count
    do {
      let input = try startInput(microphoneUID, { self.isCurrent(generation) }) { [weak self] buffer, converter in
        self?.process(buffer, converter: converter, generation: generation)
      }
      guard let input else { return }
      engine = input
      let id = input.id
      configurationObserver = NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange, object: input.source, queue: nil
      ) { [weak self] _ in
        // Several notifications from one engine can already be in flight when it stops.
        self?.queue.async { [weak self] in
          guard let self, self.engine?.id == id, self.isCurrent(generation) else { return }
          self.teardownEngineOnQueue()
          // A successful start alone doesn't mean the device has settled. Replenish
          // the retry budget only after this engine has delivered a second of audio.
          let stable = self.snapshot().count - samplesAtStart >= ParakeetConstants.sampleRate
          let remaining = stable ? Self.maxRetries : retriesLeft
          guard remaining > 0 else {
            self.failOnQueue(generation: generation, message: "Mic keeps restarting. Try another microphone.")
            return
          }
          self.startEngineOnQueue(
            microphoneUID: microphoneUID, generation: generation, retriesLeft: remaining - 1)
        }
      }
    } catch {
      guard retriesLeft > 0 else {
        failOnQueue(generation: generation, message: error.localizedDescription)
        return
      }
      queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
        self?.startEngineOnQueue(
          microphoneUID: microphoneUID, generation: generation, retriesLeft: retriesLeft - 1)
      }
    }
  }

  private func failOnQueue(generation: UInt, message: String) {
    os_unfair_lock_lock(&lock)
    let failedCurrentSession = activeGeneration == generation
    if failedCurrentSession {
      activeGeneration = nil
      samples = []
    }
    os_unfair_lock_unlock(&lock)
    guard failedCurrentSession else { return }
    DispatchQueue.main.async { [weak self] in
      self?.onFailure?(generation, message)
    }
  }

  private static func startMicrophone(
    microphoneUID: String, isCurrent: () -> Bool,
    process: @escaping (AVAudioPCMBuffer, AVAudioConverter) -> Void
  ) throws -> RunningInput? {
    var selectedID = try MicrophoneDevices.requireAvailable(microphoneUID)
    let engine = AVAudioEngine()
    let input = engine.inputNode
    guard let audioUnit = input.audioUnit else {
      throw DictationError.invalidAudio("Could not configure the selected microphone")
    }
    var currentID: AudioDeviceID = 0
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let readStatus = AudioUnitGetProperty(
      audioUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
      &currentID, &size)
    if readStatus != noErr || currentID != selectedID {
      let status = AudioUnitSetProperty(
        audioUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
        &selectedID, UInt32(MemoryLayout<AudioDeviceID>.size))
      guard status == noErr else {
        throw DictationError.invalidAudio("Could not use the selected microphone (\(status))")
      }
    }
    let inputFormat = input.outputFormat(forBus: 0)
    guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
      throw DictationError.invalidAudio("no input device available")
    }
    guard let converter = AVAudioConverter(from: inputFormat, to: Self.targetFormat) else {
      throw DictationError.invalidAudio("unsupported input format \(inputFormat)")
    }

    input.installTap(onBus: 0, bufferSize: 1600, format: inputFormat) { buffer, _ in
      process(buffer, converter)
    }

    do {
      guard isCurrent() else {
        input.removeTap(onBus: 0)
        return nil
      }
      engine.prepare()
      try engine.start()
    } catch {
      input.removeTap(onBus: 0)
      throw DictationError.invalidAudio("could not start audio engine: \(error.localizedDescription)")
    }

    return RunningInput(source: engine) {
      input.removeTap(onBus: 0)
      engine.stop()
    }
  }

  private func teardownEngineOnQueue() {
    if let configurationObserver {
      NotificationCenter.default.removeObserver(configurationObserver)
      self.configurationObserver = nil
    }
    engine?.stop()
    engine = nil
  }

  private func process(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter, generation: UInt) {
    guard isCurrent(generation) else { return }
    let ratio = 16000.0 / buffer.format.sampleRate
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
    guard
      let output = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: capacity)
    else { return }

    var consumed = false
    var conversionError: NSError?
    converter.convert(to: output, error: &conversionError) { _, outStatus in
      if consumed {
        outStatus.pointee = .noDataNow
        return nil
      }
      consumed = true
      outStatus.pointee = .haveData
      return buffer
    }
    guard conversionError == nil, output.frameLength > 0,
      let channelData = output.floatChannelData
    else { return }

    let frameCount = Int(output.frameLength)
    os_unfair_lock_lock(&lock)
    guard activeGeneration == generation else {
      os_unfair_lock_unlock(&lock)
      return
    }
    samples.append(contentsOf: UnsafeBufferPointer(start: channelData[0], count: frameCount))
    os_unfair_lock_unlock(&lock)

    if let onLevel {
      var rms: Float = 0
      vDSP_rmsqv(channelData[0], 1, &rms, vDSP_Length(frameCount))
      DispatchQueue.main.async {
        onLevel(generation, rms)
      }
    }
  }
}
