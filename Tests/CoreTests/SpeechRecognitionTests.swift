import Foundation
import Testing

@testable import Core

struct SpeechRecognitionTests {
  @Test func selectionsUseFeatureDefaultsAndFreezeDuringCapture() throws {
    let suite = UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let dictation = SpeechUse.dictation
    let meeting = SpeechUse.liveTranscribe
    #expect(SpeechModel.allCases == [.parakeetV3, .parakeetUltra, .cohereNano, .apple])
    #expect(dictation.selection(in: preferences).model == .parakeetV3)
    #expect(meeting.selection(in: preferences) == SpeechSelection(model: .cohereNano, cohereMode: .verbatim))

    preferences.set(SpeechModel.parakeetV3.rawValue, forKey: meeting.modelKey)
    #expect(meeting.selection(in: preferences).model == .parakeetV3)
    preferences.set(SpeechModel.cohereNano.rawValue, forKey: dictation.modelKey)
    preferences.set(SpeechModel.apple.rawValue, forKey: meeting.modelKey)
    preferences.set("en-GB", forKey: meeting.languageKey)
    let session = meeting.selection(in: preferences)
    preferences.set(SpeechModel.parakeetUltra.rawValue, forKey: meeting.modelKey)
    #expect(session.model == .apple)
    #expect(session.appleLanguage == "en-GB")
    #expect(meeting.selection(in: preferences).model == .parakeetUltra)
    #expect(dictation.selection(in: preferences).model == .cohereNano)

    let retiredModel = "nemotron-3.5-asr-streaming-0.6b"
    preferences.set(retiredModel, forKey: meeting.modelKey)
    #expect(meeting.selection(in: preferences).model == .cohereNano)
    #expect(dictation.selection(in: preferences).model == .cohereNano)
    preferences.set(retiredModel, forKey: dictation.modelKey)
    #expect(dictation.selection(in: preferences).model == .parakeetV3)

    preferences.set("unknown-model", forKey: dictation.modelKey)
    #expect(dictation.selection(in: preferences).model == .parakeetV3)
  }

  @Test func cohereModesAreIndependentAndCapturedWhenRecordingStarts() throws {
    let suite = UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let dictation = SpeechUse.dictation
    let live = SpeechUse.liveTranscribe
    for use in [dictation, live] {
      preferences.set(SpeechModel.cohereNano.rawValue, forKey: use.modelKey)
    }
    let original = dictation.selection(in: preferences)
    #expect(original.cohereMode == .clean)
    #expect(live.selection(in: preferences).cohereMode == .verbatim)

    preferences.set("verbatim", forKey: dictation.cohereModeKey)
    preferences.set("clean", forKey: live.cohereModeKey)
    #expect(dictation.selection(in: preferences).cohereMode == .verbatim)
    #expect(live.selection(in: preferences).cohereMode == .clean)
    #expect(original.cohereMode == .clean)

    preferences.set(SpeechModel.parakeetUltra.rawValue, forKey: live.modelKey)
    #expect(live.selection(in: preferences) == SpeechSelection(model: .parakeetUltra))
    preferences.set(SpeechModel.cohereNano.rawValue, forKey: live.modelKey)
    #expect(live.selection(in: preferences).cohereMode == .clean)
    for use in [dictation, live] {
      preferences.set("unknown", forKey: use.cohereModeKey)
      #expect(use.selection(in: preferences).cohereMode == use.defaultCohereMode)
    }
  }

  @Test func coherePromptsKeepPunctuationAndAutomaticLanguageDetection() {
    #expect(CohereNanoRecognizer.prompt(for: .clean) == [13764, 7, 4, 5, 222, 21])
    #expect(CohereNanoRecognizer.prompt(for: .verbatim) == [13764, 7, 4, 5, 221, 21])
  }

