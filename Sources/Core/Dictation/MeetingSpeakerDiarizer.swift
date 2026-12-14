import Foundation

/// Apply Community-1 to overlapping windows of the playback track. The recording
/// clock is continuous through pauses. No microphone audio enters this path.
final class MeetingSpeakerDiarizer {
  private static let hop = 2 * ParakeetConstants.sampleRate
  private static let lookahead = ParakeetConstants.sampleRate
  private let model: CommunitySpeakerModels
  private var tracker: MeetingVoiceTracker
  private var timeline = MeetingSpeakerTimeline()
  private var streamStart: Int?
  private var inputEnd: Int?
  private var audio: [Float] = []
  private var received = 0
  private var analyzed = 0
  private var finished = false

  init(model: CommunitySpeakerModels) {
    self.model = model
    tracker = MeetingVoiceTracker(variance: model.variance)
  }

  var producedThroughSample: Int {
    guard let streamStart, let inputEnd else { return 0 }
    return min(inputEnd, MeetingAudioBuffer.advance(streamStart, by: timeline.producedThroughSample))
  }

  func append(_ samples: ArraySlice<Float>, at start: Int) throws {
    guard !samples.isEmpty else { return }
    let (end, overflow) = start.addingReportingOverflow(samples.count)
    guard !finished, start >= 0, !overflow else { throw DictationError.invalidAudio("Invalid speaker timeline.") }
    if streamStart == nil { streamStart = start }
    let previous = inputEnd ?? start
    guard end > previous else { return }
    if start > previous {
      let gap = start - previous
      guard gap <= 30 * ParakeetConstants.sampleRate else { throw DictationError.invalidAudio("Playback gap too long.") }
      try push(Array(repeating: 0, count: gap)[...])
    }
    try push(samples.dropFirst(max(0, previous - start)))
    inputEnd = end
  }

  private func push(_ samples: ArraySlice<Float>) throws {
    var remaining = samples
    while !remaining.isEmpty {
      let count = min(remaining.count, Self.hop - (received - analyzed))
      let excess = audio.count + count - CommunitySpeakerModels.samples
      if excess > 0 { audio.removeFirst(excess) }
      audio.append(contentsOf: remaining.prefix(count))
      remaining = remaining.dropFirst(count)
      received += count
      if received - analyzed == Self.hop { try analyze() }
    }
  }

  private func analyze() throws {
    let window = try autoreleasepool { try model.analyze(audio) }
    tracker.observe(window, startingAt: received - audio.count)
    analyzed = received
    publish(through: received - Self.lookahead)
  }

  private func publish(through end: Int) {
    let stride = MeetingSpeakerTimeline.frameSamples
    while timeline.producedThroughSample < end {
      let midpoint = min(end - 1, timeline.producedThroughSample + stride / 2)
      timeline.append(tracker.activity(at: midpoint))
    }
  }

  func finish() throws {
    guard !finished else { return }
    finished = true
    if received > analyzed { try analyze() }
    publish(through: received)
    audio.removeAll()
  }

  func speaker(at start: Int, through end: Int) -> Int? {
    guard let streamStart, let inputEnd, start >= streamStart, end > start, end <= inputEnd else { return nil }
    return timeline.speaker(in: start - streamStart, through: end - streamStart)
  }
}

/// Match the local slots to running voice profiles. Simultaneous local speakers
/// cannot share an ID. The same slot can hold a new voice in the next window.
struct MeetingVoiceTracker {
  private static let minimumEnrollment = CommunitySpeakerModels.frameCount(seconds: 1)
  private static let fullWeight = Float(CommunitySpeakerModels.frameCount(seconds: 2))
  private static let maximumProfiles = 64

  // Empirical thresholds for the pinned Community-1 conversion. Reusing an
  // ID across distinct local slots requires stronger evidence than a match
  // against the voice profile accrued over the whole meeting.
  private static let crossSlotCosine: Float = 0.55
  private static let profileCosine: Float = 0.45
  private static let profileLogLikelihood: Float = 38
  private static let likelihoodScale: Float = 65

