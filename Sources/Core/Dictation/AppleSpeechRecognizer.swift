import Accelerate
import AVFoundation
import Foundation
import os
#if compiler(>=6.2) && canImport(Speech)
import Speech
#endif

/// Language assets belong to macOS. Kbdcmd may request installation but
/// never deletes a system language when a user changes recognizers.
public struct AppleSpeechLanguages: Sendable {
  public let supported: [String]
  public let installed: Set<String>
  private let preferred: String?
  private static let latest = OSAllocatedUnfairLock<Self?>(initialState: nil)

  init(supported: [String], installed: Set<String>, preferences: [String] = Locale.preferredLanguages) {
    self.supported = supported
    self.installed = installed
    // A Mac can use English in a region like Poland with no exact asset.
    // Pick a stable variant before considering a different preferred language.
    for preference in preferences {
      let locale = Locale(identifier: preference)
      let exact = locale.identifier(.icu)
      if supported.contains(exact) {
        preferred = exact
        return
      }
      let code = locale.language.languageCode
      let variants = supported.filter { Locale(identifier: $0).language.languageCode == code }
      if !variants.isEmpty {
        let local = variants.filter(installed.contains)
        let choices = local.isEmpty ? variants : local
        preferred = choices.contains("en_US") ? "en_US" : choices.first
        return
      }
    }
    preferred = supported.first(where: installed.contains) ?? supported.first
  }

  /// Avoid async system queries in the keyboard event handler. Preparation
  /// checks the actual inventory if it has not yet been read in this launch.
  static func canPrepare(_ language: String) -> Bool {
    latest.withLock { $0?.isInstalled(language) } ?? isAvailable
  }

  public static var isAvailable: Bool {
    #if compiler(>=6.2) && canImport(Speech)
    if #available(macOS 26, *) { return SpeechTranscriber.isAvailable }
    #endif
    return false
  }

  public func resolved(_ choice: String) -> String? {
    guard !choice.isEmpty else { return preferred }
    if supported.contains(choice) { return choice }
    let canonical = Locale(identifier: choice).identifier(.icu)
    return supported.contains(canonical) ? canonical : nil
  }

  public func isInstalled(_ choice: String) -> Bool {
    guard let language = resolved(choice) else { return false }
    return installed.contains(language)
  }

  public static func current() async -> Self {
    #if compiler(>=6.2) && canImport(Speech)
    if #available(macOS 26, *), SpeechTranscriber.isAvailable {
      let supported = await SpeechTranscriber.supportedLocales.map(\.identifier).sorted()
      let installed = Set(await SpeechTranscriber.installedLocales.map(\.identifier))
      let languages = Self(supported: supported, installed: installed)
      latest.withLock { $0 = languages }
      return languages
    }
    #endif
    return Self(supported: [], installed: [])
  }

  public static func install(_ language: String) async throws {
    #if compiler(>=6.2) && canImport(Speech)
    if #available(macOS 26, *) {
      let languages = await current()
      guard let identifier = languages.resolved(language) else { throw unavailable }
      if languages.isInstalled(identifier) { return }
      let module = SpeechTranscriber(locale: Locale(identifier: identifier), preset: .transcription)
      if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
        try await request.downloadAndInstall()
      }
      guard await current().isInstalled(identifier) else { throw missingLanguage }
      return
    }
    #endif
    throw unavailable
  }

  static let unavailable = DictationError.modelsMissing(
    "Apple Speech Analyzer needs a supported Mac, macOS 26 or later, and a supported language.")
  static let missingLanguage = DictationError.modelsMissing(
    "Download the selected language in Settings → Apple Speech Analyzer → Options.")
}

struct AppleSpeechRecognizer: TimedSpeechRecognizer {
  let language: String

  static func load(language: String) async throws -> Self {
    let languages = await AppleSpeechLanguages.current()
    guard let identifier = languages.resolved(language) else { throw AppleSpeechLanguages.unavailable }
    guard languages.isInstalled(identifier) else { throw AppleSpeechLanguages.missingLanguage }
    return Self(language: identifier)
  }

  func recognize(_ samples: [Float], timed: Bool) async throws -> SpeechRecognitionResult {
    #if compiler(>=6.2) && canImport(Speech)
    if #available(macOS 26, *) {
      return try await analyze(samples, timed: timed)
    }
    #endif
    throw AppleSpeechLanguages.unavailable
  }

  #if compiler(>=6.2) && canImport(Speech)
  @available(macOS 26, *)
  private func analyze(_ samples: [Float], timed: Bool) async throws -> SpeechRecognitionResult {
    try Task.checkCancellation()
    let module = SpeechTranscriber(locale: Locale(identifier: language), transcriptionOptions: [],
      reportingOptions: [], attributeOptions: timed ? [.audioTimeRange] : [])
    let analyzer = SpeechAnalyzer(modules: [module],
      options: .init(priority: .userInitiated, modelRetention: .lingering))
    let inputs = AsyncStream<AnalyzerInput>.makeStream()
    inputs.continuation.yield(try Self.input(samples))
    inputs.continuation.finish()
    return try await withTaskCancellationHandler {
      let reader = Task { try await Self.collect(module, timed: timed) }
      do {
        try await analyzer.start(inputSequence: inputs.stream)
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let result = try await reader.value
        try Task.checkCancellation()
        return result
      } catch {
        reader.cancel()
        await analyzer.cancelAndFinishNow()
        try Task.checkCancellation()
        throw error
      }
    } onCancel: {
      Task { await analyzer.cancelAndFinishNow() }
    }
  }

  @available(macOS 26, *)
  private static func input(_ samples: [Float]) throws -> AnalyzerInput {
    // SpeechTranscriber accepts mono signed Int16 at the existing capture rate.
    guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
      sampleRate: Double(ParakeetConstants.sampleRate), channels: 1, interleaved: false),
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
      let destination = buffer.int16ChannelData?[0]
    else { throw DictationError.invalidAudio("Could not prepare audio for Apple Speech Analyzer.") }
    buffer.frameLength = buffer.frameCapacity
    let scaled = vDSP.multiply(Float(Int16.max), samples)
    vDSP_vfix16(scaled, 1, destination, 1, vDSP_Length(samples.count))
    return AnalyzerInput(buffer: buffer)
  }

  @available(macOS 26, *)
  private static func collect(_ module: SpeechTranscriber, timed: Bool) async throws -> SpeechRecognitionResult {
    var text = ""
    var words: [SpeechRecognitionResult.Word] = []
    for try await result in module.results where result.isFinal {
      try Task.checkCancellation()
      let part = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !part.isEmpty else { continue }
      if !text.isEmpty { text += " " }
      text += part
      guard timed else { continue }
      for (range, indices) in result.text.runs[\.audioTimeRange] {
        let span = range ?? result.range
        let word = String(result.text[indices].characters).trimmingCharacters(in: .whitespacesAndNewlines)
        if !word.isEmpty {
          words.append(.init(text: word, start: span.start.seconds, end: span.end.seconds))
        }
      }
    }
    return SpeechRecognitionResult(text: text, words: words)
  }
  #endif
}