  @Test func downloadsArePinnedAndIsolatedFromEachOtherAndSystemAssets() throws {
    let packages = SpeechModel.allCases.compactMap { SpeechSelection(model: $0).package }
    #expect(packages.count == 3)
    #expect(SpeechSelection(model: .apple).package == nil)
    #expect(Set(packages.map(\.directory)).count == packages.count)
    #expect(Set(packages.map(\.snapshotRoot)).count == packages.count)
    for package in packages {
      #expect(package.revision.count == 40)
      #expect(package.download.baseURL.path.contains(package.revision))
      #expect(package.download.files.allSatisfy { $0.sha256.count == 64 && $0.byteSize > 0 })
      #expect(package.download.files.count == Set(package.download.files.map(\.path)).count)
      for file in package.download.files { _ = try file.location(in: package.directory) }
    }
    let v3 = try #require(SpeechSelection(model: .parakeetV3, precision: .int4).package)
    let ultra = try #require(SpeechSelection(model: .parakeetUltra, precision: .int4).package)
    #expect(v3.directory == ModelDownloader.modelsDirectory())
    #expect(v3.precision == .int4)
    #expect(ultra.precision == .int8)
    // The two Parakeet decoders share a token-based hotword list.
    func vocabulary(_ package: SpeechModelPackage) -> ModelArtifact? {
      package.download.files.first { $0.path == ParakeetModelFiles.vocabulary }
    }
    let baseVocabulary = try #require(vocabulary(v3))
    #expect(vocabulary(ultra)?.sha256 == baseVocabulary.sha256)
    #expect(ultra.download.byteSize == 632_162_964)
    let nano = try #require(SpeechSelection(model: .cohereNano).package)
    #expect(nano.download.byteSize == 585_262_001)
    #expect(nano.download.baseURL.lastPathComponent == "q8")
    #expect(nano.required.contains("cohere_alignment_head.mlmodelc"))
    for file in nano.download.files {
      #expect(try file.location(in: nano.download.baseURL).path.hasSuffix("/q8/\(file.path)"))
    }
  }

  @Test func externalTimingsStayInsideTheWindowAndRespectSentencePauses() throws {
    let output = SpeechRecognitionResult(text: "Ready? Yes. Next", words: [
      .init(text: " Ready?", start: -0.02, end: 0.24),
      .init(text: "Yes.", start: 0.24, end: 0.56),
      .init(text: " Next ", start: 1.4, end: 2.5),
    ])
    let lines = output.lines(source: .call, sampleCount: 32_000, normalize: { $0 })
    #expect(lines.map(\.text) == ["Ready?", "Yes.", "Next"])
    #expect(lines.allSatisfy { $0.source == .call })
    #expect(lines.flatMap(\.words).map(\.frame) == [0, 3, 17])
    #expect(lines.flatMap(\.words).map(\.lastFrame) == [2, 6, 24])
    let unaligned = SpeechRecognitionResult(text: "Keep these words.", words: [
      .init(text: "Keep", start: .nan, end: 2),
    ])
    let fallback = unaligned.lines(source: .microphone, sampleCount: 10_000, normalize: { $0 })
    #expect(fallback.map(\.text) == ["Keep these words."])
    #expect(fallback.first?.source == .microphone)
    #expect(SpeechRecognitionResult(text: "", words: []).lines(source: .call, sampleCount: 0, normalize: { $0 }).isEmpty)
  }

