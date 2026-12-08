import ArgumentParser
import Core
import Foundation

struct DictationCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "dictation",
    abstract: "Local speech-to-text with the Parakeet model",
    subcommands: [Download.self, Status.self, Transcribe.self, Normalize.self]
  )

  struct Normalize: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Apply inverse text normalization to spoken-form text")

    @Argument(help: "Spoken-form text; reads stdin when omitted")
    var text: [String] = []

    func run() throws {
      if text.isEmpty {
        try normalizeStandardInput()
      } else {
        for line in text.joined(separator: " ").split(separator: "\n", omittingEmptySubsequences: false) {
          printNormalized(String(line))
        }
      }
    }

    private func normalizeStandardInput() throws {
      let limit = 64 * 1_024
      var line: [UInt8] = []
      while true {
        let byte = fgetc(stdin)
        switch byte {
        case EOF:
          guard ferror(stdin) == 0 else { throw ValidationError("Could not read standard input.") }
          printNormalized(String(decoding: line, as: UTF8.self))
          return
        case 0x0A:
          if line.last == 0x0D { line.removeLast() }
          printNormalized(String(decoding: line, as: UTF8.self))
          line.removeAll(keepingCapacity: true)
        default:
          guard line.count < limit else {
            throw ValidationError("Input line exceeded the \(limit)-byte limit.")
          }
          line.append(UInt8(byte))
        }
      }
    }

    private func printNormalized(_ line: String) {
      let normalized = InverseTextNormalizer.normalize(line)
      print(TerminalText.escapeForTerminal(normalized, fileDescriptor: STDOUT_FILENO))
      fflush(stdout)
    }
  }

  struct Download: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Download the Parakeet CoreML models from Hugging Face")

    @Option(help: "Encoder precision: int8 or int4")
    var precision: String = "int8"

    @Flag(help: "Re-download even if models are present")
    var force: Bool = false

    func run() async throws {
      let precision = try parsePrecision(self.precision)
      try await ModelDownloader.shared.download(precision: precision, force: force) { fraction, file in
        let percent = Int((fraction * 100).rounded())
        print("\r[\(percent)%] \(file)", terminator: percent == 100 ? "\n" : "")
        fflush(stdout)
      }
      print("Models ready in \(ModelDownloader.modelsDirectory().path)")
    }
  }

  struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Show dictation model cache status")

    func run() throws {
      let directory = ModelDownloader.modelsDirectory()
      print("Cache: \(directory.path)")
      for precision in ParakeetEncoderPrecision.allCases {
        let present = ModelDownloader.modelsPresent(precision: precision)
        print("\(precision.rawValue): \(present ? "downloaded" : "not downloaded")")
      }
    }
  }

  struct Transcribe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Transcribe an audio file (for testing the pipeline)")

    @Argument(help: "Path to an audio file (wav/m4a/aiff/mp3)")
    var file: String

    @Option(help: "Encoder precision: int8 or int4")
    var precision: String = "int8"

    @Option(
      name: .customLong("hotword"),
      help: "Phrase to contextually bias; repeat for multiple phrases")
    var hotwords: [String] = []

    @Option(help: "Logit boost for --hotword (default: 4)")
    var hotwordBoost: Float = 4

    func run() async throws {
      let precision = try parsePrecision(self.precision)
      print("Preparing models...")

      let transcriber = ParakeetTranscriber.shared
      let loadStart = Date()
      try await transcriber.prepare(precision: precision)
      if !hotwords.isEmpty {
        try await transcriber.setHotwords(hotwords, boost: hotwordBoost)
      }
      print("Models loaded in \(String(format: "%.2f", -loadStart.timeIntervalSinceNow))s")

      let start = Date()
      let (text, audioSeconds) = try await transcriber.transcribeFile(at: URL(fileURLWithPath: file))
      let elapsed = -start.timeIntervalSinceNow
      let rtf = audioSeconds / max(elapsed, 0.001)

      print("Transcribed in \(String(format: "%.2f", elapsed))s (\(String(format: "%.0f", rtf))x realtime)")
      print(TerminalText.escapeForTerminal(text, fileDescriptor: STDOUT_FILENO))
    }
  }
}

private func parsePrecision(_ raw: String) throws -> ParakeetEncoderPrecision {
  guard let precision = ParakeetEncoderPrecision(rawValue: raw) else {
    throw ValidationError("precision must be int8 or int4")
  }
  return precision
}
