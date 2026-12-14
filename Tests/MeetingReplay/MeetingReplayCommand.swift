import ArgumentParser
import Core
import Foundation

extension SpeechModel: ExpressibleByArgument {}

@main
struct MeetingReplayCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "kbdcmd-meeting-replay",
    abstract: "Measure Meeting Transcript quality on aligned audio files using downloaded models."
  )

  enum Precision: String, ExpressibleByArgument {
    case int8, int4

    var encoder: ParakeetEncoderPrecision {
      switch self {
      case .int8: return .int8
      case .int4: return .int4
      }
    }
  }

  @Argument(help: "Path to a version 1 replay corpus manifest.")
  var manifest: String

  @Option(help: "On-device speech recognizer. Use the same files as Kbdcmd Settings.")
  var speechModel: SpeechModel = .parakeetV3

  @Option(help: "Installed language identifier for Apple Speech Analyzer, such as en_US.")
  var appleLanguage: String?

  @Option(help: "Use the Parakeet TDT v3 INT8 or INT4 encoder.")
  var precision: Precision = .int8

  @Flag(help: "Use the installed LocalVQE model for microphone echo cleanup.")
  var neuralEcho = false

  @Flag(help: "Use the installed pyannote Community-1 model for remote speaker labels.")
  var speakerLabels = false

  @Flag(inversion: .prefixedNo, help: "Use acoustic evidence after standard cleanup to distinguish microphone speech from playback leakage.")
  var acousticEchoEvidence = true

  @Flag(inversion: .prefixedNo, help: "Decode meeting chunks with surrounding audio context.")
  var chunkContext = true

  @Flag(help: "Attempt a bounded second pass at spoken chunk joins after Stop.")
  var refineAfterStop = false

  @Option(name: .customLong("case"), parsing: .singleValue, help: "Run one case by ID. Repeat to select multiple cases.")
  var caseIDs: [String] = []

  func run() async throws {
    guard speechModel == .parakeetV3 || precision == .int8 else {
      throw ValidationError("Only Parakeet TDT v3 has an INT4 encoder.")
    }
    guard appleLanguage == nil || speechModel == .apple else {
      throw ValidationError("--apple-language requires --speech-model apple-speech-analyzer.")
    }
    let manifestURL = URL(fileURLWithPath: manifest).standardizedFileURL
    let corpus = try ReplayCorpus.read(from: manifestURL, selecting: caseIDs)
    var options: MeetingProcessingOptions = []
    if neuralEcho { options.insert(.neuralEcho) }
    if speakerLabels { options.insert(.speakerLabels) }
    let language: String?
    if speechModel == .apple {
      let languages = await AppleSpeechLanguages.current()
      guard let installed = languages.resolved(appleLanguage ?? ""), languages.isInstalled(installed) else {
        throw ValidationError("Choose an installed Apple speech language in Settings.")
      }
      language = installed
    } else {
      language = nil
    }
    let engine = try await MeetingQualityReplay(precision: precision.encoder, options: options,
      acousticEchoEvidence: acousticEchoEvidence, chunkContext: chunkContext, refineAfterStop: refineAfterStop,
      speechModel: speechModel, appleLanguage: language ?? "")
    let configuration = ReplayReport.Configuration(
      speechModel: speechModel, appleLanguage: language,
      precision: speechModel == .apple ? nil : precision.rawValue,
      neuralEcho: neuralEcho, speakerLabels: speakerLabels,
      acousticEchoEvidence: acousticEchoEvidence, chunkContext: chunkContext, refineAfterStop: refineAfterStop,
      operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString, modelRevisions: engine.modelRevisions)
    var results: [ReplayReport.CaseResult] = []

    for input in corpus.cases {
      try Task.checkCancellation()
      let displayID = TerminalText.escapeControls(input.id)
      writeProgress("Replaying \(displayID)")
      do {
        let replay = try await engine.run(
          playback: input.fileURL(input.playback, relativeTo: manifestURL),
          microphone: input.fileURL(input.microphone, relativeTo: manifestURL),
          pauses: input.pauses ?? [], gaps: input.gaps ?? [],
          preferredEchoDelaySamples: input.preferredEchoDelaySamples)
        let segments = replay.turns.map { turn in
          MeetingReplayScoring.Segment(source: turn.source, start: turn.start, end: turn.end, text: turn.text)
        }
        let score = try MeetingReplayScoring.score(
          reference: input.reference, hypothesis: segments, durationSeconds: replay.durationSeconds,
          commitSeconds: replay.commitSeconds)
        results.append(ReplayReport.CaseResult(
          id: input.id, tags: input.tags ?? [], route: input.route, rights: input.rights,
          pauses: input.pauses ?? [], gaps: input.gaps ?? [], preferredEchoDelaySamples: input.preferredEchoDelaySamples,
          replay: replay, score: score))
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        let detail = TerminalText.escapeControls(error.localizedDescription)
        throw ValidationError("Replay case \(displayID) failed. \(detail)")
      }
    }

    let report = ReplayReport(annotationVersion: corpus.annotationVersion, configuration: configuration, cases: results)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let json = TerminalText.escapeJSON(try encoder.encode(report))
    try FileHandle.standardOutput.write(contentsOf: Data(json.utf8))
    try FileHandle.standardOutput.write(contentsOf: Data([0x0A]))
  }

  private func writeProgress(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
  }
}