  private struct Profile {
    var vector: [Float]
    var rho: [Float]
    var weight: Float = 0

    init(_ voice: CommunitySpeakerModels.Voice) {
      vector = voice.vector
      rho = voice.rho
      include(voice)
    }

    mutating func include(_ voice: CommunitySpeakerModels.Voice) {
      // Give a two-second sample full weight and limit drift from brief interjections.
      let duration = min(1, Float(voice.frames.count) / MeetingVoiceTracker.fullWeight)
      let contribution = duration * duration
      weight += contribution
      let fraction = contribution / weight
      for i in vector.indices { vector[i] += fraction * (voice.vector[i] - vector[i]) }
      for i in rho.indices { rho[i] += fraction * (voice.rho[i] - rho[i]) }
    }
  }

  private struct Match {
    let stretch: Int
    let speaker: Int
    let score: Float
  }

  private let variance: [Float]
  private let logRatio: Float
  private var profiles: [Profile] = []
  private var last: [MeetingSpeakerTimeline.Activity] = []
  private var lastStart = 0

  init(variance: [Float]) {
    self.variance = variance
    logRatio = variance.reduce(0) { $0 + 2 * log1p($1) - log1p(2 * $1) }
  }

  func activity(at sample: Int) -> MeetingSpeakerTimeline.Activity {
    guard sample >= lastStart, sample - lastStart < CommunitySpeakerModels.samples else { return .silence }
    let index = (sample - lastStart) * CommunitySpeakerModels.frames / CommunitySpeakerModels.samples
    return last.indices.contains(index) ? last[index] : .silence
  }

  mutating func observe(_ window: CommunitySpeakerModels.Window, startingAt start: Int) {
    var candidates: [Match] = []
    for (index, voice) in window.voices.enumerated() {
      for (id, profile) in profiles.enumerated() {
        let score = similarity(voice, profile)
        if score > 0 { candidates.append(Match(stretch: index, speaker: id, score: score)) }
      }
    }
    var ids: [Int: Int] = [:]
    // A change of local slot alone is weak evidence for a new person. Reuse
    // an ID only if both slots sound alike and were never active together.
    func compatible(_ voice: CommunitySpeakerModels.Voice, with id: Int) -> Bool {
      for (other, assigned) in ids where assigned == id {
        let prior = window.voices[other]
        guard prior.mask != voice.mask else { continue }
        let both = prior.mask | voice.mask
        guard !window.activity.contains(both) else { return false }
        let cosine = zip(voice.vector, prior.vector).reduce(Float(0)) { $0 + $1.0 * $1.1 }
        guard cosine >= Self.crossSlotCosine else { return false }
      }
      return true
    }

    for match in candidates.sorted(by: { $0.score > $1.score }) {
      guard ids[match.stretch] == nil, compatible(window.voices[match.stretch], with: match.speaker) else { continue }
      ids[match.stretch] = match.speaker
    }

    lastStart = start
    last = window.activity.map { $0 == 0 ? .silence : .ambiguous }
    let existingCount = profiles.count
    for (index, voice) in window.voices.enumerated() {
      // Two stretches can both become eligible in this update. The earlier
      // one was not a candidate when we matched the previous window.
      if ids[index] == nil {
        var best: Float = 0
        for id in existingCount..<profiles.count where compatible(voice, with: id) {
          let score = similarity(voice, profiles[id])
          if score > best {
            best = score
            ids[index] = id
          }
        }
      }
      if let id = ids[index] {
        profiles[id].include(voice)
      } else if voice.frames.count >= Self.minimumEnrollment, profiles.count < Self.maximumProfiles {
        // A brief reply can match a known voice, but is too short to establish
        // a reliable new identity. Wait for about one second of solo speech.
        ids[index] = profiles.count
        profiles.append(Profile(voice))
      }
      guard let id = ids[index] else { continue }
      for frame in voice.frames { last[frame] = .speaker(id) }
    }
  }

