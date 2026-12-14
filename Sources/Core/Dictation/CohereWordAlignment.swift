@preconcurrency import CoreML
import Foundation

/// Forced alignment for the pinned Cohere q8 timestamp and boundary heads.
/// Adapted from the alignment algorithm in FluidAudio 0.18.7 (Apache-2.0).
/// The head has its own vocabulary, distinct from the transcript decoder's.
struct CohereWordAlignment: Sendable {
  private let head: MLModel
  private let tokenizer: Tokenizer

  init(snapshot: ParakeetModelCache.LoadSnapshot) async throws {
    tokenizer = try Tokenizer(url: snapshot.directory.appendingPathComponent("alignment_tokenizer.json"))
    head = try await snapshot.speechNetwork("cohere_alignment_head.mlmodelc", units: .cpuAndGPU)
  }

  func words(
    for text: String, encoded: MLFeatureProvider, mel: MLMultiArray, length: MLMultiArray, samples: [Float]
  ) throws -> [SpeechRecognitionResult.Word] {
    let frames = length[0].intValue
    var tokens: [Int] = []
    var units: [(text: String, labels: Range<Int>)] = []
    for word in Self.split(text) {
      let start = tokens.count
      tokens.append(contentsOf: tokenizer.labels(for: word))
      if tokens.count > start {
        units.append((word, start..<tokens.count))
      } else if !units.isEmpty {
        units[units.count - 1].text += " " + word
      }
    }
    guard !tokens.isEmpty else { return [] }
    let inputs = try MLDictionaryFeatureProvider(dictionary: [
      "word_timestamp_states": encoded.speechOutput("word_timestamp_states"),
      "word_boundary_states": encoded.speechOutput("word_boundary_states"),
      "input_features": mel, "feature_length": length,
    ])
    let output = try head.prediction(from: inputs)
    let logits = try output.speechOutput("word_timestamp_logits")
    let boundaries = try output.speechOutput("word_boundary_logits")
    guard logits.dataType == .float32, logits.shape == [1, 438, 14965],
      boundaries.dataType == .float32, boundaries.shape == [1, 3500, 2]
    else { throw DictationError.modelIntegrityFailed("Cohere word timing outputs") }

    try Task.checkCancellation()
    // The timestamp head can put the last words seconds into a muted app's
    // playback. Permit only CTC blanks in frames of exact digital silence.
    // No energy threshold is applied to quiet voices.
    let step = ParakeetConstants.samplesPerEncoderFrame
    let hasSignal = (0..<((frames + 7) / 8)).map { frame in
      samples[(frame * step)..<min((frame + 1) * step, samples.count)].contains { $0 != 0 }
    }
    guard let spans = align(tokens, hasSignal: hasSignal, logits: logits) else { return [] }
    let anchors = units.flatMap { [spans[$0.labels.lowerBound].lowerBound, spans[$0.labels.upperBound - 1].upperBound] }
    let positions = Self.refine(anchors, frames: frames, boundaries: boundaries) ?? anchors
    return units.enumerated().map { index, unit in
      SpeechRecognitionResult.Word(text: unit.text, start: Double(min(frames, positions[2 * index])) / 100,
        end: Double(min(frames, positions[2 * index + 1])) / 100)
    }
  }

  /// Pick the most likely monotonic CTC path. Blank states separate
  /// repeated tokens. Every path uses one logit per frame, so log-softmax
  /// would add the same constant to every path and can be skipped.
  private func align(_ labels: [Int], hasSignal: [Bool], logits: MLMultiArray) -> [Range<Int>]? {
    let repeats = zip(labels, labels.dropFirst()).filter(==).count
    let minimum = labels.count + repeats
    let activeFrames = hasSignal.count(where: { $0 })
    let split = minimum > activeFrames ? 2 : 1
    let steps = hasSignal.count * split
    guard activeFrames * split >= minimum else { return nil }

    let blank = tokenizer.blank
    var states = [blank]
    for label in labels {
      states.append(label)
      states.append(blank)
    }
    var scores = [Double](repeating: -.infinity, count: states.count)
    scores[0] = 0
    var trace = [UInt8](repeating: 0, count: steps * states.count)
    let row = logits.strides[1].intValue, column = logits.strides[2].intValue
    logits.withUnsafeBufferPointer(ofType: Float.self) { values in
      for t in 0..<steps {
        let base = (t / split) * row
        // Descending order keeps the previous frame's predecessor scores intact.
        for s in states.indices.reversed() {
          if states[s] != blank && !hasSignal[t / split] {
            scores[s] = -.infinity
            continue
          }
          var best = s
          if s > 0, scores[s - 1] > scores[best] { best = s - 1 }
          if s >= 2, states[s] != blank, states[s] != states[s - 2], scores[s - 2] > scores[best] {
            best = s - 2
          }
          trace[t * states.count + s] = UInt8(s - best)
          scores[s] = scores[best] + Double(values[base + states[s] * column])
        }
      }
    }
    var state = states.count - 1
    if scores[state - 1] >= scores[state] { state -= 1 }
    guard scores[state].isFinite else { return nil }
    var spans = [Range<Int>](repeating: 0..<0, count: labels.count)
    let stride = 8 / split
    for t in (0..<steps).reversed() {
      if state % 2 == 1 {
        let index = state / 2
        let end = max((t + 1) * stride, spans[index].upperBound)
        spans[index] = (t * stride)..<end
      }
      state -= Int(trace[t * states.count + state])
    }
    return spans
  }