  @Test func timingFragmentsKeepTheRecognizersSpacingAndNeverDropUnalignedText() {
    let output = SpeechRecognitionResult(text: "Cost $2,500.00. 你好！", words: [
      .init(text: "Cost", start: 0, end: 0.1),
      .init(text: "$2,", start: 0.1, end: 0.3),
      .init(text: "500.00", start: 0.3, end: 0.5),
      .init(text: ".", start: 0.5, end: 0.51),
      .init(text: "你", start: 0.6, end: 0.8),
      .init(text: "好！", start: 0.8, end: 1.0),
    ])
    let lines = output.lines(source: .call, sampleCount: 16_000, normalize: { $0 })
    #expect(lines.map(\.text) == ["Cost $2,500.00.", "你好！"])
    #expect(lines.flatMap(\.words).map(\.text) == ["Cost", "$2,500.00.", "你好！"])
    let partial = SpeechRecognitionResult(text: "Keep it all", words: [.init(text: "it", start: 1, end: 2)])
    let fallback = partial.lines(source: .call, sampleCount: 48_000, normalize: { $0 })
    #expect(fallback.map(\.text) == ["Keep it all"])
  }

  @Test func appleLanguageRespectsExplicitChoiceAndUsesInstalledLanguageByDefault() {
    let languages = AppleSpeechLanguages(supported: ["en_US", "fr_FR"], installed: ["en_US"], preferences: ["en-US"])
    #expect(languages.resolved("") == "en_US")
    #expect(languages.resolved("fr_FR") == "fr_FR")
    #expect(languages.resolved("pl_PL") == nil)
    #expect(!languages.isInstalled("fr_FR"))
    #expect(languages.isInstalled(""))
  }

  @Test func appleDefaultIsStableForARegionWithoutItsOwnSpeechModel() {
    let supported = ["en_AU", "en_GB", "en_US", "fr_FR"]
    let languages = AppleSpeechLanguages(
      supported: supported, installed: ["en_AU", "en_GB", "en_US"], preferences: ["en-PL", "fr-FR"])
    #expect(languages.resolved("") == "en_US")
    #expect(languages.resolved("en-GB") == "en_GB")
    let explicit = AppleSpeechLanguages(
      supported: supported, installed: ["en_GB", "en_US"], preferences: ["en-GB"])
    #expect(explicit.resolved("") == "en_GB")
    let uninstalled = AppleSpeechLanguages(
      supported: supported, installed: ["en_US"], preferences: ["fr-FR"])
    #expect(uninstalled.resolved("") == "fr_FR")
    #expect(!uninstalled.isInstalled(""))
  }

  private actor Recognizer: TimedSpeechRecognizer {
    let name: String
    var requests: [Bool] = []
    var requestSizes: [Int] = []
    init(_ name: String) { self.name = name }

    func recognize(_ samples: [Float], timed: Bool) async throws -> SpeechRecognitionResult {
      requests.append(timed)
      requestSizes.append(samples.count)
      return SpeechRecognitionResult(text: name, words: [.init(text: name, start: 0.1, end: 0.6)])
    }
  }

  @Test(arguments: [
    (SpeechModel.cohereNano, SpeechModel.apple), (.apple, .cohereNano),
  ])
  func previewPasteAndLiveAudioUseTheirOwnRecognizerEvenWhenBothAreActive(
    _ dictationModel: SpeechModel, _ liveModel: SpeechModel
  ) async throws {
    let first = SpeechSelection(model: dictationModel, appleLanguage: "en_US")
    let second = SpeechSelection(model: liveModel, appleLanguage: "en_US")
    let dictation = Recognizer("dictation")
    let live = Recognizer("meeting")
    let transcriber = ParakeetTranscriber(engines: [first: .timed(dictation), second: .timed(live)])
    await transcriber.setSessionActive(true, selection: first)
    await transcriber.setMeetingActive(true, selection: second)
    let samples = [Float](repeating: 0.25, count: 16_000)
    try await transcriber.beginPreviewSession(generation: 8)
    let preview = try await transcriber.previewUpdate(samples: samples, generation: 8)
    #expect(preview.volatile == "dictation")
    let audio = MeetingAudioWindow(tracks: [.call: samples], playbackHistory: [], microphoneHistory: [],
      coverage: [:], captureStartSample: 0, bufferStartSample: 0, frameCount: samples.count, revision: 1)
    let update = try await transcriber.transcribeMeetingAudio(audio, finishing: true)
    #expect(update.lines.map(\.text) == ["meeting"])
    #expect(update.lines.first?.timedWords.first?.text == "meeting")
    #expect(update.consumedFrames == samples.count)
    #expect(try await transcriber.finishPreviewSession(samples: samples, generation: 8) == "dictation")
    #expect(try await transcriber.transcribe(samples) == "dictation")
    #expect(await dictation.requests == [false, false])
    #expect(await live.requests == [true])
    #expect(await !transcriber.unloadIfIdle(dictationModel))
    await transcriber.setSessionActive(false)
    #expect(await transcriber.unloadIfIdle(dictationModel))
    #expect(await !transcriber.unloadIfIdle(liveModel))
    await transcriber.setMeetingActive(false)
    #expect(await transcriber.unloadIfIdle(liveModel))
  }