  // Blend cosine similarity with the diagonal PLDA log likelihood ratio
  // for a shared voice versus two distinct voices. PldaRho already scales
  // each coordinate by sqrt(variance). Both scores are centered at the
  // enrollment threshold for short windows.
  private func similarity(_ voice: CommunitySpeakerModels.Voice, _ profile: Profile) -> Float {
    var dot: Float = 0
    var squaredNorm: Float = 0
    for i in voice.vector.indices {
      dot += profile.vector[i] * voice.vector[i]
      squaredNorm += profile.vector[i] * profile.vector[i]
    }
    var ratio = logRatio
    for i in variance.indices {
      let x = voice.rho[i], y = profile.rho[i]
      ratio += (x + y) * (x + y) / (1 + 2 * variance[i]) - (x * x + y * y) / (1 + variance[i])
    }
    let cosine = dot / sqrt(max(1e-8, squaredNorm))
    return cosine - Self.profileCosine + (0.5 * ratio - Self.profileLogLikelihood) / Self.likelihoodScale
  }
}

struct MeetingSpeakerTimeline {
  static let frameSamples = 320
  private static let maximumFrames = 60 * ParakeetConstants.sampleRate / frameSamples

  enum Activity: Equatable {
    case silence
    case ambiguous
    case speaker(Int)
  }

  private var frames: [Activity] = []
  private var firstFrame = 0
  var producedThroughSample: Int { (firstFrame + frames.count) * Self.frameSamples }

  mutating func append(_ activity: Activity) {
    if frames.count < Self.maximumFrames {
      frames.append(activity)
    } else {
      frames[firstFrame % Self.maximumFrames] = activity
      firstFrame += 1
    }
  }

  func speaker(in start: Int, through end: Int) -> Int? {
    guard start >= 0, end > start else { return nil }
    let first = start / Self.frameSamples
    let last = (end - 1) / Self.frameSamples
    guard first >= firstFrame, last - firstFrame < frames.count else { return nil }

    var speaker: Int?
    var covered = 0
    for frame in first...last {
      switch frames[frame % Self.maximumFrames] {
      case .ambiguous:
        return nil
      case .silence:
        continue
      case .speaker(let candidate):
        if let speaker, speaker != candidate { return nil }
        speaker = candidate
        let lower = frame == first ? start % Self.frameSamples : 0
        let upper = frame == last ? (end - 1) % Self.frameSamples + 1 : Self.frameSamples
        covered += upper - lower
      }
    }
    // At either end of a phrase the recognizer may include some of the
    // adjacent pause. Accept 120 ms of speech if the rest is entirely quiet.
    let coverage = Double(covered) / Double(end - start)
    if coverage >= 0.6 || (covered >= 6 * Self.frameSamples && coverage >= 0.2) { return speaker }

    // A final token can extend to the end of a multi-second pause. Require
    // the same voice in the 120 ms before the word and its first three
    // frames, with no competing voice or overlap throughout the word.
    let precedingFrames = 6
    if let speaker, end - start >= ParakeetConstants.sampleRate, first - firstFrame >= precedingFrames {
      let onset = (first - precedingFrames)..<(first + 3)
      if onset.allSatisfy({ frames[$0 % Self.maximumFrames] == .speaker(speaker) }) { return speaker }
    }

    // The first word after a pause can lead the detected voice. Check up
    // to 500 ms ahead and 160 ms behind for a short word, without crossing
    // another voice, an overlap or the edge of the processed timeline.
    guard end - start <= ParakeetConstants.sampleRate / 2 else { return nil }
    let lower = max(firstFrame, first - 8)
    let upper = min(firstFrame + frames.count - 1, last + 25)
    var supportingFrames = 0
    for frame in lower...upper {
      switch frames[frame % Self.maximumFrames] {
      case .ambiguous:
        return nil
      case .silence:
        continue
      case .speaker(let candidate):
        if let speaker, speaker != candidate { return nil }
        speaker = candidate
        supportingFrames += 1
      }
    }
    return supportingFrames >= 3 ? speaker : nil
  }
}
