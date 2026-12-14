import Testing

@testable import Core

struct MeetingEchoEvidenceTests {
  @Test func skipsOnlyAttenuatedPlaybackAndKeepsShortInterruptions() {
    let tracks = echoTracks()
    let residual = tracks.audio.tracks[.microphone]!.map { $0 * 0.003 }
    let echo = MeetingEchoEvidence(audio: tracks.audio, cleanedMicrophone: residual, preferredDelaySamples: nil)
    #expect(echo.containsOnlyPlaybackResidue(through: residual.count))

    // Twenty milliseconds of independent audio can hide inside a low window RMS.
    let start = 2 * ParakeetConstants.sampleRate
    let interrupted = echoTracks(localSpeech: start..<(start + 320))
    let speech = MeetingEchoEvidence(audio: interrupted.audio, cleanedMicrophone: interrupted.cleaned,
      preferredDelaySamples: nil)
    #expect(!speech.containsOnlyPlaybackResidue(through: residual.count))
    let unchanged = MeetingEchoEvidence(audio: tracks.audio, cleanedMicrophone: tracks.audio.tracks[.microphone]!,
      preferredDelaySamples: nil)
    #expect(!unchanged.containsOnlyPlaybackResidue(through: residual.count))

    let other = window(playback: signal(count: residual.count, seed: 56), microphone: tracks.audio.tracks[.microphone]!)
    let unknown = MeetingEchoEvidence(audio: other, cleanedMicrophone: residual, preferredDelaySamples: nil)
    #expect(!unknown.containsOnlyPlaybackResidue(through: residual.count))
  }

  @Test func faintReplyDuringLoudPlaybackIsNotDiscarded() {
    let tracks = echoTracks()
    let loud = tracks.audio.tracks[.microphone]!
    let start = 2 * ParakeetConstants.sampleRate
    var voice = [Float](repeating: 0, count: loud.count)
    let reply = signal(count: 320, seed: 17).map { $0 * 0.003 }
    voice.replaceSubrange(start..<(start + reply.count), with: reply)
    let audio = window(playback: tracks.audio.tracks[.call]!, microphone: zip(loud, voice).map(+))
    let speech = MeetingEchoEvidence(audio: audio, cleanedMicrophone: voice, preferredDelaySamples: nil)
    #expect(!speech.containsOnlyPlaybackResidue(through: voice.count))
  }

  @Test func laterSpeechDoesNotTriggerRecognitionOfEarlierEcho() {
    let second = ParakeetConstants.sampleRate
    let tracks = echoTracks(localSpeech: (3 * second)..<(4 * second))
    let evidence = MeetingEchoEvidence(audio: tracks.audio, cleanedMicrophone: tracks.cleaned,
      preferredDelaySamples: nil)
    #expect(evidence.containsOnlyPlaybackResidue(through: 3 * second))
    #expect(!evidence.containsOnlyPlaybackResidue(through: 4 * second))

    let quietReply = tracks.cleaned.map { $0 * 0.08 }
    let quiet = window(playback: [Float](repeating: 0, count: quietReply.count), microphone: quietReply)
    let speech = MeetingEchoEvidence(audio: quiet, cleanedMicrophone: quietReply, preferredDelaySamples: nil)
    #expect(!speech.containsOnlyPlaybackResidue(through: quietReply.count))
  }

  @Test func removesQuietEchoEvenWhenTheRecognizedWordsDiffer() {
    let tracks = echoTracks()
    let playback = line(.call, ["Playback", "from", "the", "meeting"], at: 22)
    let hallucination = line(.microphone, ["Unrelated", "recognition"], at: 23)
    let evidence = MeetingEchoEvidence(audio: tracks.audio, cleanedMicrophone: tracks.cleaned,
      preferredDelaySamples: nil)
    var filter = MeetingTranscriptEchoFilter()

    #expect(filter.removeEcho(from: [playback, hallucination]) == [playback, hallucination])
    #expect(filter.removeEcho(from: [playback, hallucination], evidence: evidence) == [playback])
  }

  @Test func protectsAnIndependentRepeatMatchedByTheTextFilter() {
    let replyStart = 25 * ParakeetConstants.samplesPerEncoderFrame
    let replyEnd = 31 * ParakeetConstants.samplesPerEncoderFrame
    let tracks = echoTracks(localSpeech: replyStart..<replyEnd)
    let playback = line(.call, ["We", "should", "send", "the", "draft"], at: 25)
    let reply = line(.microphone, ["We", "should", "send", "the", "draft"], at: 26)
    let evidence = MeetingEchoEvidence(audio: tracks.audio, cleanedMicrophone: tracks.cleaned,
      preferredDelaySamples: 1_024)
    var filter = MeetingTranscriptEchoFilter()

    #expect(filter.removeEcho(from: [playback, reply]) == [playback])
    #expect(filter.removeEcho(from: [playback, reply], evidence: evidence) == [playback, reply])
  }

