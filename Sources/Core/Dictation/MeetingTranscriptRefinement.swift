import Foundation

/// A second recognition pass can revise a word at a voiced join when two
/// differently placed audio windows agree and each shows the same timed context.
enum MeetingTranscriptRefinement {
  private static let rate = ParakeetConstants.sampleRate
  private static let frame = ParakeetConstants.samplesPerEncoderFrame
  private static let joinRadius = rate * 3 / 5
  private static let editRadius = rate * 6 / 5
  private static let anchorTolerance = rate * 2 / 5
  private static let maximumAttempts = 8

  private struct Seam {
    let sample: Int
    let left: Int
    let right: Int
    let priority: Bool
  }

  private struct Edit {
    let index: Int
    /// A nil word is a duplicate deletion.
    let replacement: MeetingTranscriptLine.TimedWord?

    func agrees(with other: Edit) -> Bool {
      guard index == other.index else { return false }
      switch (replacement, other.replacement) {
      case (nil, nil): return true
      case (let first?, let second?):
        return key(first) == key(second) && abs(midpoint(first) - midpoint(second)) <= anchorTolerance
      default: return false
      }
    }
  }

  static func refine(
    _ lines: [MeetingTranscriptLine], boundaries: [Int],
    read: (MeetingAudioSource, Range<Int>) throws -> [Float]?,
    decode: (MeetingAudioSource, [Float], Int) async throws -> [MeetingTranscriptLine],
    normalize: (String) -> String
  ) async throws -> [MeetingTranscriptLine] {
    try Task.checkCancellation()
    let sorted = Set(boundaries.filter { $0 > 0 && $0 < Int.max / 2 }).sorted()
    guard let end = sorted.last else { return lines }
    let candidates = seams(in: lines, boundaries: sorted.dropLast())
    var result = lines
    var edited: Set<Int> = []
    var attempts = 0

    // Visit obvious duplicate joins first, then other eligible joins in time order.
    for seam in candidates.sorted(by: {
      if $0.priority != $1.priority { return $0.priority }
      return $0.sample < $1.sample
    }) {
      try Task.checkCancellation()
      guard attempts < maximumAttempts else { break }
      guard !edited.contains(seam.left), !edited.contains(seam.right) else { continue }
      let left = lines[seam.left]
      let right = lines[seam.right]
      let leftWords = left.timedWords.suffix(7).drop(while: { midpoint($0) < seam.sample - 3 * rate })
      let rightWords = right.timedWords.prefix(7).prefix(while: { midpoint($0) <= seam.sample + 3 * rate })
      guard leftWords.count >= 2, rightWords.count >= 2 else { continue }
      let original = Array(leftWords) + rightWords
      let firstWindow = max(0, seam.sample - 5 * rate)..<min(end, seam.sample + 4 * rate)
      let secondWindow = max(0, seam.sample - 4 * rate)..<min(end, seam.sample + 5 * rate)
      guard firstWindow != secondWindow, firstWindow.count >= 2 * rate, secondWindow.count >= 2 * rate,
        let first = try read(left.source, firstWindow), first.count == firstWindow.count,
        voiced(first, around: seam.sample - firstWindow.lowerBound),
        let second = try read(left.source, secondWindow), second.count == secondWindow.count
      else { continue }
      attempts += 1
      let firstHypothesis = try await decode(left.source, first, firstWindow.lowerBound)
      guard let initial = edit(
        original, joinIndex: leftWords.count, sample: seam.sample, hypothesis: firstHypothesis, source: left.source)
      else { continue }
      try Task.checkCancellation()
      let secondHypothesis = try await decode(left.source, second, secondWindow.lowerBound)
      guard let confirmation = edit(
        original, joinIndex: leftWords.count, sample: seam.sample, hypothesis: secondHypothesis, source: left.source),
        initial.agrees(with: confirmation)
      else { continue }

      let isLeft = initial.index < leftWords.count
      let lineIndex = isLeft ? seam.left : seam.right
      let wordIndex = isLeft ? left.timedWords.count - leftWords.count + initial.index : initial.index - leftWords.count
      if let revised = applying(initial, at: wordIndex, to: lines[lineIndex], normalize: normalize) {
        result[lineIndex] = revised
        edited.insert(lineIndex)
      }
    }
    try Task.checkCancellation()
    return result
  }