private struct ReplayCorpus: Decodable {
  struct Case: Decodable {
    let id: String
    let playback: String?
    let microphone: String?
    let reference: [MeetingReplayScoring.Segment]
    let tags: [String]?
    let route: String?
    let rights: String?
    let pauses: [Double]?
    let gaps: [MeetingQualityReplay.Gap]?
    let preferredEchoDelaySamples: Int?

    func fileURL(_ path: String?, relativeTo manifest: URL) -> URL? {
      path.map { URL(fileURLWithPath: $0, relativeTo: manifest.deletingLastPathComponent()).standardizedFileURL }
    }
  }

  let schemaVersion: Int
  let annotationVersion: String
  private(set) var cases: [Case]

  static func read(from url: URL, selecting requested: [String]) throws -> Self {
    var corpus = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    guard corpus.schemaVersion == 1 else {
      throw ValidationError("Unsupported replay corpus schema version \(corpus.schemaVersion). Use version 1.")
    }
    guard !corpus.annotationVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !corpus.cases.isEmpty, corpus.cases.allSatisfy({ !$0.id.isEmpty }),
      Set(corpus.cases.map(\.id)).count == corpus.cases.count
    else {
      throw ValidationError("Provide an annotation version and at least one case with a unique, nonempty ID.")
    }

    if !requested.isEmpty {
      let missing = Set(requested).subtracting(corpus.cases.map(\.id))
      guard missing.isEmpty else {
        let ids = missing.sorted().map(TerminalText.escapeControls).joined(separator: ", ")
        throw ValidationError("Unknown replay case IDs: \(ids).")
      }
      corpus.cases.removeAll { !requested.contains($0.id) }
    }
    for input in corpus.cases {
      let paths = [input.playback, input.microphone].compactMap { $0 }
      let displayID = TerminalText.escapeControls(input.id)
      guard !paths.isEmpty else {
        throw ValidationError("Replay case \(displayID) needs at least one audio track.")
      }
      for path in paths {
        guard !path.isEmpty, let pathURL = input.fileURL(path, relativeTo: url),
          (try? pathURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else {
          let displayPath = TerminalText.escapeControls(path)
          throw ValidationError("Audio file for replay case \(displayID) is missing: \(displayPath)")
        }
      }
    }
    return corpus
  }
}

private struct ReplayReport: Encodable {
  struct Configuration: Encodable {
    let speechModel: SpeechModel
    let appleLanguage: String?
    let precision: String?
    let neuralEcho: Bool
    let speakerLabels: Bool
    let acousticEchoEvidence: Bool
    let chunkContext: Bool
    let refineAfterStop: Bool
    let operatingSystem: String
    let modelRevisions: [String: String]
  }

  struct CaseResult: Encodable {
    let id: String
    let tags: [String]
    let route: String?
    let rights: String?
    let pauses: [Double]
    let gaps: [MeetingQualityReplay.Gap]
    let preferredEchoDelaySamples: Int?
    let replay: MeetingQualityReplay.Result
    let score: MeetingReplayScoring.Score
  }

  let schemaVersion = 1
  let annotationVersion: String
  let configuration: Configuration
  let cases: [CaseResult]
}
