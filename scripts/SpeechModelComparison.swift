// Developer-only benchmark. See doc/speech-model-comparison.md for the corpus and build command.
import AVFoundation
import Core
import Foundation

@main
struct SpeechModelComparison {
  struct Clip: Decodable {
    let file: String
    let ref: String
    let seconds: Double
  }

  struct Totals {
    var referenceWords = 0
    var errors = 0
    var seconds = 0.0
    var times: [Double] = []

    mutating func add(_ clip: Clip, text: String, time: Double) throws {
      func segment(_ body: String) -> MeetingReplayScoring.Segment {
        .init(source: "call", start: 0, end: clip.seconds, text: body)
      }
      let score = try MeetingReplayScoring.score(
        reference: [segment(clip.ref)], hypothesis: [segment(text)],
        durationSeconds: clip.seconds, commitSeconds: [])
      guard let result = score.bySource["call"], result.referenceWords > 0 else {
        throw Failure("Missing reference words in \(clip.file)")
      }
      referenceWords += result.referenceWords
      errors += result.substitutions + result.insertions + result.deletions
      seconds += clip.seconds
      times.append(time)
    }

    func report(_ label: String) {
      guard !times.isEmpty else { return }
      let sorted = times.sorted()
      let median = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
      let wer = Double(errors) / Double(referenceWords)
      let speed = seconds / times.reduce(0, +)
      print("\(label) · \(times.count) files · \(errors)/\(referenceWords) words",
        String(format: "· %.2f%% WER · %.2f/10 · %.0f ms median · %.2f× real time",
          100 * wer, max(0, 10 * (1 - wer)), median * 1000, speed))
    }
  }

  static func samples(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
      file.length > 0, file.length <= 12 * 16_000,
      let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
    else { throw Failure("Expected a short mono 16 kHz file at \(url.path)") }
    try file.read(into: buffer)
    guard let channel = buffer.floatChannelData else { throw Failure("Could not read \(url.path)") }
    return Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
  }

  static func main() async {
    do {
      try await run()
    } catch {
      FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
      exit(EXIT_FAILURE)
    }
  }

  private static func run() async throws {
    let arguments = CommandLine.arguments
    guard arguments.count == 3, let model = SpeechModel(rawValue: arguments[2]) else {
      let choices = SpeechModel.allCases.map(\.rawValue).joined(separator: ", ")
      throw Failure("Usage: compare-speech CORPUS MODEL\nChoose a model from \(choices).")
    }
    let root = URL(fileURLWithPath: arguments[1], isDirectory: true)
    let languages = await AppleSpeechLanguages.current()
    print(model.displayName)
    for locale in ["en_US", "pl_PL"] {
      if model == .apple, !languages.installed.contains(locale) {
        print(locale, languages.supported.contains(locale) ? "not installed" : "unsupported")
        continue
      }
      let directory = root.appendingPathComponent(locale.lowercased())
      let manifest = try Data(contentsOf: directory.appendingPathComponent("reference.json"))
      let clips = try JSONDecoder().decode([Clip].self, from: manifest)
      let dictation = clips.filter { $0.file.hasPrefix("dict-") }
      let live = clips.filter { $0.file.hasPrefix("live-") }
      guard !live.isEmpty, dictation.count + live.count == clips.count else {
        throw Failure("Unexpected corpus manifest for \(locale)")
      }

      if !dictation.isEmpty {
        let selection = SpeechSelection(model: model, appleLanguage: locale)
        let engine = ParakeetTranscriber.shared
        await engine.setSessionActive(true, selection: selection)
        try await engine.prepare(selection)
        await engine.clearHotwords()
        try await engine.warmUp(selection)
        var totals = Totals()
        for clip in dictation {
          let audio = try samples(directory.appendingPathComponent(clip.file))
          let start = ProcessInfo.processInfo.systemUptime
          let text = try await engine.transcribe(audio)
          try totals.add(clip, text: text, time: ProcessInfo.processInfo.systemUptime - start)
        }
        totals.report("\(locale) dictation")
        await engine.setSessionActive(false)
        _ = await engine.unloadIfIdle(model)
      }

      let replay = try await MeetingQualityReplay(
        precision: .int8, options: [], speechModel: model, appleLanguage: locale)
      var totals = Totals()
      for clip in live {
        let result = try await replay.run(
          playback: directory.appendingPathComponent(clip.file), microphone: nil, pauses: [], gaps: [])
        try totals.add(clip, text: result.turns.map(\.text).joined(separator: " "), time: result.inferenceSeconds)
      }
      totals.report("\(locale) live")
    }
  }

  struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
  }
}