  /// Refine 80 ms CTC anchors with the 10 ms boundary logits. Each end
  /// follows its start by at least 60 ms and never crosses the next start.
  private static func refine(_ anchors: [Int], frames: Int, boundaries: MLMultiArray) -> [Int]? {
    let row = boundaries.strides[1].intValue, column = boundaries.strides[2].intValue
    return boundaries.withUnsafeBufferPointer(ofType: Float.self) { values in
      var previous = [Double](repeating: 0, count: frames + 1)
      var current = previous
      var trace = [[Int]]()
      for (index, anchor) in anchors.enumerated() {
        let end = index % 2 == 1
        let gap = end ? 6 : 0
        var best = -Double.infinity, bestIndex = 0
        var step = [Int](repeating: 0, count: frames + 1)
        for t in 0...frames {
          if t >= gap, previous[t - gap] >= best {
            best = previous[t - gap]
            bestIndex = t - gap
          }
          step[t] = bestIndex
          let distance = abs(t - anchor)
          guard distance <= 48, best.isFinite else {
            current[t] = -.infinity
            continue
          }
          let x = Double(values[min(t, frames - 1) * row + (end ? column : 0)])
          let logProbability = min(x, 0) - log1p(exp(-abs(x)))
          current[t] = best + logProbability - 0.05 * Double(distance)
        }
        trace.append(step)
        swap(&previous, &current)
      }
      guard var t = previous.indices.max(by: { previous[$0] < previous[$1] }), previous[t].isFinite else {
        return nil
      }
      var result = anchors
      for index in anchors.indices.reversed() {
        result[index] = t
        t = trace[index][t]
      }
      return result
    }
  }

  private static func split(_ text: String) -> [String] {
    // A continuous run of Chinese or Japanese text cannot be aligned as
    // one Latin-style word. Preserve each character without adding spaces.
    var result: [String] = []
    for word in text.split(whereSeparator: \.isWhitespace) {
      if word.unicodeScalars.contains(where: {
        (0x3040...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value)
      }) {
        result.append(contentsOf: word.map(String.init))
      } else {
        result.append(String(word))
      }
    }
    return result
  }

  private struct Tokenizer: Sendable {
    private struct File: Decodable {
      struct Model: Decodable {
        let vocab: [String: Int]
        let merges: [[String]]
      }
      let model: Model
    }

    private static let retainedCharacters = CharacterSet.alphanumerics.union(.nonBaseCharacters)
    private let vocabulary: [String: Int]
    private let ranks: [[String]: Int]
    let blank: Int

    init(url: URL) throws {
      let model = try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).model
      guard let blank = model.vocab["▁"], blank == 14964,
        model.vocab.values.allSatisfy({ (0...blank).contains($0) })
      else { throw DictationError.modelIntegrityFailed("Cohere alignment tokenizer") }
      self.blank = blank
      vocabulary = model.vocab
      ranks = Dictionary(model.merges.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
    }

    func labels(for word: String) -> [Int] {
      let folded = word.precomposedStringWithCompatibilityMapping.folding(options: .caseInsensitive, locale: nil)
      let scalars = Array(folded.unicodeScalars)
      var pieces = ["▁"]
      for (i, scalar) in scalars.enumerated() {
        if (scalar == "." || scalar == "\u{066B}"), i > 0, i + 1 < scalars.count,
          scalars[i - 1].properties.numericType != nil, scalars[i + 1].properties.numericType != nil
        {
          pieces.append(".")
        } else if Self.retainedCharacters.contains(scalar) {
          pieces.append(String(scalar))
        }
      }
      // Merge the highest priority adjacent pair until none remains.
      while pieces.count > 1 {
        var index: Int?
        var rank = Int.max
        for i in 1..<pieces.count {
          if let priority = ranks[[pieces[i - 1], pieces[i]]], priority < rank {
            index = i
            rank = priority
          }
        }
        guard let i = index else { break }
        let suffix = pieces.remove(at: i)
        pieces[i - 1].append(suffix)
      }
      var labels: [Int] = []
      for piece in pieces {
        if let id = vocabulary[piece] {
          if id != blank { labels.append(id) }
        } else {
          // The pinned tokenizer assigns <0x00> ... <0xFF> to IDs 1 ... 256.
          labels += piece.utf8.map { Int($0) + 1 }
        }
      }
      return labels
    }
  }
}