  @Test func doesNotTreatQuietSpeechAsEchoWithoutACorroboratedPath() {
    let frames = 4 * ParakeetConstants.sampleRate
    let playback = signal(count: frames, seed: 212).map { $0 * 0.3 }
    let voice = signal(count: frames, seed: 551).map { $0 * 0.004 }
    let audio = window(playback: playback, microphone: voice)
    let reply = line(.microphone, ["A", "real", "reply"], at: 22)
    let evidence = MeetingEchoEvidence(audio: audio, cleanedMicrophone: voice, preferredDelaySamples: 1_024)
    var filter = MeetingTranscriptEchoFilter()

    #expect(filter.removeEcho(from: [reply], evidence: evidence) == [reply])
  }

  @Test func keepsTextSuppressionWhenALoudReflectionSurvivesCleanup() {
    let frames = 4 * ParakeetConstants.sampleRate
    let render = signal(count: frames, seed: 782).map { $0 * 0.3 }
    let direct = render.indices.map { $0 >= 1_024 ? render[$0 - 1_024] : 0 }
    let reflection = render.indices.map { $0 >= 1_152 ? 0.3 * render[$0 - 1_152] : 0 }
    let microphone = zip(direct, reflection).map { 0.4 * $0 + $1 }
    let cleaned = zip(direct, reflection).map { 0.15 * $0 + $1 }
    let words = ["We", "should", "send", "the", "draft"]
    let playback = line(.call, words, at: 22)
    let echo = line(.microphone, words, at: 23)
    let audio = window(playback: render, microphone: microphone)
    let evidence = MeetingEchoEvidence(audio: audio, cleanedMicrophone: cleaned, preferredDelaySamples: nil)
    var filter = MeetingTranscriptEchoFilter()

    #expect(filter.removeEcho(from: [playback, echo], evidence: evidence) == [playback])
  }

  @Test func laterReplyDoesNotRescueTheEndOfAnEarlierEcho() {
    let frameSize = ParakeetConstants.samplesPerEncoderFrame
    let tracks = echoTracks(localSpeech: (28 * frameSize)..<(31 * frameSize))
    let words = ["We", "should", "send", "the", "draft"]
    let playback = line(.call, words, at: 22)
    let echo = line(.microphone, words, at: 23)
    let reply = line(.microphone, ["Yes"], at: 28)
    let evidence = MeetingEchoEvidence(audio: tracks.audio, cleanedMicrophone: tracks.cleaned,
      preferredDelaySamples: nil)
    var filter = MeetingTranscriptEchoFilter()

    #expect(filter.removeEcho(from: [playback, echo, reply], evidence: evidence) == [playback, reply])
  }

  private func echoTracks(
    localSpeech: Range<Int> = 0..<0
  ) -> (audio: MeetingAudioWindow, cleaned: [Float]) {
    let frames = 4 * ParakeetConstants.sampleRate
    let delay = 1_024
    let playback = signal(count: frames, seed: 212).map { $0 * 0.3 }
    let voice = signal(count: frames, seed: 341).map { $0 * 0.025 }
    let cleaned = voice.indices.map { localSpeech.contains($0) ? voice[$0] : 0 }
    let microphone = playback.indices.map { index in
      cleaned[index] + (index >= delay ? 0.4 * playback[index - delay] : 0)
    }
    return (window(playback: playback, microphone: microphone), cleaned)
  }

  private func window(playback: [Float], microphone: [Float]) -> MeetingAudioWindow {
    MeetingAudioWindow(tracks: [.call: playback, .microphone: microphone], playbackHistory: [],
      microphoneHistory: [], coverage: [:], captureStartSample: 0, bufferStartSample: 0,
      frameCount: playback.count, revision: 1)
  }

  private func signal(count: Int, seed: UInt64) -> [Float] {
    var state = seed
    return (0..<count).map { _ in
      state = state &* 6_364_136_223_846_793_005 &+ 1
      return Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max)
    }
  }

  private func line(_ source: MeetingAudioSource, _ words: [String], at frame: Int) -> MeetingTranscriptLine {
    var line = MeetingTranscriptLine(source: source, text: words.joined(separator: " "),
      encoderFrame: frame, lastEncoderFrame: frame + words.count - 1)
    line.words = words.enumerated().map { index, text in
      MeetingTranscriptLine.Word(text: text, frame: frame + index, lastFrame: frame + index)
    }
    return line
  }
}
