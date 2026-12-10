import AVFoundation
import CoreMedia
import Foundation

/// Replays local recordings through the meeting decoder using a deterministic
/// sample schedule. Its model and session state are isolated from the live app.
public actor MeetingQualityReplay {
  public struct Gap: Codable, Sendable {
    public let source: String
    public let start: Double
    public let end: Double

    public init(source: String, start: Double, end: Double) {
      self.source = source
      self.start = start
      self.end = end
    }
  }

  public struct Turn: Encodable, Sendable {
    public let source: String
    public let text: String
    public let start: Double
    public let end: Double
    public let speaker: String
    public let speakerID: Int?
    public let words: [MeetingTranscriptLine.TimedWord]
  }

  public struct SpeakerCoverage: Encodable, Sendable {
    public let remoteWords: Int
    public let labeledWordsAtCommit: Int
    public let labeledWordsAtStop: Int
    public let revisions: Int
  }

  public struct TrackCoverage: Encodable, Sendable {
    public let receivedSamples: Int
    public let missingSamples: Int
    public let clippedSamples: Int
    public let rmsDBFS: Double?
  }

  public struct Refinement: Encodable, Sendable {
    public let changed: Bool
    public let seconds: Double
  }

  public struct Result: Encodable, Sendable {
    public let turns: [Turn]
    public let durationSeconds: Double
    public let commitSeconds: [Double]
    public let previewPasses: Int
    public let previewRevisions: Int
    public let firstTextSeconds: Double?
    public let inferenceSeconds: Double
    public let neuralEchoPasses: Int
    public let coverage: [String: TrackCoverage]
    public let speakerCoverage: SpeakerCoverage
    public let refinement: Refinement?
  }

  public nonisolated let modelRevisions: [String: String]
  private let transcriber: ParakeetTranscriber
  private let options: MeetingProcessingOptions
  private let acousticEchoEvidence: Bool
  private let chunkContext: Bool
  private let refineAfterStop: Bool

  public init(
    precision: ParakeetEncoderPrecision, options: MeetingProcessingOptions,
    acousticEchoEvidence: Bool = true, chunkContext: Bool = true, refineAfterStop: Bool = false
  ) async throws {
    let workload = ModelHardwareBenchmark.Workload(precision: precision, options: options)
    guard ModelDownloader.modelsPresent(precision: precision) else {
      throw DictationError.modelsMissing("Download the selected Parakeet encoder in Settings before replaying meetings.")
    }
    var optionalAssets: [(MeetingOptionalModel, URL)] = []
    for model in workload.optionalModels {
      try Task.checkCancellation()
      guard let url = try await model.cachedURL() else {
        throw DictationError.modelsMissing("Download \(model.displayName) in Settings before replaying meetings.")
      }
      optionalAssets.append((model, url))
    }

    try Task.checkCancellation()
    let speech = try ParakeetModels.load(from: ModelDownloader.modelsDirectory(), precision: precision, onVerified: {})
    var loaded: [MeetingOptionalModel: MeetingModelLifecycle.LoadedModel] = [:]
    var revisions = ["parakeet": ParakeetModelManifest.revision]
    for (model, url) in optionalAssets {
      try Task.checkCancellation()
      loaded[model] = try await MeetingModelLifecycle.loadModel(model, from: url, policy: .standard)
      revisions[model.rawValue] = model.revision
    }
    self.options = workload.options
    self.acousticEchoEvidence = acousticEchoEvidence
    self.chunkContext = chunkContext
    self.refineAfterStop = refineAfterStop
    modelRevisions = revisions
    transcriber = ParakeetTranscriber(benchmarkSpeech: speech, optionals: loaded)
  }

  /// Tracks share a 16 kHz sample clock. A pause drains the current capture
  /// at the requested time and resumes at that same recorded-audio time.
  public func run(
    playback: URL?, microphone: URL?, pauses: [Double], gaps: [Gap], preferredEchoDelaySamples: Int? = nil
  ) async throws -> Result {
    if let preferredEchoDelaySamples, !MeetingEchoSuppressor.supportsPreferredDelay(preferredEchoDelaySamples) {
      throw DictationError.invalidAudio("The replay's preferred echo delay is outside the supported range.")
    }
    let audio = try MeetingQualityReplayAudio(playback: playback, microphone: microphone, pauses: pauses, gaps: gaps)
    return try await transcriber.runQualityReplay(audio, options: options,
      preferredEchoDelaySamples: preferredEchoDelaySamples, acousticEchoEvidence: acousticEchoEvidence,
      chunkContext: chunkContext, refineAfterStop: refineAfterStop)
  }
}

