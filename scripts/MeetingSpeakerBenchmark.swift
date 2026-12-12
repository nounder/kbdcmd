import CoreML
import FluidAudio
import Foundation

/// Developer-only raw diarization comparison using a local compiled model.
/// The application replay measures the speaker labels that actually reach the UI.
@main
struct MeetingSpeakerBenchmark {
  private struct Segment: Encodable {
    let speakerIndex: Int
    let startTimeSeconds: Float
    let endTimeSeconds: Float
  }

  private struct Report: Encodable {
    let durationSeconds: Double
    let inferenceSeconds: Double
    let segments: [Segment]
  }

  static func main() throws {
    let arguments = CommandLine.arguments
    guard arguments.count == 4 else {
      FileHandle.standardError.write(Data(
        "Usage: meeting-speaker-model INPUT.wav MODEL.mlmodelc REPORT.json\n".utf8))
      exit(EXIT_FAILURE)
    }

    let audio = try AudioConverter().resampleAudioFile(path: arguments[1])
    let model = try LSEENDModel(modelURL: URL(fileURLWithPath: arguments[2]), computeUnits: .cpuOnly)
    let config = DiarizerTimelineConfig(onsetThreshold: 0.5, onsetPadFrames: 0)
    let diarizer = try LSEENDDiarizer(model: model, timelineConfig: config)
    let start = ContinuousClock.now
    let timeline = try diarizer.processComplete(audio, sourceSampleRate: 16_000)
    let time = start.duration(to: .now).components
    let segments = timeline.speakers.values.flatMap(\.finalizedSegments).sorted().map {
      Segment(speakerIndex: $0.speakerIndex, startTimeSeconds: $0.startTime, endTimeSeconds: $0.endTime)
    }
    let report = Report(
      durationSeconds: Double(audio.count) / 16_000,
      inferenceSeconds: Double(time.seconds) + Double(time.attoseconds) / 1e18,
      segments: segments)

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(report).write(to: URL(fileURLWithPath: arguments[3]), options: .atomic)
  }
}
