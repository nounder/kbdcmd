import Foundation

public enum MeetingBenchmarkAudio {
  public struct Fixture: Sendable {
    public let playback: [Float]
    public let microphone: [Float]
    let nearSpeech: [Float]
    let delaySamples: Int
  }

  private enum SynthesisError: LocalizedError {
    case voiceUnavailable(String)
    case timedOut(String)
    case invalidAudio

    var errorDescription: String? {
      switch self {
      case .voiceUnavailable(let voice):
        return "The local macOS voice \(voice) is unavailable for the model benchmark."
      case .timedOut(let voice):
        return "The local macOS voice \(voice) took too long to prepare the model benchmark."
      case .invalidAudio:
        return "The local voices could not produce a usable audio sample for the model benchmark."
      }
    }
  }

  private static let sampleRate = ParakeetConstants.sampleRate
  static let echoGain: Float = 0.4

  public static func synthesize() async throws -> Fixture {
    try Task.checkCancellation()
    let manager = FileManager.default
    let directory = manager.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("kbdcmd-benchmark-\(UUID().uuidString)", isDirectory: true)
    try manager.createDirectory(at: directory, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? manager.removeItem(at: directory) }

    // Explicit built-in English voices keep synthesis independent of the
    // user's chosen voice. File output keeps synthesis off the speakers.
    let playback = try await synthesizeSpeech(
      """
      The team reviewed the schedule this morning. We finished the first draft and sent the notes to the rest of the group.
      """, voice: "Samantha", wordsPerMinute: "176", at: directory.appendingPathComponent("playback.aiff"))
    let overlappingSpeech = try await synthesizeSpeech(
      "I can check the figures before tomorrow.", voice: "Daniel", wordsPerMinute: "167",
      at: directory.appendingPathComponent("overlap.aiff"))
    let isolatedSpeech = try await synthesizeSpeech(
      "Please send the final copy.", voice: "Daniel", wordsPerMinute: "167",
      at: directory.appendingPathComponent("local.aiff"))
    try Task.checkCancellation()
    return try makeFixture(playback: playback, overlappingSpeech: overlappingSpeech, isolatedSpeech: isolatedSpeech)
  }

  static func makeFixture(playback: [Float], overlappingSpeech: [Float], isolatedSpeech: [Float]) throws -> Fixture {
    let delaySamples = sampleRate * 64 / 1_000
    let playbackStart = sampleRate / 5
    let playbackEnd = playbackStart + playback.count
    let overlapStart = playbackStart + playback.count / 2 + delaySamples
    let overlapEnd = overlapStart + overlappingSpeech.count
    let isolatedStart = max(playbackEnd + delaySamples, overlapEnd) + sampleRate / 4
    let isolatedEnd = isolatedStart + isolatedSpeech.count
    let sampleCount = max(8 * sampleRate, isolatedEnd + sampleRate / 4)
    guard sampleCount <= 10 * sampleRate else { throw SynthesisError.invalidAudio }

    var render = [Float](repeating: 0, count: sampleCount)
    render.replaceSubrange(playbackStart..<playbackEnd, with: playback)
    var nearSpeech = [Float](repeating: 0, count: sampleCount)
    nearSpeech.replaceSubrange(overlapStart..<overlapEnd, with: overlappingSpeech)
    nearSpeech.replaceSubrange(isolatedStart..<isolatedEnd, with: isolatedSpeech)

    var microphone = nearSpeech
    for (index, sample) in playback.enumerated() {
      microphone[playbackStart + index + delaySamples] += sample * echoGain
    }
    return Fixture(playback: render, microphone: microphone, nearSpeech: nearSpeech, delaySamples: delaySamples)
  }

  private static func synthesizeSpeech(
    _ text: String, voice: String, wordsPerMinute: String, at url: URL
  ) async throws -> [Float] {
    let arguments = ["-v", voice, "-r", wordsPerMinute, "-o", url.path, text]
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask { try await LocalSpeechProcess().run(arguments: arguments, voice: voice) }
      group.addTask {
        try await Task.sleep(for: .seconds(10))
        throw SynthesisError.timedOut(voice)
      }
      defer { group.cancelAll() }
      _ = try await group.next()
    }

    let audio = try DictationAudioFile(url: url)
    var samples: [Float] = []
    while let chunk = try audio.next() {
      try Task.checkCancellation()
      guard chunk.count <= ParakeetConstants.maxModelSamples - samples.count,
        chunk.allSatisfy(\.isFinite)
      else { throw SynthesisError.invalidAudio }
      samples.append(contentsOf: chunk)
    }
    let peak = samples.reduce(Float.zero) { max($0, abs($1)) }
    guard peak > 0.001,
      let first = samples.firstIndex(where: { abs($0) > peak * 0.01 }),
      let last = samples.lastIndex(where: { abs($0) > peak * 0.01 })
    else { throw SynthesisError.invalidAudio }
    let padding = sampleRate / 20
    let trimmed = samples[max(0, first - padding)..<min(samples.count, last + padding + 1)]
    let gain = 0.35 / peak
    return trimmed.map { $0 * gain }
  }

  private final class LocalSpeechProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func run(arguments: [String], voice: String) async throws {
      try await withTaskCancellationHandler {
        try Task.checkCancellation()
        let output = try await Task.detached(priority: .utility) {
          try Subprocess.run(executable: "/usr/bin/say", arguments: arguments, input: nil,
            outputLimit: 32 * 1_024, onStart: self.started)
        }.value
        try Task.checkCancellation()
        guard output.status == 0 else { throw SynthesisError.voiceUnavailable(voice) }
      } onCancel: {
        let process = lock.withLock {
          cancelled = true
          return self.process
        }
        if let process, process.isRunning { process.terminate() }
      }
    }

    private func started(_ process: Process) {
      let shouldCancel = lock.withLock {
        self.process = process
        return cancelled
      }
      if shouldCancel, process.isRunning { process.terminate() }
    }
  }
}