struct MeetingQualityReplayAudio {
  private static let rate = MeetingAudioBuffer.sampleRate
  // Feed 20 ms packets and poll at the desktop loop's 750 ms audio cadence.
  // Decode time is measured separately from this fixed media clock.
  private static let packetFrames = rate / 50
  private static let pollFrames = rate * 3 / 4

  private let tracks: [Track]
  private let segments: [Range<Int>]
  private let frameCount: Int

  init(playback: URL?, microphone: URL?, pauses: [Double], gaps: [MeetingQualityReplay.Gap]) throws {
    let tracks = try [(MeetingAudioSource.call, playback), (.microphone, microphone)].compactMap { source, url in
      try url.map { try Track(url: $0, source: source) }
    }
    guard let frameCount = tracks.first?.frameCount,
      tracks.allSatisfy({ $0.frameCount == frameCount })
    else { throw DictationError.invalidAudio("Supply at least one 16 kHz mono WAV. Both tracks must have equal frame counts.") }

    let pauseFrames = try pauses.map { time in
      let frame = try Self.frame(for: time)
      guard frame > 0, frame < frameCount else {
        throw DictationError.invalidAudio("Replay pauses must be inside the recording.")
      }
      return frame
    }.sorted()
    guard Set(pauseFrames).count == pauseFrames.count else {
      throw DictationError.invalidAudio("Replay pauses must occur at distinct sample times.")
    }

    for gap in gaps {
      guard let track = tracks.first(where: { $0.source.replayKey == gap.source }) else {
        throw DictationError.invalidAudio("A replay gap names a source that has no input track.")
      }
      let start = try Self.frame(for: gap.start)
      let end = try Self.frame(for: gap.end)
      guard start < end, end <= frameCount else {
        throw DictationError.invalidAudio("Replay gaps must have positive duration and lie within the recording.")
      }
      track.gaps.append(start..<end)
    }
    for track in tracks {
      track.gaps.sort { $0.lowerBound < $1.lowerBound }
      guard zip(track.gaps, track.gaps.dropFirst()).allSatisfy({ $0.upperBound <= $1.lowerBound }) else {
        throw DictationError.invalidAudio("Replay gaps for one source must be disjoint.")
      }
    }

    self.tracks = tracks
    segments = zip([0] + pauseFrames, pauseFrames + [frameCount]).map { $0..<$1 }
    self.frameCount = frameCount
  }

