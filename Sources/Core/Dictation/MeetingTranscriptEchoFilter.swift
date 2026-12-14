import Foundation

struct MeetingTranscriptEchoFilter {
  private typealias Word = MeetingTranscriptLine.Word

  // Parakeet emits one frame per 80 ms. Keep broad enough timing slack for
  // independently decoded tracks and retain context across a transcript cut.
  private static let echoDelay = -3...16
  private static let historyFrames = 38
  private var recentPlayback: [Word] = []

  mutating func removeEcho(
    from lines: [MeetingTranscriptLine], startingAt frame: Int = 0, committedFrames: Int = 0,
    evidence: MeetingEchoEvidence? = nil, normalize: (String) -> String = ParakeetTranscriber.normalized
  ) -> [MeetingTranscriptLine] {
    let call = lines.filter { $0.source == .call }
    let playback = recentPlayback.map { $0.shifted(by: -frame) } + call.flatMap(\.words)
    if committedFrames > 0 {
      recentPlayback = playback.filter { $0.frame >= committedFrames - Self.historyFrames }
        .map { $0.shifted(by: frame) }
    }
    let microphoneLines = lines.filter { $0.source == .microphone }
    let microphone = microphoneLines.flatMap(\.words)
    guard !microphone.isEmpty else { return lines }

    var omitted = playback.isEmpty ? IndexSet() : Self.echoedWords(in: microphone, playback: playback)
    let shortEchoes = Self.shortEchoes(call: call, microphone: microphoneLines)
    let attribution = evidence?.classify(microphone)
    var microphoneIndex = 0
    var offset = 0
    var filtered: [MeetingTranscriptLine] = []
    for line in lines {
      guard line.source == .microphone else {
        filtered.append(line)
        continue
      }
      let end = offset + line.words.count
      let span = offset..<end
      defer {
        offset = end
        microphoneIndex += 1
      }
      if shortEchoes.contains(microphoneIndex) { omitted.insert(integersIn: span) }
      if let attribution {
        for index in span {
          switch attribution[index] {
          case .echo: omitted.insert(index)
          case .localSpeech: omitted.remove(index)
          case .unknown: break
          }
        }
      }
      guard omitted.intersects(integersIn: span) else {
        filtered.append(line)
        continue
      }
      var retained = IndexSet(integersIn: span)
      retained.subtract(omitted)
      for range in retained.rangeView {
        let localRange = (range.lowerBound - offset)..<(range.upperBound - offset)
        filtered.append(line.keepingWords(in: localRange, normalize: normalize))
      }
    }
    return filtered
  }

  private struct Path {
    let microphoneStart: Int
    let playbackStart: Int
    let matches: Int
    let edits: Int
    let characters: Int

    var score: Int { matches - edits }
    var isEcho: Bool {
      if edits == 0 { return matches >= 4 && characters >= 14 }
      return matches >= 5 && matches >= 3 * edits
    }

    func outranks(_ other: Self) -> Bool {
      score > other.score || (score == other.score && matches > other.matches)
    }
  }

  private struct Match {
    let microphone: Range<Int>
    let playback: Range<Int>
    let path: Path
    let delay: Int
  }