  private static func seams(in lines: [MeetingTranscriptLine], boundaries: ArraySlice<Int>) -> [Seam] {
    var candidates: [Seam] = []
    for source in MeetingAudioSource.allCases {
      let indices = lines.indices.filter { lines[$0].source == source }
      var cursor = 0
      for sample in boundaries {
        while cursor < indices.count, lines[indices[cursor]].startSample < sample { cursor += 1 }
        guard cursor > 0, cursor < indices.count else { continue }
        let leftIndex = indices[cursor - 1]
        let rightIndex = indices[cursor]
        let left = lines[leftIndex]
        let right = lines[rightIndex]
        guard left.speakerID == right.speakerID,
          left.speakerLabelStatus != .pending, right.speakerLabelStatus != .pending,
          let last = left.timedWords.last, let first = right.timedWords.first,
          last.endSample <= sample, first.startSample >= sample,
          first.startSample - last.endSample <= joinRadius
        else { continue }
        candidates.append(Seam(sample: sample, left: leftIndex, right: rightIndex, priority: key(last) == key(first)))
      }
    }
    return candidates
  }

  private static func voiced(_ audio: [Float], around cut: Int) -> Bool {
    let span = rate * 3 / 10
    guard cut >= span, audio.count - cut >= span else { return false }
    let left = audio[(cut - span)..<cut]
    let right = audio[cut..<(cut + span)]
    // Both sides must carry meaningful signal, rather than a silent pause.
    let powerFloor: Float = 0.000_000_5 * Float(span)
    return left.reduce(0) { $0 + $1 * $1 } >= powerFloor
      && right.reduce(0) { $0 + $1 * $1 } >= powerFloor
  }

  private static func edit(
    _ original: [MeetingTranscriptLine.TimedWord], joinIndex: Int, sample: Int,
    hypothesis: [MeetingTranscriptLine], source: MeetingAudioSource
  ) -> Edit? {
    let decoded = hypothesis.filter { $0.source == source }.flatMap(\.timedWords).filter {
      midpoint($0) >= midpoint(original[0]) - anchorTolerance
        && midpoint($0) <= midpoint(original[original.count - 1]) + anchorTolerance
    }
    guard let start = anchor(original.prefix(2), in: decoded),
      let end = anchor(original.suffix(2), in: decoded), start + 2 <= end
    else { return nil }

    let recognized = Array(decoded[start..<(end + 2)])
    let firstChange = zip(original, recognized).prefix { key($0) == key($1) }.count
    guard firstChange >= 2, firstChange < original.count - 2 else { return nil }
    let old = original[firstChange]
    let oldKey = key(old)
    guard abs(midpoint(old) - sample) <= editRadius, isEditable(oldKey) else { return nil }

    if recognized.count == original.count,
      sameWords(original.dropFirst(firstChange + 1), recognized.dropFirst(firstChange + 1))
    {
      let replacement = recognized[firstChange]
      guard isEditable(key(replacement)), abs(midpoint(old) - midpoint(replacement)) <= anchorTolerance else {
        return nil
      }
      return Edit(index: firstChange, replacement: replacement)
    }

    // Only delete a literal seam duplicate, not a clause that a model omitted.
    guard recognized.count + 1 == original.count, firstChange == joinIndex,
      sameWords(original.dropFirst(firstChange + 1), recognized.dropFirst(firstChange)),
      key(original[firstChange - 1]) == oldKey,
      !hasSentenceEnd(original[firstChange - 1].text), !hasSentenceEnd(old.text),
      old.startSample - original[firstChange - 1].endSample <= frame,
      abs(midpoint(original[firstChange - 1]) - midpoint(old)) <= 4 * frame
    else { return nil }
    return Edit(index: firstChange, replacement: nil)
  }