  func run(
    decode: (MeetingAudioWindow, _ finishing: Bool, _ finishSpeakerTimeline: Bool) throws -> MeetingTranscriptUpdate,
    onPause: () -> Void,
    onStop: () throws -> [MeetingTranscriptRevision] = { [] },
    refine: (([MeetingTranscriptLine]) throws -> [MeetingTranscriptLine])? = nil
  ) throws -> MeetingQualityReplay.Result {
    var lines: [MeetingTranscriptLine] = []
    var boundaries: [Double] = []
    var firstTextSeconds: Double?
    var previewPasses = 0
    var previewRevisions = 0
    var previousPreview: [String] = []
    var inferenceTime: Duration = .zero
    var neuralEchoPasses = 0
    var labeledWordsAtCommit = 0
    var speakerRevisions = 0

    func applySpeakerRevisions(_ revisions: [MeetingTranscriptRevision]) {
      speakerRevisions += revisions.count
      MeetingTranscriptRevision.apply(revisions, to: &lines)
    }

    func labeledRemoteWords(in lines: [MeetingTranscriptLine]) -> Int {
      lines.lazy.filter { $0.source == .call && $0.speakerID != nil }.reduce(0) { $0 + $1.timedWords.count }
    }

    func decodeWindow(_ audio: MeetingAudioWindow, at frame: Int, finishing: Bool, final: Bool) throws -> Int {
      let started = ContinuousClock.now
      // Replay polls run back to back in one actor job. Release temporary
      // Core ML buffers after each pass as the desktop does between polls.
      let update = try autoreleasepool { try decode(audio, finishing, final) }
      inferenceTime += started.duration(to: .now)
      if update.enhancedMicrophone { neuralEchoPasses += 1 }
      let consumed = update.consumedFrames
      guard (0...audio.frameCount).contains(consumed), !finishing || consumed > 0 else {
        throw DictationError.processingFailed("The meeting decoder could not drain the replay audio.")
      }
      applySpeakerRevisions(update.speakerRevisions)
      if firstTextSeconds == nil, !update.lines.isEmpty { firstTextSeconds = Self.seconds(frame) }
      if consumed > 0 {
        previousPreview = []
        let boundary = max(audio.captureStartSample, audio.bufferStartSample + consumed)
        boundaries.append(Self.seconds(boundary))
        labeledWordsAtCommit += labeledRemoteWords(in: update.lines)
        lines.append(contentsOf: update.lines)
      } else {
        previewPasses += 1
        let preview = update.lines.map(\.formattedText)
        if !previousPreview.isEmpty, preview != previousPreview { previewRevisions += 1 }
        previousPreview = preview
      }
      return consumed
    }

    for (index, segment) in segments.enumerated() {
      if index > 0 {
        previousPreview = []
        onPause()
      }
      // The first received packet defines the production buffer's origin.
      // Keep that packet at its absolute file position even after a leading gap.
      let first = tracks.map { $0.firstAvailableFrame(in: segment) }.min() ?? segment.upperBound
      var cursor = first
      var buffer = MeetingAudioBuffer(startingAtSample: first, measuresCoverage: refine != nil)
      var previousRevision: UInt?
      while cursor < segment.upperBound {
        let poll = cursor + min(Self.pollFrames, segment.upperBound - cursor)
        while cursor < poll {
          try Task.checkCancellation()
          let end = cursor + min(Self.packetFrames, poll - cursor)
          for track in tracks { try track.feed(cursor..<end, into: &buffer) }
          guard !buffer.exceededCapacity else {
            throw DictationError.processingFailed("Replay exceeded the meeting capture buffer capacity.")
          }
          cursor = end
        }
        // A scheduled pause or Stop drains the pending samples instead of
        // previewing them again when it coincides with a poll.
        if cursor < segment.upperBound {
          let audio = buffer.snapshot(finishing: false)
          if audio.frameCount > 0, audio.revision != previousRevision {
            previousRevision = audio.revision
            let consumed = try decodeWindow(audio, at: cursor, finishing: false, final: false)
            buffer.consume(consumed)
          }
        }
      }

      var audio = buffer.snapshot(finishing: true)
      while audio.frameCount > 0 {
        try Task.checkCancellation()
        let final = index == segments.count - 1 && audio.endSample == buffer.endSample
        let consumed = try decodeWindow(audio, at: cursor, finishing: true, final: final)
        buffer.consume(consumed)
        audio = buffer.snapshot(finishing: true)
      }
    }

    let stopStarted = ContinuousClock.now
    let finalRevisions = try autoreleasepool { try onStop() }
    inferenceTime += stopStarted.duration(to: .now)
    applySpeakerRevisions(finalRevisions)
    let refinement: MeetingQualityReplay.Refinement?
    if let refine {
      let started = ContinuousClock.now
      let refined = try refine(lines)
      refinement = MeetingQualityReplay.Refinement(
        changed: lines != refined, seconds: Self.seconds(started.duration(to: .now)))
      lines = refined
    } else {
      refinement = nil
    }
    let turns = lines.map { line in
      MeetingQualityReplay.Turn(source: line.source.replayKey, text: line.text,
        start: Self.seconds(line.startSample), end: Self.seconds(line.endSample),
        speaker: line.speakerLabel, speakerID: line.speakerID, words: line.timedWords)
    }
    let speakerCoverage = MeetingQualityReplay.SpeakerCoverage(
      remoteWords: lines.lazy.filter { $0.source == .call }.reduce(0) { $0 + $1.timedWords.count },
      labeledWordsAtCommit: labeledWordsAtCommit, labeledWordsAtStop: labeledRemoteWords(in: lines),
      revisions: speakerRevisions)
    let coverage = Dictionary(uniqueKeysWithValues: tracks.map { ($0.source.replayKey, $0.coverage) })
    return MeetingQualityReplay.Result(turns: turns, durationSeconds: Self.seconds(frameCount),
      commitSeconds: boundaries, previewPasses: previewPasses, previewRevisions: previewRevisions,
      firstTextSeconds: firstTextSeconds, inferenceSeconds: Self.seconds(inferenceTime),
      neuralEchoPasses: neuralEchoPasses, coverage: coverage, speakerCoverage: speakerCoverage,
      refinement: refinement)
  }