  // Opt in with the generated meeting fixtures and verified local weights.
  // The regular test run never downloads models or requires a microphone.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["KBDCMD_SPEECH_FIXTURES"] != nil))
  func localModelKeepsDictationAndTimedMeetingSpeechSeparate() async throws {
    let model = SpeechModel.cohereNano
    let path = try #require(ProcessInfo.processInfo.environment["KBDCMD_SPEECH_FIXTURES"])
    func firstSixSeconds(_ name: String) throws -> [Float] {
      let file = try DictationAudioFile(url: URL(fileURLWithPath: path).appendingPathComponent(name))
      var samples: [Float] = []
      let count = 6 * 16_000
      while samples.count < count, let chunk = try file.next() { samples += chunk }
      return Array(samples.prefix(count))
    }

    let local = try firstSixSeconds("microphone-only-microphone.wav")
    let remote = try firstSixSeconds("playback-only-playback.wav")
    let audio = MeetingAudioWindow(tracks: [.call: remote], playbackHistory: [], microphoneHistory: [],
      coverage: [:], captureStartSample: 0, bufferStartSample: 0, frameCount: remote.count, revision: 1)
    let dictation = SpeechSelection(model: model, cohereMode: .clean)
    let live = SpeechSelection(model: model, cohereMode: .verbatim)
    let transcriber = ParakeetTranscriber()
    await transcriber.setSessionActive(true, selection: dictation)
    await transcriber.setMeetingActive(true, selection: live)
    async let prepareDictation: Void = transcriber.prepare(dictation)
    async let prepareLive: Void = transcriber.prepare(live, meetingOptions: [])
    _ = try await (prepareDictation, prepareLive)
    try await transcriber.beginPreviewSession(generation: 1)
    async let preview = transcriber.previewUpdate(samples: local, generation: 1)
    async let meeting = transcriber.transcribeMeetingAudio(audio, finishing: true)
    let (draft, update) = try await (preview, meeting)
    let pasted = try await transcriber.finishPreviewSession(samples: local, generation: 1)
    #expect(draft.volatile.lowercased().contains("draft"))
    #expect(pasted == draft.volatile)
    let words = update.lines.flatMap(\.timedWords)
    #expect(words.contains { $0.text.lowercased() == "schedule" })
    #expect(!words.contains { $0.text.lowercased().contains("draft") })
    #expect(words.allSatisfy { $0.startSample >= 0 && $0.startSample < $0.endSample && $0.endSample <= remote.count })
    #expect(update.consumedFrames == remote.count)
    await transcriber.setSessionActive(false)
    await transcriber.setMeetingActive(false)
    #expect(await transcriber.unloadIfIdle(model))
  }

  private struct CappedPreview: TimedSpeechRecognizer {
    func recognize(_ samples: [Float], timed: Bool) async throws -> SpeechRecognitionResult {
      if samples.count <= 16_000 { throw RecognitionOutputLimit(model: .cohereNano) }
      return SpeechRecognitionResult(text: "Full sentence", words: [])
    }
  }

