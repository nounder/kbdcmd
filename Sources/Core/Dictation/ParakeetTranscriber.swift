import Accelerate
@preconcurrency import CoreML
import Foundation

public struct MeetingTranscriptUpdate: Sendable {
  public let lines: [MeetingTranscriptLine]
  public let consumedFrames: Int
  public let speakerRevisions: [MeetingTranscriptRevision]
  let enhancedMicrophone: Bool

  init(
    lines: [MeetingTranscriptLine], consumedFrames: Int, enhancedMicrophone: Bool = false,
    speakerRevisions: [MeetingTranscriptRevision] = []
  ) {
    self.lines = lines
    self.consumedFrames = consumedFrames
    self.enhancedMicrophone = enhancedMicrophone
    self.speakerRevisions = speakerRevisions
  }
}

public actor ParakeetTranscriber {
  public static let shared = ParakeetTranscriber(meetingModels: MeetingModelLifecycle(status: .shared))

  private struct TunedMeetingSpeech {
    let models: ParakeetModels
    let workload: ModelHardwareBenchmark.Workload
    let policy: ModelHardwareBenchmark.Policy
  }

  private var models: ParakeetModels?
  private var tunedMeetingSpeech: TunedMeetingSpeech?
  private var meetingWorkload: ModelHardwareBenchmark.Workload?
  private var meetingPolicy: ModelHardwareBenchmark.Policy = .standard
  private let decoder = TdtDecoder()
  private var hotwordBias: TdtHotwordBias?
  private var sessionActive = false
  private var meetingActive = false
  private var meetingEchoFilter = MeetingTranscriptEchoFilter()
  private var meetingChunkContext = MeetingChunkContext()
  private var meetingProcessing: MeetingProcessing?
  let meetingModels: MeetingModelLifecycle
  private var idleUnloadTask: Task<Void, Never>?
  private var isInUse: Bool { sessionActive || meetingActive }

  private init(meetingModels: MeetingModelLifecycle) {
    self.meetingModels = meetingModels
  }

  init(meetingModelCache: URL? = nil, meetingPrepare: MeetingModelPreparation? = nil) {
    self.meetingModels = MeetingModelLifecycle(cache: meetingModelCache, prepare: meetingPrepare)
  }

  init(benchmarkSpeech: ParakeetModels, optionals: [MeetingOptionalModel: MeetingModelLifecycle.LoadedModel]) {
    self.models = benchmarkSpeech
    self.meetingModels = MeetingModelLifecycle(loaded: optionals)
    self.meetingActive = true
  }

  public func prepare(
    precision: ParakeetEncoderPrecision = .int8, meetingOptions: MeetingProcessingOptions? = nil
  ) throws {
    if let meetingOptions {
      let workload = ModelHardwareBenchmark.Workload(precision: precision, options: meetingOptions)
      let resuming = meetingProcessing != nil && meetingWorkload == workload
      let desired = resuming ? meetingPolicy : ModelHardwareProfileStore.result(for: workload)?.policy ?? .standard
      meetingWorkload = workload
      if desired != .standard,
        let changes = meetingModels.modelsRequiringPolicyChange(to: desired, for: workload),
        try prepareTunedMeetingSpeech(workload, policy: desired)
      {
        for model in changes { unloadMeetingModel(model) }
        meetingPolicy = desired
        scheduleIdleUnload()
        return
      }
      if let changes = meetingModels.modelsRequiringPolicyChange(to: .standard, for: workload) {
        for model in changes { unloadMeetingModel(model) }
      }
      meetingPolicy = .standard
    }
    guard models == nil else {
      scheduleIdleUnload()
      return
    }
    let directory = ModelDownloader.modelsDirectory()
    guard ModelDownloader.modelsPresent(precision: precision) else {
      DictationModelStatus.shared.set(tunedMeetingSpeech == nil ? .notDownloaded : .loaded)
      throw DictationError.modelsMissing(
        "run `kbdcmd dictation download` first (expected in \(directory.path))")
    }
    DictationModelStatus.shared.set(.checkingFiles)
    do {
      models = try ParakeetModels.load(from: directory, precision: precision) {
        DictationModelStatus.shared.set(.loading)
      }
      configureSavedHotwords()
      DictationModelStatus.shared.set(.loaded)
      scheduleIdleUnload()
    } catch DictationError.modelIntegrityFailed(let detail) {
      ModelDownloader.discardCompletionMarker(for: precision)
      DictationModelStatus.shared.set(tunedMeetingSpeech == nil ? .notDownloaded : .loaded)
      throw DictationError.modelIntegrityFailed(detail)
    } catch {
      DictationModelStatus.shared.set(tunedMeetingSpeech == nil ? .notLoaded : .loaded)
      throw error
    }
  }

  private func prepareTunedMeetingSpeech(
    _ workload: ModelHardwareBenchmark.Workload, policy: ModelHardwareBenchmark.Policy
  ) throws -> Bool {
    if let tunedMeetingSpeech, tunedMeetingSpeech.workload == workload, tunedMeetingSpeech.policy == policy {
      return true
    }
    guard ModelDownloader.modelsPresent(precision: workload.precision) else { return false }
    DictationModelStatus.shared.set(.checkingFiles)
    do {
      let loaded = try ParakeetModels.load(
        from: ModelDownloader.modelsDirectory(), precision: workload.precision, policy: policy
      ) {
        DictationModelStatus.shared.set(.loading)
      }
      tunedMeetingSpeech = TunedMeetingSpeech(models: loaded, workload: workload, policy: policy)
      configureSavedHotwords()
      DictationModelStatus.shared.set(.loaded)
      return true
    } catch {
      DictationModelStatus.shared.set(models != nil || tunedMeetingSpeech != nil ? .loaded : .notLoaded)
      try Task.checkCancellation()
      debugLog("Could not load the measured meeting compute policy: \(error)")
      return false
    }
  }

  var isIdleForHardwareBenchmark: Bool {
    !isInUse && meetingProcessing == nil && !meetingModels.isManagingModels
  }

  func computePolicy(for model: MeetingOptionalModel) -> ModelHardwareBenchmark.Policy {
    guard meetingActive, meetingWorkload?.optionalModels.contains(model) == true else { return .standard }
    return meetingPolicy
  }

  private func configureSavedHotwords() {
    do {
      try setHotwords(DictationSettings.hotwords, boost: DictationSettings.hotwordBoost)
    } catch {
      // Invalid saved phrases must not prevent the speech model from loading.
      hotwordBias = nil
    }
  }

  public var isPrepared: Bool { models != nil }

  public func deleteDownloadedModels() async throws {
    try await ModelDownloader.shared.deleteModels()
  }

  func removeDownloadedDictationModels() throws {
    guard !isInUse else {
      throw DictationError.processingFailed("finish transcription before deleting the model")
    }
    _ = unloadIfIdle()
    DictationModelStatus.shared.set(.deleting)
    defer {
      let isDownloaded = ModelDownloader.modelsPresent(precision: DictationSettings.encoderPrecision)
      DictationModelStatus.shared.set(isDownloaded ? .notLoaded : .notDownloaded)
    }
    let directory = ModelDownloader.modelsDirectory()
    try ParakeetModelCache.deleteSnapshots {
      if FileManager.default.fileExists(atPath: directory.path) {
        try ParakeetModelCache.requireDirectory(directory)
        try FileManager.default.removeItem(at: directory)
      }
    }
  }

  public func setSessionActive(_ active: Bool) {
    sessionActive = active
    DictationModelStatus.shared.setInUse(isInUse)
    scheduleIdleUnload()
  }

  public func setMeetingActive(_ active: Bool) {
    if meetingActive != active { resetMeetingDecodeContext() }
    meetingActive = active
    DictationModelStatus.shared.setInUse(isInUse)
    scheduleIdleUnload()
  }

  public func prepareMeetingProcessing(_ options: MeetingProcessingOptions, sessionID: UUID) async throws
    -> MeetingProcessingOptions
  {
    let processing = MeetingProcessing(sessionID: sessionID)
    meetingProcessing = processing
    reserveMeetingModels(options)
    var succeeded = false
    defer {
      if !succeeded, meetingProcessing === processing {
        endMeetingProcessing(sessionID: sessionID)
      }
    }

    if options.contains(.neuralEcho) {
      do {
        try await loadMeetingModel(.neuralEcho)
        try Task.checkCancellation()
        guard meetingProcessing === processing else { throw CancellationError() }
        if case .echo(let echo) = meetingModels.loaded[.neuralEcho] { processing.echo = echo }
      } catch {
        if Task.isCancelled || meetingProcessing !== processing { throw CancellationError() }
        debugLog("Could not prepare meeting neural echo cleanup: \(error)")
      }
    }
    if options.contains(.speakerLabels) {
      do {
        try await loadMeetingModel(.speakerDiarization)
        try Task.checkCancellation()
        guard meetingProcessing === processing else { throw CancellationError() }
        if case .diarization(let model) = meetingModels.loaded[.speakerDiarization] {
          processing.diarizer = try MeetingSpeakerDiarizer(model: model)
        }
      } catch {
        if Task.isCancelled || meetingProcessing !== processing { throw CancellationError() }
        debugLog("Could not prepare meeting speaker labels: \(error)")
      }
    }
    try Task.checkCancellation()
    reserveMeetingModels(processing.options)
    succeeded = true
    return processing.options
  }

  public func meetingProcessingOptions(for sessionID: UUID) -> MeetingProcessingOptions {
    guard let meetingProcessing, meetingProcessing.sessionID == sessionID else { return [] }
    return meetingProcessing.options
  }

  public func finishMeetingSpeakerLabels(sessionID: UUID) -> [MeetingTranscriptRevision] {
    guard let meetingProcessing, meetingProcessing.sessionID == sessionID else { return [] }
    try? meetingProcessing.finishSpeakerTimeline()
    return meetingProcessing.resolveSpeakerLabels(normalize: Self.normalized)
  }

  public func endMeetingProcessing(sessionID: UUID) {
    guard meetingProcessing?.sessionID == sessionID else { return }
    meetingProcessing = nil
    reserveMeetingModels([])
  }

  public func updateUnloadDelay() {
    scheduleIdleUnload()
  }

  private func scheduleIdleUnload() {
    idleUnloadTask?.cancel()
    idleUnloadTask = nil
    guard models != nil || tunedMeetingSpeech != nil, !isInUse else { return }
    let delay = DictationSettings.modelUnloadDelay.rawValue
    guard delay >= 0 else { return }
    idleUnloadTask = Task { [weak self] in
      if delay > 0 {
        try? await Task.sleep(for: .seconds(delay))
      }
      guard !Task.isCancelled else { return }
      _ = await self?.unloadIfIdle()
    }
  }

  @discardableResult
  public func unloadIfIdle() -> Bool {
    guard models != nil || tunedMeetingSpeech != nil, !isInUse else { return false }
    idleUnloadTask?.cancel()
    idleUnloadTask = nil
    models = nil
    tunedMeetingSpeech = nil
    hotwordBias = nil
    previewPieces = []
    previewBoundary = 0
    DictationModelStatus.shared.set(.notLoaded)
    return true
  }

  /// Configures decoder-time contextual biasing for names, acronyms, and
  /// domain-specific phrases. `boost` is added to matching token logits; 4 is
  /// a useful starting point, while larger values increase false positives.
  /// Call this after `prepare`. Passing an empty array disables biasing.
  public func setHotwords(_ phrases: [String], boost: Float = 4) throws {
    try DictationSettings.validateHotwords(phrases)
    guard boost.isFinite, boost > 0 else {
      throw DictationError.processingFailed("Hotword boost must be a positive finite number")
    }
    guard let tokenizer = models?.tokenizer ?? tunedMeetingSpeech?.models.tokenizer else {
      throw DictationError.modelsMissing("prepare the transcriber before setting hotwords")
    }

    if phrases.isEmpty {
      hotwordBias = nil
      return
    }

    var sequences: [[Int]] = []
    var seen: Set<[Int]> = []
    for phrase in phrases {
      try Task.checkCancellation()
      guard let tokens = tokenizer.encodePhrase(phrase) else {
        throw DictationError.processingFailed(
          "Hotword cannot be represented by the Parakeet vocabulary: \(TerminalText.quoteField(phrase))")
      }
      if seen.insert(tokens).inserted {
        sequences.append(tokens)
      }
    }
    hotwordBias = TdtHotwordBias(tokenSequences: sequences, boost: boost)
  }

  public func clearHotwords() {
    hotwordBias = nil
  }

  public func warmUp() async throws {
    let silence = [Float](repeating: 0, count: ParakeetConstants.sampleRate)
    _ = try? await transcribe(silence)
  }

  public func transcribe(_ samples: [Float]) async throws -> String {
    defer { scheduleIdleUnload() }
    guard let models else {
      throw DictationError.modelsMissing("transcriber not prepared")
    }
    guard samples.count >= ParakeetConstants.minimumSamples else {
      return ""
    }

    // Each chunk is cut at a silence boundary and decoded as an independent
    // utterance: carrying LSTM state across a hard cut (without the reference
    // library's 2s overlap + dedup) corrupts text at the seam.
    var pieces: [String] = []
    var start = 0

    while start < samples.count {
      try Task.checkCancellation()
      let remaining = samples.count - start
      let isLast = remaining <= ParakeetConstants.maxModelSamples
      let end = isLast ? samples.count : start + silenceAlignedCut(samples, chunkStart: start)
      let text = try decodeUtterance(Array(samples[start..<end]), models: models)
      if !text.isEmpty {
        pieces.append(text)
      }
      start = end
    }

    return Self.normalized(pieces.joined(separator: " "))
  }

  public func transcribeFile(at url: URL) throws -> (text: String, audioSeconds: Double) {
    defer { scheduleIdleUnload() }
    guard let models else { throw DictationError.modelsMissing("transcriber not prepared") }
    let file = try DictationAudioFile(url: url)
    let transcriptLimit = 4 * 1024 * 1024
    var transcript = ""
    var audioFrames = 0.0
    var remaining: [Float] = []
    let window = ParakeetConstants.maxModelSamples
    remaining.reserveCapacity(window + Int(DictationAudioFile.chunkFrames))

    func decodePrefix(_ count: Int) throws {
      try Task.checkCancellation()
      let text = try decodeUtterance(Array(remaining.prefix(count)), models: models)
      if !text.isEmpty {
        let separator = transcript.isEmpty ? "" : " "
        guard text.utf8.count + separator.count <= transcriptLimit - transcript.utf8.count else {
          throw DictationError.invalidAudio("The transcript exceeds the output size limit.")
        }
        transcript += separator + text
      }
      remaining.removeFirst(count)
    }

    while let chunk = try file.next() {
      try Task.checkCancellation()
      audioFrames += Double(chunk.count)
      remaining.append(contentsOf: chunk)
      if remaining.count > window {
        try decodePrefix(silenceAlignedCut(remaining, chunkStart: 0))
      }
    }
    if !remaining.isEmpty, audioFrames >= Double(ParakeetConstants.minimumSamples) {
      try decodePrefix(remaining.count)
    }
    return (Self.normalized(transcript), audioFrames / Double(ParakeetConstants.sampleRate))
  }

  private func decodeUtterance(_ samples: [Float], models: ParakeetModels) throws -> String {
    var state = try TdtDecoderState()
    let hypothesis = try decodeChunk(samples, models: models, state: &state, isLastChunk: true)
    return models.tokenizer.decode(hypothesis.ySequence)
  }

  static func normalized(_ text: String) -> String {
    guard DictationSettings.inverseTextNormalization else { return text }
    return InverseTextNormalizer.normalize(text)
  }

  public func transcribeMeetingAudio(
    _ audio: MeetingAudioWindow, finishing: Bool, preferredEchoDelaySamples: Int? = nil,
    processingSessionID: UUID? = nil, allowNeuralEcho: Bool = true, finishSpeakerTimeline: Bool = false,
    refinementAudio: MeetingRefinementAudio? = nil
  ) throws -> MeetingTranscriptUpdate {
    try decodeMeetingAudio(
      audio, finishing: finishing, preferredEchoDelaySamples: preferredEchoDelaySamples,
      processingSessionID: processingSessionID, allowNeuralEcho: allowNeuralEcho,
      finishSpeakerTimeline: finishSpeakerTimeline, refinementAudio: refinementAudio)
  }

  public func refineMeetingTranscript(
    _ lines: [MeetingTranscriptLine], using audio: MeetingRefinementAudio,
    precision: ParakeetEncoderPrecision, processing: MeetingProcessingOptions
  ) throws -> [MeetingTranscriptLine] {
    try Task.checkCancellation()
    guard audio.isAvailable else { throw DictationError.invalidAudio("Temporary meeting audio is unavailable.") }
    guard lines.count > 1, audio.boundaries().count > 1 else { return lines }
    setMeetingActive(true)
    defer { setMeetingActive(false) }
    if meetingSpeech == nil {
      try prepare(precision: precision, meetingOptions: processing)
    }
    return try refineMeetingAudio(lines, using: audio, normalize: Self.normalized)
  }

  private var meetingSpeech: ParakeetModels? {
    meetingPolicy == .standard ? models : tunedMeetingSpeech?.models
  }

  private func refineMeetingAudio(
    _ lines: [MeetingTranscriptLine], using audio: MeetingRefinementAudio, normalize: (String) -> String
  ) throws -> [MeetingTranscriptLine] {
    guard audio.isAvailable else { throw DictationError.invalidAudio("Temporary meeting audio is unavailable.") }
    guard let speech = meetingSpeech else { throw DictationError.modelsMissing("transcriber not prepared") }
    return try MeetingTranscriptRefinement.refine(
      lines, boundaries: audio.boundaries(), read: audio.read(source:range:),
      decode: { source, samples, startSample in
        try autoreleasepool {
          try Task.checkCancellation()
          var state = try TdtDecoderState()
          let hypothesis = try decodeChunk(samples, models: speech, state: &state, isLastChunk: true)
          let window = MeetingAudioWindow(tracks: [:], playbackHistory: [], microphoneHistory: [],
            coverage: [:], captureStartSample: startSample, bufferStartSample: startSample,
            frameCount: samples.count, revision: 0)
          return MeetingTranscriptLine.lines(
            from: hypothesis, source: source, tokenizer: speech.tokenizer, normalize: normalize
          ).map { $0.timed(in: window) }
        }
      }, normalize: normalize)
  }

  private func decodeMeetingAudio(
    _ audio: MeetingAudioWindow, finishing: Bool, preferredEchoDelaySamples: Int?,
    processingSessionID: UUID?, allowNeuralEcho: Bool, finishSpeakerTimeline: Bool,
    acousticEchoEvidence: Bool = true, chunkContext: Bool = true,
    refinementAudio: MeetingRefinementAudio? = nil,
    normalize: (String) -> String = ParakeetTranscriber.normalized
  ) throws -> MeetingTranscriptUpdate {
    defer { scheduleIdleUnload() }
    guard let speech = meetingSpeech else {
      throw DictationError.modelsMissing("transcriber not prepared")
    }

    try Task.checkCancellation()
    let processing = meetingProcessing.flatMap { $0.sessionID == processingSessionID ? $0 : nil }
    // The diarizer can use playback that is too short to decode as a new ASR chunk.
    try processing?.receivePlayback(audio, finished: finishSpeakerTimeline)
    guard audio.frameCount >= ParakeetConstants.minimumSamples else {
      let revisions = processing?.resolveSpeakerLabels(normalize: normalize) ?? []
      return MeetingTranscriptUpdate(
        lines: [], consumedFrames: finishing ? audio.frameCount : 0, speakerRevisions: revisions)
    }
    var tracks = audio.tracks
    var enhancedMicrophone = false
    if let microphone = tracks[.microphone], let playback = tracks[.call] {
      let enhanced = allowNeuralEcho
        ? try processing?.cleanMicrophone(audio, preferredDelaySamples: preferredEchoDelaySamples)
        : nil
      enhancedMicrophone = enhanced != nil
      tracks[.microphone] = enhanced ?? MeetingEchoSuppressor.suppress(
        microphone[...], playback: playback, history: audio.playbackHistory,
        microphoneHistory: audio.microphoneHistory, preferredDelaySamples: preferredEchoDelaySamples)
    }
    let activeTracks = MeetingAudioSource.allCases.compactMap { tracks[$0] }
    guard let primary = activeTracks.first else {
      let revisions = processing?.resolveSpeakerLabels(normalize: normalize) ?? []
      return MeetingTranscriptUpdate(lines: [], consumedFrames: finishing ? audio.frameCount : 0,
        enhancedMicrophone: enhancedMicrophone, speakerRevisions: revisions)
    }
    let (cut, committed) = meetingChunkEnd(
      primary, otherTrack: activeTracks.dropFirst().first ?? [], finishing: finishing, chunkContext: chunkContext)

    var lines: [MeetingTranscriptLine] = []
    var lookahead: [MeetingAudioSource: [MeetingChunkContext.LookaheadWord]] = [:]
    for source in MeetingAudioSource.allCases {
      try Task.checkCancellation()
      guard let track = tracks[source], track.prefix(cut).contains(where: { abs($0) > 0.000_01 })
      else { continue }
      let window = chunkContext
        ? meetingChunkContext.decodeWindow(track, source: source, startSample: audio.bufferStartSample, cut: cut)
        : nil
      var state = try TdtDecoderState()
      let hypothesis = try decodeChunk(
        window?.samples ?? Array(track.prefix(cut)), models: speech, state: &state, isLastChunk: true)
      let decoded = MeetingTranscriptLine.lines(
        from: hypothesis, source: source, tokenizer: speech.tokenizer, normalize: normalize)
      guard let window else {
        lines += decoded
        continue
      }
      var owned = window.ownedLines(decoded, normalize: normalize)
      if committed {
        lookahead[source] = window.lookaheadWords(in: decoded)
        if window.needsPrefixRecovery(owned) {
          do {
            try Task.checkCancellation()
            var isolatedState = try TdtDecoderState()
            let isolated = try decodeChunk(Array(track.prefix(cut)), models: speech, state: &isolatedState, isLastChunk: true)
            let isolatedLines = MeetingTranscriptLine.lines(
              from: isolated, source: source, tokenizer: speech.tokenizer, normalize: normalize)
            owned = window.recoveringPrefix(from: isolatedLines, before: owned, normalize: normalize)
          } catch {
            try Task.checkCancellation()
            debugLog("Could not check the start of the meeting chunk: \(error)")
          }
        }
      }
      lines += owned
    }
    let committedFrames = committed && meetingActive ? cut / ParakeetConstants.samplesPerEncoderFrame : 0
    // LocalVQE already separates near-end speech. The residual checks below
    // are calibrated for the standard canceller's waveform.
    let evidence = acousticEchoEvidence && !enhancedMicrophone ? tracks[.microphone].map {
      MeetingEchoEvidence(audio: audio, cleanedMicrophone: $0, preferredDelaySamples: preferredEchoDelaySamples)
    } : nil
    let filtered = meetingEchoFilter.removeEcho(
      from: lines, startingAt: audio.firstEncoderFrame, committedFrames: committedFrames,
      evidence: evidence, normalize: normalize)
    try Task.checkCancellation()
    if chunkContext && committed {
      meetingChunkContext.commit(tracks, startSample: audio.bufferStartSample, cut: cut, lines: filtered, lookahead: lookahead)
    }
    if committed, let refinementAudio, audio.bufferStartSample < MeetingRefinementAudio.maximumSamples,
      refinementAudio.isAvailable
    {
      let retainedFrames = min(cut, MeetingRefinementAudio.maximumSamples - audio.bufferStartSample)
      do {
        let coveredTracks = tracks.filter { audio.coverage[$0.key]?.gapFrames(through: retainedFrames) == 0 }
        try refinementAudio.append(tracks: coveredTracks, startSample: audio.bufferStartSample,
          frameCount: retainedFrames, captureStartSample: audio.captureStartSample)
      } catch {
        refinementAudio.close()
        debugLog("Meeting refinement audio became unavailable: \(error)")
      }
    }
    let endSample = max(audio.captureStartSample, MeetingAudioBuffer.advance(audio.bufferStartSample, by: cut))
    let timedLines = filtered.map { $0.timed(in: audio, through: endSample) }
    let turns = processing?.render(timedLines, committed: committed, normalize: normalize)
      ?? MeetingTranscriptLine.chronological(timedLines)
    let revisions = processing?.resolveSpeakerLabels(normalize: normalize) ?? []
    return MeetingTranscriptUpdate(lines: turns, consumedFrames: committed ? cut : 0,
      enhancedMicrophone: enhancedMicrophone, speakerRevisions: revisions)
  }

  func runBenchmarkReplay(
    _ audio: MeetingAudioWindow, options: MeetingProcessingOptions
  ) throws -> [MeetingTranscriptLine] {
    let processing = try beginReplay()
    defer { meetingProcessing = nil }
    let result = try decodeMeetingAudio(
      audio, finishing: true, preferredEchoDelaySamples: nil, processingSessionID: processing.sessionID,
      allowNeuralEcho: true, finishSpeakerTimeline: true)
    guard processing.options == options, !options.contains(.neuralEcho) || result.enhancedMicrophone else {
      throw DictationError.processingFailed("The selected meeting models could not process the replay.")
    }
    return result.lines
  }

  // Echo setup uses a temporary transcriber with only the models for this test.
  // Each window represents a complete, prompted stage on the original timeline.
  func runEchoCalibration(
    _ windows: [MeetingAudioWindow], strategy: MeetingEchoCalibration.Strategy, preferredDelaySamples: Int?
  ) throws -> [[MeetingTranscriptLine]] {
    let processing = try beginReplay()
    defer { meetingProcessing = nil }
    let neural = strategy == .neural
    return try windows.enumerated().map { index, window in
      let result = try autoreleasepool {
        try decodeMeetingAudio(window, finishing: true, preferredEchoDelaySamples: preferredDelaySamples,
          processingSessionID: processing.sessionID, allowNeuralEcho: neural, finishSpeakerTimeline: false,
          chunkContext: false, normalize: InverseTextNormalizer.normalize)
      }
      // The tail can be silent on the render track, at which point the live
      // path also falls back to standard cleanup. The first two stages must
      // exercise the requested filter.
      guard result.consumedFrames == window.frameCount,
        !neural || (index == windows.count - 1 ? processing.echo != nil : result.enhancedMicrophone)
      else { throw DictationError.processingFailed("The selected echo filter could not process the test audio.") }
      return result.lines
    }
  }

  func runQualityReplay(
    _ audio: MeetingQualityReplayAudio, options: MeetingProcessingOptions, preferredEchoDelaySamples: Int?,
    acousticEchoEvidence: Bool, chunkContext: Bool, refineAfterStop: Bool
  ) throws -> MeetingQualityReplay.Result {
    let refinementAudio = refineAfterStop ? try MeetingRefinementAudio() : nil
    let processing = try beginReplay()
    defer {
      refinementAudio?.close()
      meetingProcessing = nil
    }
    let refine: (([MeetingTranscriptLine]) throws -> [MeetingTranscriptLine])? = refinementAudio.map { scratch in
      { lines in try self.refineMeetingAudio(lines, using: scratch, normalize: InverseTextNormalizer.normalize) }
    }
    return try audio.run(decode: { window, finishing, final in
      let update = try decodeMeetingAudio(window, finishing: finishing, preferredEchoDelaySamples: preferredEchoDelaySamples,
        processingSessionID: processing.sessionID, allowNeuralEcho: true, finishSpeakerTimeline: final,
        acousticEchoEvidence: acousticEchoEvidence, chunkContext: chunkContext,
        refinementAudio: refinementAudio, normalize: InverseTextNormalizer.normalize)
      guard processing.options == options else {
        throw DictationError.processingFailed("An optional meeting model failed during replay.")
      }
      return update
    }, onPause: {
      // The desktop resets decode history on Pause/Resume but keeps the diarizer.
      resetMeetingDecodeContext()
    }, onStop: {
      try processing.finishSpeakerTimeline()
      guard processing.options == options else {
        throw DictationError.processingFailed("An optional meeting model failed during replay.")
      }
      return processing.resolveSpeakerLabels(normalize: InverseTextNormalizer.normalize)
    }, refine: refine)
  }

  private func beginReplay() throws -> MeetingProcessing {
    let processing = MeetingProcessing(sessionID: UUID())
    if case .echo(let echo) = meetingModels.loaded[.neuralEcho] { processing.echo = echo }
    if case .diarization(let diarizer) = meetingModels.loaded[.speakerDiarization] {
      processing.diarizer = try MeetingSpeakerDiarizer(model: diarizer)
    }
    meetingProcessing = processing
    resetMeetingDecodeContext()
    return processing
  }

  private func resetMeetingDecodeContext() {
    meetingEchoFilter = MeetingTranscriptEchoFilter()
    meetingChunkContext = MeetingChunkContext()
  }

  private func meetingChunkEnd(
    _ samples: [Float], otherTrack: [Float], finishing: Bool, chunkContext: Bool
  ) -> (cut: Int, committed: Bool) {
    let preferred = 8 * ParakeetConstants.sampleRate
    let maximum = 10 * ParakeetConstants.sampleRate
    if finishing && samples.count <= maximum { return (samples.count, true) }
    guard samples.count >= preferred else { return (samples.count, false) }

    let preferredCut = silenceAlignedCut(samples, chunkStart: 0, windowSize: preferred, otherTrack: otherTrack)
    let cut: Int
    if isQuiet(around: preferredCut, in: samples) && isQuiet(around: preferredCut, in: otherTrack) {
      cut = preferredCut
    } else {
      // Keep the preview while looking for a shared pause in a larger window.
      guard samples.count >= maximum else { return (samples.count, false) }
      cut = silenceAlignedCut(samples, chunkStart: 0, windowSize: maximum, otherTrack: otherTrack)
    }
    if chunkContext && !finishing && samples.count - cut < MeetingChunkContext.rightContextSamples,
      MeetingChunkContext.speechContinues(samples, at: cut) || MeetingChunkContext.speechContinues(otherTrack, at: cut)
    {
      return (samples.count, false)
    }
    return (cut, true)
  }

  private func isQuiet(around cut: Int, in samples: [Float]) -> Bool {
    guard !samples.isEmpty else { return true }
    let frame = ParakeetConstants.samplesPerEncoderFrame
    let start = max(0, cut - frame)
    let end = min(samples.count, cut + frame)
    return samples.withUnsafeBufferPointer { audio in
      var nearby: Float = 0
      var overall: Float = 0
      vDSP_rmsqv(audio.baseAddress! + start, 1, &nearby, vDSP_Length(end - start))
      vDSP_rmsqv(audio.baseAddress!, 1, &overall, vDSP_Length(end))
      return nearby <= max(0.004, overall * 0.3)
    }
  }

  public struct PreviewUpdate: Sendable {
    public let committed: String
    public let volatile: String
  }

  private var previewPieces: [String] = []
  private var previewBoundary = 0
  private var activePreviewGeneration: UInt?

  func beginPreviewSession(generation: UInt) throws {
    try Task.checkCancellation()
    activePreviewGeneration = generation
    previewPieces = []
    previewBoundary = 0
  }

  func discardPreviewSession(generation: UInt) {
    guard activePreviewGeneration == generation else { return }
    activePreviewGeneration = nil
    previewPieces = []
    previewBoundary = 0
  }

  // Live-preview pass for toggle mode: decode the uncommitted tail with fresh
  // state; once the tail outgrows ~12 s, commit it at a silence boundary so
  // each preview pass stays bounded.
  func previewUpdate(samples: [Float], generation: UInt) async throws -> PreviewUpdate {
    defer { scheduleIdleUnload() }
    try Task.checkCancellation()
    guard activePreviewGeneration == generation, samples.count >= previewBoundary else {
      throw CancellationError()
    }
    guard let models else {
      throw DictationError.modelsMissing("transcriber not prepared")
    }

    let commitThreshold = 12 * ParakeetConstants.sampleRate
    while samples.count - previewBoundary > commitThreshold {
      try Task.checkCancellation()
      let cut = previewBoundary + silenceAlignedCut(samples, chunkStart: previewBoundary)
      var state = try TdtDecoderState()
      let hypothesis = try decodeChunk(
        Array(samples[previewBoundary..<cut]), models: models, state: &state, isLastChunk: true)
      let text = models.tokenizer.decode(hypothesis.ySequence)
      if !text.isEmpty {
        previewPieces.append(text)
      }
      previewBoundary = cut
    }

    var volatileText = ""
    let tail = Array(samples[previewBoundary...])
    if tail.count >= ParakeetConstants.minimumSamples {
      var state = try TdtDecoderState()
      let hypothesis = try decodeChunk(tail, models: models, state: &state, isLastChunk: true)
      volatileText = models.tokenizer.decode(hypothesis.ySequence)
    }

    return PreviewUpdate(
      committed: previewPieces.joined(separator: " "), volatile: volatileText)
  }

  // Final text for a toggle session: committed pieces plus a last decode of
  // the remaining tail, so the paste matches what the preview showed.
  func finishPreviewSession(samples: [Float], generation: UInt) async throws -> String {
    try Task.checkCancellation()
    guard activePreviewGeneration == generation else { return try await transcribe(samples) }
    guard models != nil else {
      throw DictationError.modelsMissing("transcriber not prepared")
    }
    let tail = Array(samples[min(previewBoundary, samples.count)...])
    var pieces = previewPieces.map { Self.normalized($0) }
    discardPreviewSession(generation: generation)
    if tail.count >= ParakeetConstants.minimumSamples {
      let text = try await transcribe(tail)
      if !text.isEmpty {
        pieces.append(text)
      }
    }
    return pieces.joined(separator: " ")
  }

  private func decodeChunk(
    _ chunk: [Float], models: ParakeetModels, state: inout TdtDecoderState, isLastChunk: Bool
  ) throws -> TdtHypothesis {
    let frameAligned = frameAlignedLength(chunk.count)
    let padded = pad(chunk, to: ParakeetConstants.maxModelSamples)

    let audioArray = try MLMultiArray(
      shape: [1, NSNumber(value: padded.count)], dataType: .float32)
    padded.withUnsafeBufferPointer { buffer in
      let dest = audioArray.dataPointer.bindMemory(to: Float.self, capacity: padded.count)
      memcpy(dest, buffer.baseAddress!, padded.count * MemoryLayout<Float>.stride)
    }
    let lengthArray = try MLMultiArray(shape: [1], dataType: .int32)
    lengthArray[0] = NSNumber(value: frameAligned)

    let preprocessorInput = try MLDictionaryFeatureProvider(dictionary: [
      "audio_signal": MLFeatureValue(multiArray: audioArray),
      "audio_length": MLFeatureValue(multiArray: lengthArray),
    ])
    let preprocessorOutput = try models.preprocessor.prediction(from: preprocessorInput)

    let encoderInput = try prepareEncoderInput(
      encoder: models.encoder, preprocessorOutput: preprocessorOutput,
      originalInput: preprocessorInput)
    let encoderOutput = try models.encoder.prediction(from: encoderInput)

    guard let encoderArray = encoderOutput.featureValue(for: "encoder")?.multiArrayValue,
      let encoderLength = encoderOutput.featureValue(for: "encoder_length")?.multiArrayValue
    else {
      throw DictationError.processingFailed("Missing encoder output")
    }

    return try decoder.decode(
      encoderOutput: encoderArray,
      encoderSequenceLength: encoderLength[0].intValue,
      actualAudioFrames: ParakeetConstants.encoderFrames(fromSamples: chunk.count),
      decoderModel: models.decoder,
      jointModel: models.joint,
      decoderState: &state,
      isLastChunk: isLastChunk,
      hotwordBias: hotwordBias
    )
  }

  private func prepareEncoderInput(
    encoder: MLModel, preprocessorOutput: MLFeatureProvider, originalInput: MLFeatureProvider
  ) throws -> MLFeatureProvider {
    let inputNames = encoder.modelDescription.inputDescriptionsByName.keys
    let missing = inputNames.filter { preprocessorOutput.featureValue(for: $0) == nil }
    if missing.isEmpty {
      return preprocessorOutput
    }

    var features: [String: MLFeatureValue] = [:]
    for name in inputNames {
      if let value = preprocessorOutput.featureValue(for: name) ?? originalInput.featureValue(for: name) {
        features[name] = value
      } else {
        let available = preprocessorOutput.featureNames.sorted().joined(separator: ", ")
        throw DictationError.processingFailed(
          "Missing encoder input \(name); preprocessor provides: \(available)")
      }
    }
    return try MLDictionaryFeatureProvider(dictionary: features)
  }

  // Cut long audio at the quietest 200 ms within the last 2 s of the window so
  // chunk boundaries fall in pauses rather than mid-word.
  private func silenceAlignedCut(
    _ samples: [Float], chunkStart: Int, windowSize: Int = ParakeetConstants.maxModelSamples,
    otherTrack: [Float] = []
  ) -> Int {
    let windowEnd = min(chunkStart + windowSize, samples.count)
    let searchSpan = 2 * ParakeetConstants.sampleRate
    let searchStart = max(windowEnd - searchSpan, chunkStart)
    let hop = ParakeetConstants.sampleRate / 50
    let quietSpan = ParakeetConstants.sampleRate / 5

    var bestOffset = windowEnd - chunkStart
    var bestEnergy = Float.greatestFiniteMagnitude
    var position = searchStart
    while position + quietSpan <= windowEnd {
      var energy: Float = 0
      samples.withUnsafeBufferPointer { buffer in
        vDSP_rmsqv(buffer.baseAddress! + position, 1, &energy, vDSP_Length(quietSpan))
      }
      if position + quietSpan <= otherTrack.count {
        var otherEnergy: Float = 0
        otherTrack.withUnsafeBufferPointer { buffer in
          vDSP_rmsqv(buffer.baseAddress! + position, 1, &otherEnergy, vDSP_Length(quietSpan))
        }
        energy += otherEnergy
      }
      if energy < bestEnergy {
        bestEnergy = energy
        bestOffset = position + quietSpan / 2 - chunkStart
      }
      position += hop
    }

    let aligned = bestOffset / ParakeetConstants.samplesPerEncoderFrame * ParakeetConstants.samplesPerEncoderFrame
    return max(aligned, ParakeetConstants.samplesPerEncoderFrame)
  }

  private func frameAlignedLength(_ length: Int) -> Int {
    let frame = ParakeetConstants.samplesPerEncoderFrame
    let aligned = (length + frame - 1) / frame * frame
    return min(aligned, ParakeetConstants.maxModelSamples)
  }

  private func pad(_ samples: [Float], to targetLength: Int) -> [Float] {
    guard samples.count < targetLength else { return samples }
    return samples + [Float](repeating: 0, count: targetLength - samples.count)
  }
}
