import AVFoundation
import CoreMedia
import Foundation
import Speech

// Build alongside MeetingReplayScoring.swift to keep the scoring rules shared
// with kbdcmd-meeting-replay without pulling Speech into the application.
@main
struct MeetingASRComparison {
  private static let usage = """
    Usage:
      meeting-asr-comparison apple LOCALE MANIFEST CASE_ID [CASE_ID ...]
      meeting-asr-comparison whisper CLI MODEL LANGUAGE MANIFEST CASE_ID [CASE_ID ...]
    """

  static func main() async {
    do {
      try await run(arguments: Array(CommandLine.arguments.dropFirst()))
    } catch {
      FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
      exit(EXIT_FAILURE)
    }
  }

  private static func run(arguments: [String]) async throws {
    let input: ArraySlice<String>
    let recognizer: Recognizer
    switch arguments.first {
    case "apple" where arguments.count >= 4:
      guard #available(macOS 26.0, *) else { throw ReplayError("Apple SpeechTranscriber requires macOS 26 or later.") }
      let requested = Locale(identifier: arguments[1])
      guard SpeechTranscriber.isAvailable,
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested)
      else { throw ReplayError("Apple SpeechTranscriber does not support \(requested.identifier) on this Mac.") }
      guard await SpeechTranscriber.installedLocales.contains(where: { $0.identifier == locale.identifier }) else {
        throw ReplayError("Install the \(locale.identifier) SpeechTranscriber assets before running this comparator.")
      }
      recognizer = .apple(locale)
      input = arguments.dropFirst(2)
    case "whisper" where arguments.count >= 6:
      let executable = URL(fileURLWithPath: arguments[1])
      let model = URL(fileURLWithPath: arguments[2])
      guard FileManager.default.isExecutableFile(atPath: executable.path),
        FileManager.default.isReadableFile(atPath: model.path)
      else { throw ReplayError("Provide a local whisper-cli executable and a readable model.") }
      recognizer = .whisper(executable: executable, model: model, language: arguments[3])
      input = arguments.dropFirst(4)
    default:
      throw ReplayError(usage)
    }

    guard let manifestPath = input.first else { throw ReplayError(usage) }
    let manifestURL = URL(fileURLWithPath: manifestPath)
    let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
    guard manifest.schemaVersion == 1, Set(manifest.cases.map(\.id)).count == manifest.cases.count else {
      throw ReplayError("Use a version 1 replay manifest with unique case IDs.")
    }
    let caseIDs = input.dropFirst()
    guard Set(caseIDs).count == caseIDs.count else { throw ReplayError("Select each case once.") }
    let cases = try caseIDs.map { id in
      guard let input = manifest.cases.first(where: { $0.id == id }) else {
        throw ReplayError("Unknown meeting case \(id).")
      }
      guard input.pauses?.isEmpty ?? true, input.gaps?.isEmpty ?? true else {
        throw ReplayError("\(id) contains replay pauses or gaps. Choose uninterrupted file inputs for this comparator.")
      }
      return input
    }
    var results: [CaseReport] = []
    for input in cases {
      var duration: Double?
      var segments: [MeetingReplayScoring.Segment] = []
      var seconds: [String: Double] = [:]
      for (source, track) in [("call", input.playback), ("microphone", input.microphone)] {
        guard let track else { continue }
        let url = URL(fileURLWithPath: track, relativeTo: manifestURL.deletingLastPathComponent())
        let file = try AVAudioFile(forReading: url)
        guard file.fileFormat.sampleRate == 16_000,
          file.fileFormat.channelCount == 1, file.length > 0
        else { throw ReplayError("\(input.id) needs nonempty 16 kHz mono audio for each source.") }
        let trackDuration = Double(file.length) / file.fileFormat.sampleRate
        if let duration, duration != trackDuration {
          throw ReplayError("\(input.id) needs playback and microphone files of equal duration.")
        }
        duration = trackDuration
        let started = ContinuousClock.now
        let output = try await recognizer.transcribe(file: file, source: source, duration: trackDuration)
        let elapsed = started.duration(to: .now).components
        seconds[source] = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        segments.append(contentsOf: output)
      }
      guard let duration else { throw ReplayError("\(input.id) has no input tracks.") }
      let score = try MeetingReplayScoring.score(
        reference: input.reference, hypothesis: segments, durationSeconds: duration, commitSeconds: [])
      results.append(CaseReport(id: input.id, durationSeconds: duration,
        transcript: segments, wallSecondsBySource: seconds, score: score))
    }