  @Test func outputLimitWaitsForMoreAudioOnlyDuringAPreview() async throws {
    let choice = SpeechSelection(model: .cohereNano)
    let transcriber = ParakeetTranscriber(engines: [choice: .timed(CappedPreview())])
    await transcriber.setMeetingActive(true, selection: choice)
    func audio(_ count: Int) -> MeetingAudioWindow {
      MeetingAudioWindow(tracks: [.call: [Float](repeating: 0.125, count: count)],
        playbackHistory: [], microphoneHistory: [], coverage: [:], captureStartSample: 0,
        bufferStartSample: 0, frameCount: count, revision: 1)
    }
    let provisional = try await transcriber.transcribeMeetingAudio(audio(16_000), finishing: false)
    #expect(provisional.consumedFrames == 0)
    #expect(provisional.lines.isEmpty)
    let completed = try await transcriber.transcribeMeetingAudio(audio(32_000), finishing: true)
    #expect(completed.lines.map(\.text) == ["Full sentence"])
    #expect(completed.consumedFrames == 32_000)
    await #expect(throws: RecognitionOutputLimit.self) {
      _ = try await transcriber.transcribeMeetingAudio(audio(16_000), finishing: true)
    }
    await transcriber.setMeetingActive(false)
  }

  @Test func longDictationReusesCommittedAudioAndShortcutsAnUnchangedFinalPreview() async throws {
    let choice = SpeechSelection(model: .cohereNano)
    let recognizer = Recognizer("hello")
    let transcriber = ParakeetTranscriber(engines: [choice: .timed(recognizer)])
    await transcriber.setSessionActive(true, selection: choice)
    let audio = [Float](repeating: 0.125, count: 13 * 16_000)
    try await transcriber.beginPreviewSession(generation: 1)
    let preview = try await transcriber.previewUpdate(samples: audio, generation: 1)
    #expect(preview.committed == "hello")
    #expect(preview.volatile == "hello")
    _ = try await transcriber.previewUpdate(samples: audio, generation: 1)
    let text = try await transcriber.finishPreviewSession(samples: audio, generation: 1)
    #expect(text == "hello hello")
    #expect(await recognizer.requestSizes.reduce(0, +) == audio.count)

    try await transcriber.beginPreviewSession(generation: 2)
    _ = try await transcriber.previewUpdate(samples: audio, generation: 2)
    let more = [Float](repeating: 0.25, count: 16_000)
    _ = try await transcriber.finishPreviewSession(samples: audio + more, generation: 2)
    let sizes = await recognizer.requestSizes
    #expect(sizes.count == 5)
    #expect(sizes.last == sizes[1] + more.count)
  }

  @Test func dictationKeepsTheFinalPhraseTogetherAcrossTheModelLimit() async throws {
    let choice = SpeechSelection(model: .apple)
    let recognizer = Recognizer("phrase")
    let transcriber = ParakeetTranscriber(engines: [choice: .timed(recognizer)])
    await transcriber.setSessionActive(true, selection: choice)
    let rate = ParakeetConstants.sampleRate
    // A phrase starts after a pause at 11.5 s and crosses the 15 s window.
    // Cutting the last two words into a separate short request lost them.
    var audio = [Float](repeating: 0.125, count: 16 * rate)
    let pause = 11 * rate + rate / 4
    audio.replaceSubrange(pause..<(pause + rate / 2), with: repeatElement(0, count: rate / 2))
    _ = try await transcriber.transcribe(audio)
    let sizes = await recognizer.requestSizes
    #expect(sizes.count == 2)
    #expect((pause..<(pause + rate / 2)).contains(sizes.first ?? 0))
    #expect(sizes.reduce(0, +) == audio.count)
  }

  @Test func dictationPreviewKeepsEnoughAudioToFinishIfReleaseFollowsImmediately() async throws {
    let choice = SpeechSelection(model: .cohereNano)
    let recognizer = Recognizer("phrase")
    let transcriber = ParakeetTranscriber(engines: [choice: .timed(recognizer)])
    await transcriber.setSessionActive(true, selection: choice)
    let rate = ParakeetConstants.sampleRate
    var audio = [Float](repeating: 0.125, count: 12 * rate)
    audio += [Float](repeating: 0, count: rate / 5)
    try await transcriber.beginPreviewSession(generation: 1)
    _ = try await transcriber.previewUpdate(samples: audio, generation: 1)
    audio += [Float](repeating: 0.1, count: rate / 10)
    _ = try await transcriber.finishPreviewSession(samples: audio, generation: 1)
    let sizes = await recognizer.requestSizes
    #expect(sizes.count == 3)
    #expect((sizes.last ?? 0) >= rate)
    #expect((sizes.first ?? 0) + (sizes.last ?? 0) == audio.count)
  }

  private actor SuspendedRecognizer: TimedSpeechRecognizer {
    private var resume: CheckedContinuation<Void, Never>?
    private let started: AsyncStream<Void>.Continuation
    init(started: AsyncStream<Void>.Continuation) { self.started = started }

    func recognize(_ samples: [Float], timed: Bool) async throws -> SpeechRecognitionResult {
      await withCheckedContinuation { wait in
        resume = wait
        started.yield(())
        started.finish()
      }
      return SpeechRecognitionResult(text: "old preview", words: [])
    }

    func finish() {
      resume?.resume()
      resume = nil
    }
  }

  @Test func latePreviewCannotOverwriteTheNextDictation() async throws {
    let old = SpeechSelection(model: .cohereNano)
    let next = SpeechSelection(model: .apple, appleLanguage: "en_US")
    let started = AsyncStream<Void>.makeStream()
    let suspended = SuspendedRecognizer(started: started.continuation)
    let transcriber = ParakeetTranscriber(engines: [
      old: .timed(suspended), next: .timed(Recognizer("new preview")),
    ])
    await transcriber.setSessionActive(true, selection: old)
    try await transcriber.beginPreviewSession(generation: 1)
    let samples = [Float](repeating: 0.125, count: 16_000)
    let inFlight = Task { try await transcriber.previewUpdate(samples: samples, generation: 1) }
    for await _ in started.stream { break }
    await transcriber.discardPreviewSession(generation: 1)
    await transcriber.setSessionActive(true, selection: next)
    try await transcriber.beginPreviewSession(generation: 2)
    _ = try await transcriber.previewUpdate(samples: samples, generation: 2)
    await suspended.finish()
    await #expect(throws: CancellationError.self) { _ = try await inFlight.value }
    #expect(try await transcriber.finishPreviewSession(samples: samples, generation: 2) == "new preview")
  }

  @Test func preloadingDoesNotDecodeSilenceAgainForAnAlreadyLoadedRecognizer() async throws {
    let choice = SpeechSelection(model: .cohereNano)
    let recognizer = Recognizer("ready")
    let transcriber = ParakeetTranscriber(engines: [choice: .timed(recognizer)])
    try await transcriber.preload(choice)
    try await transcriber.preload(choice, meetingOptions: [])
    await transcriber.setSessionActive(true, selection: choice)
    try await transcriber.preload(choice, meetingOptions: [])
    #expect(await recognizer.requests.isEmpty)
    #expect(await !transcriber.unloadIfIdle(.cohereNano))
    await transcriber.setSessionActive(false)
  }

  private struct ModeReporter: TimedSpeechRecognizer {
    let mode: CohereTranscriptMode

    func configured(for selection: SpeechSelection) -> Self {
      Self(mode: selection.cohereMode)
    }

    func recognize(_ samples: [Float], timed: Bool) async throws -> SpeechRecognitionResult {
      let text = mode.rawValue
      return SpeechRecognitionResult(text: text, words: timed ? [.init(text: text, start: 0.1, end: 0.6)] : [])
    }
  }

  @Test(arguments: CohereTranscriptMode.allCases)
  func cohereSharesOneEngineAcrossDifferentPreviewAndMeetingModes(_ mode: CohereTranscriptMode) async throws {
    let dictation = SpeechSelection(model: .cohereNano, cohereMode: mode)
    let live = SpeechSelection(model: .cohereNano, cohereMode: mode == .clean ? .verbatim : .clean)
    let transcriber = ParakeetTranscriber(engines: [dictation: .timed(ModeReporter(mode: mode))])
    await transcriber.setSessionActive(true, selection: dictation)
    await transcriber.setMeetingActive(true, selection: live)
    let samples = [Float](repeating: 0.25, count: 16_000)
    try await transcriber.beginPreviewSession(generation: 1)
    let preview = try await transcriber.previewUpdate(samples: samples, generation: 1)
    #expect(preview.volatile == mode.rawValue)
    let audio = MeetingAudioWindow(tracks: [.call: samples], playbackHistory: [], microphoneHistory: [],
      coverage: [:], captureStartSample: 0, bufferStartSample: 0, frameCount: samples.count, revision: 1)
    let result = try await transcriber.transcribeMeetingAudio(audio, finishing: true)
    #expect(result.lines.first?.timedWords.first?.text == live.cohereMode.rawValue)
    #expect(try await transcriber.finishPreviewSession(samples: samples, generation: 1) == mode.rawValue)
    #expect(try await transcriber.transcribe(samples) == mode.rawValue)
    await transcriber.setSessionActive(false)
    #expect(await !transcriber.unloadIfIdle(.cohereNano))
    await transcriber.setMeetingActive(false)
    #expect(await transcriber.unloadIfIdle(.cohereNano))
  }

  @Test func differentAppleLanguagesRemainIndependentDuringPauseAndResume() async throws {
    let first = SpeechSelection(model: .apple, appleLanguage: "en_US")
    let second = SpeechSelection(model: .apple, appleLanguage: "en_GB")
    let transcriber = ParakeetTranscriber(engines: [
      first: .timed(Recognizer("color")), second: .timed(Recognizer("colour")),
    ])
    await transcriber.setSessionActive(true, selection: first)
    await transcriber.setMeetingActive(true, selection: second)
    await transcriber.pauseMeeting()
    let samples = [Float](repeating: 0.125, count: 16_000)
    #expect(try await transcriber.transcribe(samples) == "color")
    await transcriber.setSessionActive(false)
    #expect(await !transcriber.unloadIfIdle(.apple))
    await transcriber.setMeetingActive(true, selection: second)
    let audio = MeetingAudioWindow(tracks: [.call: samples], playbackHistory: [], microphoneHistory: [],
      coverage: [:], captureStartSample: 0, bufferStartSample: 0, frameCount: samples.count, revision: 1)
    let result = try await transcriber.transcribeMeetingAudio(audio, finishing: true)
    #expect(result.lines.map(\.text) == ["colour"])
    await transcriber.setMeetingActive(false)
    #expect(await transcriber.unloadIfIdle(.apple))
  }

  @Test(arguments: [SpeechModel.apple, .cohereNano])
  func sharedModelRemainsReservedUntilBothUsesFinish(_ model: SpeechModel) async throws {
    let choice = SpeechSelection(model: model, appleLanguage: "en_US")
    let transcriber = ParakeetTranscriber(engines: [choice: .timed(Recognizer("shared"))])
    await transcriber.setSessionActive(true, selection: choice)
    await transcriber.setMeetingActive(true, selection: choice)
    await transcriber.setSessionActive(false)
    await transcriber.pauseMeeting()
    #expect(await !transcriber.unloadIfIdle(model))
    await transcriber.setMeetingActive(false)
    #expect(await transcriber.unloadIfIdle(model))
  }
}