  private static func anchor(
    _ pair: ArraySlice<MeetingTranscriptLine.TimedWord>, in words: [MeetingTranscriptLine.TimedWord]
  ) -> Int? {
    guard words.count >= 2, pair.count == 2, pair.allSatisfy({ !key($0).isEmpty }) else { return nil }
    var match: Int?
    for index in 0..<(words.count - 1) {
      let candidate = words[index..<(index + 2)]
      if zip(pair, candidate).allSatisfy({
        key($0) == key($1) && abs(midpoint($0) - midpoint($1)) <= anchorTolerance
      }) {
        guard match == nil else { return nil }
        match = index
      }
    }
    return match
  }

  private static func sameWords(
    _ first: ArraySlice<MeetingTranscriptLine.TimedWord>, _ second: ArraySlice<MeetingTranscriptLine.TimedWord>
  ) -> Bool {
    first.count == second.count && zip(first, second).allSatisfy { key($0) == key($1) }
  }

  private static func applying(
    _ edit: Edit, at index: Int, to line: MeetingTranscriptLine, normalize: (String) -> String
  ) -> MeetingTranscriptLine? {
    guard line.timedWords.indices.contains(index), line.timedWords.count > 1,
      normalize(line.timedWords.map(\.text).joined(separator: " ")) == line.text
    else { return nil }
    var words = line.timedWords
    if let replacement = edit.replacement {
      let original = words[index]
      let prefix = original.text.prefix { !$0.isLetter && !$0.isNumber }
      let suffix = original.text.reversed().prefix { !$0.isLetter && !$0.isNumber }.reversed()
      let spelling = replacement.text.drop(while: { !$0.isLetter && !$0.isNumber })
        .reversed().drop(while: { !$0.isLetter && !$0.isNumber }).reversed()
      var inserted = String(spelling)
      guard !inserted.isEmpty, !inserted.contains(where: \.isWhitespace) else { return nil }
      if original.text.dropFirst(prefix.count).first?.isUppercase == true {
        inserted = inserted.prefix(1).uppercased() + inserted.dropFirst()
      }
      words[index] = MeetingTranscriptLine.TimedWord(text: String(prefix) + inserted + String(suffix),
        startSample: original.startSample, endSample: original.endSample, speakerID: original.speakerID,
        speakerLabelStatus: original.speakerLabelStatus)
    } else {
      words.remove(at: index)
    }
    let text = normalize(words.map(\.text).joined(separator: " "))
    guard text.filter(\.isNumber) == line.text.filter(\.isNumber) else { return nil }
    return MeetingTranscriptLine(source: line.source, text: text,
      encoderFrame: line.encoderFrame, lastEncoderFrame: line.lastEncoderFrame,
      elapsedSample: line.elapsedSample, pastEndSample: line.pastEndSample,
      playbackSpeaker: line.playbackSpeaker, timedWords: words, chunkID: line.chunkID)
  }

  private static func midpoint(_ word: MeetingTranscriptLine.TimedWord) -> Int {
    word.startSample + (word.endSample - word.startSample) / 2
  }

  private static func key(_ word: MeetingTranscriptLine.TimedWord) -> String {
    word.text.lowercased().precomposedStringWithCanonicalMapping
      .filter { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "’" }
      .replacingOccurrences(of: "’", with: "'")
  }

  private static func isEditable(_ key: String) -> Bool {
    !key.isEmpty && !key.contains(where: \.isNumber) && !key.hasSuffix("n't")
      && !["no", "not", "never", "nie", "nigdy"].contains(key)
  }

  private static func hasSentenceEnd(_ text: String) -> Bool {
    text.last.map { ".!?…".contains($0) } ?? false
  }
}