  private static func echoedWords(in microphone: [Word], playback: [Word]) -> IndexSet {
    let localSpellings = microphone.map(\.spelling)
    let playbackSpellings = playback.map(\.spelling)
    var paths = [Path?](repeating: nil, count: microphone.count * playback.count)
    var matches: [Match] = []
    for (local, word) in microphone.enumerated() {
      let spelling = localSpellings[local]
      guard !spelling.isEmpty else { continue }
      for (remote, reference) in playback.enumerated() where spelling == playbackSpellings[remote] {
        let delay = word.frame - reference.frame
        guard echoDelay.contains(delay) else { continue }
        var best = Path(microphoneStart: local, playbackStart: remote, matches: 1, edits: 0,
          characters: spelling.count)
        // Anchor matches on identical words. Allow a short ASR edit between
        // anchors, with a tighter delay check before joining the two sides.
        for previousLocal in max(0, local - 3)..<local {
          for previousRemote in max(0, remote - 3)..<remote {
            guard let previous = paths[previousLocal * playback.count + previousRemote]
            else { continue }
            let previousDelay = microphone[previousLocal].frame - playback[previousRemote].frame
            guard abs(delay - previousDelay) <= 6,
              word.frame - microphone[previousLocal].lastFrame <= 16,
              reference.frame - playback[previousRemote].lastFrame <= 16
            else { continue }
            let gap = max(local - previousLocal, remote - previousRemote) - 1
            let extended = Path(microphoneStart: previous.microphoneStart, playbackStart: previous.playbackStart,
              matches: previous.matches + 1, edits: previous.edits + gap,
              characters: previous.characters + spelling.count)
            if extended.outranks(best) { best = extended }
          }
        }
        paths[local * playback.count + remote] = best
        guard best.isEcho else { continue }
        var startLocal = best.microphoneStart
        var startRemote = best.playbackStart
        if startLocal > 0, startRemote > 0,
          microphone[startLocal].frame - microphone[startLocal - 1].lastFrame <= 5,
          echoDelay.contains(microphone[startLocal - 1].frame - playback[startRemote - 1].frame),
          oneLetterApart(localSpellings[startLocal - 1], playbackSpellings[startRemote - 1])
        {
          startLocal -= 1
          startRemote -= 1
        }
        matches.append(Match(microphone: startLocal..<(local + 1), playback: startRemote..<(remote + 1),
          path: best, delay: delay))
      }
    }

    var omitted = IndexSet()
    var usedPlayback = IndexSet()
    for match in matches.sorted(by: { left, right in
      if left.path.outranks(right.path) { return true }
      if right.path.outranks(left.path) { return false }
      return abs(left.delay) < abs(right.delay)
    }) {
      // One playback span can explain one microphone copy. A second utterance
      // of the same words may be a genuine repeat from the local speaker.
      guard !omitted.intersects(integersIn: match.microphone),
        !usedPlayback.intersects(integersIn: match.playback)
      else { continue }
      omitted.insert(integersIn: match.microphone)
      usedPlayback.insert(integersIn: match.playback)
    }
    return omitted
  }

  private static func oneLetterApart(_ first: String, _ second: String) -> Bool {
    let longer = first.count >= second.count ? first : second
    let shorter = first.count >= second.count ? second : first
    guard longer.count >= 3, longer.count - shorter.count <= 1, longer != shorter else { return false }
    let common = zip(longer, shorter).prefix { $0 == $1 }.count
    let skippedInShorter = longer.count == shorter.count ? 1 : 0
    return longer.dropFirst(common + 1) == shorter.dropFirst(common + skippedInShorter)
  }

  private static func shortEchoes(
    call: [MeetingTranscriptLine], microphone: [MeetingTranscriptLine]
  ) -> IndexSet {
    // Keep an ambiguous short reply unless the same phrase is also spoken
    // later, beyond the playback and the overlapping microphone copy.
    var omitted = IndexSet()
    for reference in call where (2...3).contains(reference.words.count) {
      let words = reference.words.map(\.spelling)
      let matching = microphone.enumerated().filter { index, line in
        !omitted.contains(index) && line.words.map(\.spelling) == words
      }
      let overlapping = matching.filter { _, line in
        (-2...3).contains(line.encoderFrame - reference.encoderFrame)
          && line.encoderFrame <= reference.lastEncoderFrame && reference.encoderFrame <= line.lastEncoderFrame
      }
      guard let closest = overlapping.min(by: {
        abs($0.element.encoderFrame - reference.encoderFrame) < abs($1.element.encoderFrame - reference.encoderFrame)
      }), matching.contains(where: {
        $0.element.encoderFrame > max(closest.element.lastEncoderFrame, reference.lastEncoderFrame)
      }) else { continue }
      omitted.insert(closest.offset)
    }
    return omitted
  }
}
