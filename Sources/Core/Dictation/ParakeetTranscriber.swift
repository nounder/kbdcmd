import Accelerate
@preconcurrency import CoreML
import Foundation

public actor ParakeetTranscriber {
  public static let shared = ParakeetTranscriber()

  private var models: ParakeetModels?
  private let decoder = TdtDecoder()
  private var hotwordBias: TdtHotwordBias?
  private var sessionActive = false
  private var meetingActive = false
  private var meetingEchoFilter = MeetingTranscriptEchoFilter()
  private var idleUnloadTask: Task<Void, Never>?
  private var isInUse: Bool { sessionActive || meetingActive }

  public func prepare(precision: ParakeetEncoderPrecision = .int8) throws {
    guard models == nil else {
      scheduleIdleUnload()
      return
    }
    let directory = ModelDownloader.modelsDirectory()
    guard ModelDownloader.modelsPresent(precision: precision) else {
      DictationModelStatus.shared.set(.notDownloaded)
      throw DictationError.modelsMissing(
        "run `kbdcmd dictation download` first (expected in \(directory.path))")
    }
    DictationModelStatus.shared.set(.checkingFiles)
    do {
      models = try ParakeetModels.load(from: directory, precision: precision) {
        DictationModelStatus.shared.set(.loading)
      }
      do {
        try setHotwords(DictationSettings.hotwords, boost: DictationSettings.hotwordBoost)
      } catch {
        // Invalid saved phrases must not prevent the speech model from loading.
        hotwordBias = nil
      }
      DictationModelStatus.shared.set(.loaded)
      scheduleIdleUnload()
    } catch DictationError.modelIntegrityFailed(let detail) {
      ModelDownloader.discardCompletionMarker(for: precision)
      DictationModelStatus.shared.set(.notDownloaded)
      throw DictationError.modelIntegrityFailed(detail)
    } catch {
      DictationModelStatus.shared.set(.notLoaded)
      throw error
    }
  }

  public var isPrepared: Bool { models != nil }

  public func deleteDownloadedModels() throws {
    guard !isInUse else {
      throw DictationError.processingFailed("finish transcription before deleting the model")
    }
    _ = unloadIfIdle()
    let directory = ModelDownloader.modelsDirectory()
    try ParakeetModelCache.deleteSnapshots {
      if FileManager.default.fileExists(atPath: directory.path) {
        try ParakeetModelCache.requireDirectory(directory)
        try FileManager.default.removeItem(at: directory)
      }
    }
    DictationModelStatus.shared.set(.notDownloaded)
  }

  public func setSessionActive(_ active: Bool) {
    sessionActive = active
    DictationModelStatus.shared.setInUse(isInUse)
    scheduleIdleUnload()
  }

  public func setMeetingActive(_ active: Bool) {
    if meetingActive != active { meetingEchoFilter = MeetingTranscriptEchoFilter() }
    meetingActive = active
    DictationModelStatus.shared.setInUse(isInUse)
    scheduleIdleUnload()
  }

  public func updateUnloadDelay() {
    scheduleIdleUnload()
  }

  private func scheduleIdleUnload() {
    idleUnloadTask?.cancel()
    idleUnloadTask = nil
    guard models != nil, !isInUse else { return }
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
    guard models != nil, !isInUse else { return false }
    idleUnloadTask?.cancel()
    idleUnloadTask = nil
    models = nil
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
    guard let tokenizer = models?.tokenizer else {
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
    _ audio: MeetingAudioWindow, finishing: Bool, preferredEchoDelaySamples: Int? = nil
  ) throws -> (lines: [MeetingTranscriptLine], consumedFrames: Int) {
    defer { scheduleIdleUnload() }
    guard let models else {
      throw DictationError.modelsMissing("transcriber not prepared")
    }

    guard audio.frameCount >= ParakeetConstants.minimumSamples else {
      return ([], finishing ? audio.frameCount : 0)
    }
    try Task.checkCancellation()
    var tracks = audio.tracks
    if let microphone = tracks[.microphone], let playback = tracks[.call] {
      tracks[.microphone] = MeetingEchoSuppressor.suppress(
        microphone[...], playback: playback, history: audio.playbackHistory,
        microphoneHistory: audio.microphoneHistory, preferredDelaySamples: preferredEchoDelaySamples)
    }
    let activeTracks = MeetingAudioSource.allCases.compactMap { tracks[$0] }
    guard let primary = activeTracks.first else { return ([], 0) }
    let (cut, committed) = meetingChunkEnd(
      primary, otherTrack: activeTracks.dropFirst().first ?? [], finishing: finishing)

    var lines: [MeetingTranscriptLine] = []
    for source in MeetingAudioSource.allCases {
      try Task.checkCancellation()
      guard let track = tracks[source]?.prefix(cut),
        track.contains(where: { abs($0) > 0.000_01 })
      else { continue }
      var state = try TdtDecoderState()
      let hypothesis = try decodeChunk(Array(track), models: models, state: &state, isLastChunk: true)
      lines += MeetingTranscriptLine.lines(from: hypothesis, source: source, tokenizer: models.tokenizer)
    }
    let committedFrames = committed && meetingActive ? cut / ParakeetConstants.samplesPerEncoderFrame : 0
    let filtered = meetingEchoFilter.removeEcho(
      from: lines, startingAt: audio.firstEncoderFrame, committedFrames: committedFrames)
    var turns = MeetingTranscriptLine.chronological(filtered)
    for index in turns.indices {
      turns[index].elapsedSample = audio.elapsedSample(atEncoderFrame: turns[index].encoderFrame)
      turns[index].words = []
    }
    return (turns, committed ? cut : 0)
  }

  private func meetingChunkEnd(
    _ samples: [Float], otherTrack: [Float], finishing: Bool
  ) -> (cut: Int, committed: Bool) {
    let preferred = 8 * ParakeetConstants.sampleRate
    let maximum = 10 * ParakeetConstants.sampleRate
    if finishing && samples.count <= maximum { return (samples.count, true) }
    guard samples.count >= preferred else { return (samples.count, false) }

    let cut = silenceAlignedCut(samples, chunkStart: 0, windowSize: preferred, otherTrack: otherTrack)
    if isQuiet(around: cut, in: samples) && isQuiet(around: cut, in: otherTrack) {
      return (cut, true)
    }

    // Both tracks can be audible near the preferred boundary. Keep updating
    // the preview while looking for a pause in a slightly larger window.
    guard samples.count >= maximum else { return (samples.count, false) }
    return (silenceAlignedCut(samples, chunkStart: 0, windowSize: maximum, otherTrack: otherTrack), true)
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