    let report = Report(annotationVersion: manifest.annotationVersion,
      recognizer: recognizer.name, locale: recognizer.language,
      operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString, cases: results)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    FileHandle.standardOutput.write(try encoder.encode(report))
    FileHandle.standardOutput.write(Data("\n".utf8))
  }

  private enum Recognizer {
    case apple(Locale)
    case whisper(executable: URL, model: URL, language: String)

    var name: String {
      switch self {
      case .apple: return "Apple SpeechTranscriber"
      case .whisper(_, let model, _): return "whisper.cpp (\(model.lastPathComponent))"
      }
    }

    var language: String {
      switch self {
      case .apple(let locale): return locale.identifier
      case .whisper(_, _, let language): return language
      }
    }

    func transcribe(file: AVAudioFile, source: String, duration: Double) async throws -> [MeetingReplayScoring.Segment] {
      try Task.checkCancellation()
      switch self {
      case .apple(let locale):
        guard #available(macOS 26.0, *) else { throw ReplayError("Apple SpeechTranscriber requires macOS 26 or later.") }
        return try await MeetingASRComparison.transcribeApple(
          file: file, source: source, locale: locale, duration: duration)
      case .whisper(let executable, let model, let language):
        return try MeetingASRComparison.transcribeWhisper(
          input: file.url, executable: executable, model: model, language: language, source: source, duration: duration)
      }
    }
  }

  @available(macOS 26.0, *)
  private static func transcribeApple(
    file: AVAudioFile, source: String, locale: Locale, duration: Double
  ) async throws -> [MeetingReplayScoring.Segment] {
    let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
      reportingOptions: [], attributeOptions: [.audioTimeRange])
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    do {
      try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
      var segments: [MeetingReplayScoring.Segment] = []
      for try await result in transcriber.results where result.isFinal {
        let start = result.range.start.seconds
        let end = result.range.end.seconds
        guard start.isFinite, end.isFinite, end >= start else {
          throw ReplayError("SpeechTranscriber returned an invalid time range.")
        }
        if let segment = segment(String(result.text.characters), source: source, start: start, end: end, duration: duration) {
          segments.append(segment)
        }
      }
      return segments
    } catch {
      await analyzer.cancelAndFinishNow()
      throw error
    }
  }

  private static func transcribeWhisper(
    input: URL, executable: URL, model: URL, language: String, source: String, duration: Double
  ) throws -> [MeetingReplayScoring.Segment] {
    let output = Pipe()
    let process = Process()
    process.executableURL = executable
    process.arguments = ["-m", model.path, "-f", input.path, "-l", language, "-oj", "-of", "-", "-np"]
    process.standardOutput = output
    process.standardError = FileHandle.standardError
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw ReplayError("whisper-cli failed for \(input.lastPathComponent) with status \(process.terminationStatus).")
    }
    let report = try JSONDecoder().decode(WhisperReport.self, from: data)
    return report.transcription.compactMap { line in
      segment(line.text, source: source, start: Double(line.offsets.from) / 1_000,
        end: Double(line.offsets.to) / 1_000, duration: duration)
    }
  }

  private static func segment(
    _ text: String, source: String, start: Double, end: Double, duration: Double
  ) -> MeetingReplayScoring.Segment? {
    let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !body.isEmpty else { return nil }
    return MeetingReplayScoring.Segment(source: source,
      start: min(duration, max(0, start)), end: min(duration, max(0, end)), text: body)
  }

  private struct WhisperReport: Decodable {
    struct Transcription: Decodable {
      struct Offsets: Decodable {
        let from: Int
        let to: Int
      }

      let offsets: Offsets
      let text: String
    }

    let transcription: [Transcription]
  }

  private struct ReplayError: LocalizedError {
    let detail: String
    init(_ detail: String) { self.detail = detail }
    var errorDescription: String? { detail }
  }

  private struct Manifest: Decodable {
    let schemaVersion: Int
    let annotationVersion: String
    let cases: [InputCase]
  }

  private struct InputCase: Decodable {
    struct Gap: Decodable {
      let source: String
      let start: Double
      let end: Double
    }

    let id: String
    let playback: String?
    let microphone: String?
    let reference: [MeetingReplayScoring.Segment]
    let pauses: [Double]?
    let gaps: [Gap]?
  }

  private struct Report: Encodable {
    let annotationVersion: String
    let recognizer: String
    let locale: String
    let operatingSystem: String
    let cases: [CaseReport]
  }

  private struct CaseReport: Encodable {
    let id: String
    let durationSeconds: Double
    let transcript: [MeetingReplayScoring.Segment]
    let wallSecondsBySource: [String: Double]
    let score: MeetingReplayScoring.Score
  }
}
