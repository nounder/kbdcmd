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
  private var observedThrough = 0
  private var speakerTimelineFinished = false
  private var labels = MeetingTranscriptLabeling()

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
    observedThrough = max(observedThrough, audio.endSample)
    if let diarizer, !speakerTimelineFinished, let track = audio.tracks[.call] {
      let start = max(audio.captureStartSample, audio.bufferStartSample, receivedThrough ?? 0)
      do {
        if start < audio.endSample {
          let first = start - audio.bufferStartSample
          let end = audio.endSample - audio.bufferStartSample
          try diarizer.append(track[first..<end], at: start)
          receivedThrough = audio.endSample
        }
      } catch {
        self.diarizer = nil
        try Task.checkCancellation()
        debugLog("Meeting speaker labels fell back: \(error)")
      }
    }
    if finished { try finishSpeakerTimeline() }
  }

  func finishSpeakerTimeline() throws {
    guard !speakerTimelineFinished else { return }
    speakerTimelineFinished = true
    do {
      try diarizer?.finish()
    } catch {
      diarizer = nil
      try Task.checkCancellation()
      debugLog("Meeting speaker labels fell back: \(error)")
    }
  }

  func render(
    _ lines: [MeetingTranscriptLine], committed: Bool, normalize: (String) -> String
  ) -> [MeetingTranscriptLine] {
    let evidence = speakerEvidence
    return labels.render(lines, committed: committed, evidence: evidence, normalize: normalize)
  }

  func resolveSpeakerLabels(normalize: (String) -> String) -> [MeetingTranscriptRevision] {
    let evidence = speakerEvidence
    return labels.resolve(evidence: evidence, normalize: normalize)
  }

  private var speakerEvidence: MeetingTranscriptLabeling.Evidence? {
    guard let diarizer else { return nil }
    return MeetingTranscriptLabeling.Evidence(producedThrough: diarizer.producedThroughSample,
      observedThrough: observedThrough, finished: speakerTimelineFinished,
      speaker: diarizer.speaker(at:through:))
  }
}