  private static func frame(for seconds: Double) throws -> Int {
    guard seconds.isFinite, seconds >= 0, let frame = Int(exactly: (seconds * Double(rate)).rounded()) else {
      throw DictationError.invalidAudio("Replay times must be finite, nonnegative seconds.")
    }
    return frame
  }

  private static func seconds(_ frames: Int) -> Double {
    Double(frames) / Double(rate)
  }

  private static func seconds(_ duration: Duration) -> Double {
    let elapsed = duration.components
    return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
  }

  private final class Track {
    let source: MeetingAudioSource
    let frameCount: Int
    var gaps: [Range<Int>] = []
    private let file: AVAudioFile
    private let pcm: AVAudioPCMBuffer
    private var nextGap = 0
    private var receivedSamples = 0
    private var clippedSamples = 0
    private var energy = 0.0

    init(url: URL, source: MeetingAudioSource) throws {
      guard url.isFileURL, ["wav", "wave"].contains(url.pathExtension.lowercased()) else {
        throw DictationError.invalidAudio("A replay track must be a local WAV file.")
      }
      let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
      let format = file.processingFormat
      guard file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM,
        format.sampleRate == Double(rate), format.channelCount == 1,
        let frameCount = Int(exactly: file.length), frameCount > 0,
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(packetFrames))
      else { throw DictationError.invalidAudio("The replay track must be nonempty 16 kHz mono PCM WAV.") }
      self.source = source
      self.frameCount = frameCount
      self.file = file
      self.pcm = pcm
    }

    var coverage: MeetingQualityReplay.TrackCoverage {
      let power = receivedSamples > 0 ? energy / Double(receivedSamples) : 0
      return MeetingQualityReplay.TrackCoverage(receivedSamples: receivedSamples,
        missingSamples: frameCount - receivedSamples, clippedSamples: clippedSamples,
        rmsDBFS: power > 0 ? 10 * log10(power) : nil)
    }

    func firstAvailableFrame(in segment: Range<Int>) -> Int {
      var cursor = segment.lowerBound
      for gap in gaps.dropFirst(nextGap) {
        if gap.lowerBound > cursor { break }
        cursor = min(segment.upperBound, max(cursor, gap.upperBound))
      }
      return cursor
    }

    func feed(_ packet: Range<Int>, into buffer: inout MeetingAudioBuffer) throws {
      var cursor = packet.lowerBound
      while cursor < packet.upperBound {
        while nextGap < gaps.count, gaps[nextGap].upperBound <= cursor { nextGap += 1 }
        let gap = nextGap < gaps.count ? gaps[nextGap] : nil
        if let gap, gap.contains(cursor) {
          cursor = min(gap.upperBound, packet.upperBound)
          continue
        }
        let end = min(gap?.lowerBound ?? packet.upperBound, packet.upperBound)
        try append(cursor..<end, into: &buffer)
        cursor = end
      }
    }

    private func append(_ range: Range<Int>, into buffer: inout MeetingAudioBuffer) throws {
      if file.framePosition != AVAudioFramePosition(range.lowerBound) {
        file.framePosition = AVAudioFramePosition(range.lowerBound)
      }
      try file.read(into: pcm, frameCount: AVAudioFrameCount(range.count))
      guard pcm.frameLength == AVAudioFrameCount(range.count), let channel = pcm.floatChannelData?[0] else {
        throw DictationError.invalidAudio("A replay track ended before its declared length.")
      }
      let samples = UnsafeBufferPointer(start: channel, count: range.count)
      for sample in samples {
        guard sample.isFinite else { throw DictationError.invalidAudio("A replay track contains nonfinite audio.") }
        if abs(sample) >= 0.999 { clippedSamples += 1 }
        energy += Double(sample) * Double(sample)
      }
      receivedSamples += samples.count
      let timestamp = CMTime(value: Int64(range.lowerBound), timescale: Int32(rate))
      buffer.append(samples, from: source, at: timestamp)
    }
  }
}

private extension MeetingAudioSource {
  var replayKey: String {
    switch self {
    case .call: return "call"
    case .microphone: return "microphone"
    }
  }
}
