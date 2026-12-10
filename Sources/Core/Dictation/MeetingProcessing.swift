import Foundation

public struct MeetingProcessingOptions: OptionSet, Sendable {
  public let rawValue: UInt8

  public init(rawValue: UInt8) { self.rawValue = rawValue }

  public static let neuralEcho = Self(rawValue: 1 << 0)
  public static let speakerLabels = Self(rawValue: 1 << 1)
}

// Only accessed by the ParakeetTranscriber actor. One instance spans pauses
// so that speaker slots are stable for the whole meeting.
final class MeetingProcessing {
  let sessionID: UUID
  var echo: MeetingNeuralEcho?
  var diarizer: MeetingSpeakerDiarizer?
  private var receivedThrough: Int?
  private var speakerTimelineFinished = false

  init(sessionID: UUID) { self.sessionID = sessionID }

  var options: MeetingProcessingOptions {
    var options: MeetingProcessingOptions = []
    if echo != nil { options.insert(.neuralEcho) }
    if diarizer != nil { options.insert(.speakerLabels) }
    return options
  }

  func cleanMicrophone(_ audio: MeetingAudioWindow, preferredDelaySamples: Int?) throws -> [Float]? {
    guard let echo else { return nil }
    do {
      return try echo.clean(audio, preferredDelaySamples: preferredDelaySamples)
    } catch {
      try Task.checkCancellation()
      debugLog("Meeting neural echo cleanup fell back: \(error)")
      self.echo = nil
      return nil
    }
  }

  func receivePlayback(_ audio: MeetingAudioWindow, finished: Bool) throws {
    guard let diarizer, !speakerTimelineFinished, let track = audio.tracks[.call] else { return }
    let start = max(audio.captureStartSample, audio.bufferStartSample, receivedThrough ?? 0)
    do {
      if start < audio.endSample {
        let first = start - audio.bufferStartSample
        let end = audio.endSample - audio.bufferStartSample
        try diarizer.append(track[first..<end], at: start)
        receivedThrough = audio.endSample
      }
      if finished {
        try diarizer.finish()
        speakerTimelineFinished = true
      }
    } catch {
      try Task.checkCancellation()
      debugLog("Meeting speaker labels fell back: \(error)")
      self.diarizer = nil
    }
  }

  func attribute(
    _ lines: [MeetingTranscriptLine], in audio: MeetingAudioWindow, normalize: (String) -> String
  ) -> [MeetingTranscriptLine] {
    guard let diarizer else { return lines }
    return lines.flatMap { line in
      line.attributingPlayback(normalize: normalize) { frames in
        let start = audio.elapsedSample(atEncoderFrame: frames.lowerBound)
        let end = min(audio.endSample, audio.elapsedSample(atEncoderFrame: frames.upperBound + 1))
        guard start < end else { return nil }
        return diarizer.speaker(at: start, through: end)
      }
    }
  }
}
