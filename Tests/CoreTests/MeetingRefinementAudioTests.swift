import Foundation
import Testing

@testable import Core

struct MeetingRefinementAudioTests {
  @Test func writesOnlyCommittedSamplesAndTrimsOverlappingPadding() throws {
    let audio = try MeetingRefinementAudio()
    defer { audio.close() }

    try audio.append(tracks: [.call: [0, 0, 0.125, 0.25, 0.375, 0.5, 0.875],
      .microphone: [0, 0, -0.125, -0.25, -0.375, -0.5, -0.875]], startSample: -2, frameCount: 6)
    try audio.append(tracks: [.call: [0, 0, 0.625, 0.75], .microphone: [0, 0, -0.625, -0.75]],
      startSample: 2, frameCount: 4)

    #expect(audio.boundaries() == [4, 6])
    #expect(try audio.read(source: .call, range: 0..<6) == [0.125, 0.25, 0.375, 0.5, 0.625, 0.75])
    #expect(try audio.read(source: .microphone, range: 2..<5) == [-0.375, -0.5, -0.625])
    #expect(try audio.read(source: .call, range: 0..<7) == nil)
  }

  @Test func rejectsReadsAcrossPausedCapturesOrSourceGaps() throws {
    let audio = try MeetingRefinementAudio()
    defer { audio.close() }

    try audio.append(tracks: [.call: [0.25, 0.5], .microphone: [-0.25, -0.5]], startSample: 0, frameCount: 2)
    try audio.append(tracks: [.call: [0, 0.75, 1]], startSample: 1, frameCount: 3, captureStartSample: 2)
    try audio.append(tracks: [.microphone: [-0.75, -1]], startSample: 4, frameCount: 2, captureStartSample: 2)
    try audio.append(tracks: [.call: [0.25]], startSample: 7, frameCount: 1, captureStartSample: 2)

    #expect(audio.boundaries() == [2, 4, 6, 8])
    #expect(try audio.read(source: .call, range: 0..<4) == nil)
    #expect(try audio.read(source: .call, range: 2..<4) == [0.75, 1])
    #expect(try audio.read(source: .microphone, range: 1..<5) == nil)
    #expect(try audio.read(source: .microphone, range: 4..<6) == [-0.75, -1])
    #expect(try audio.read(source: .call, range: 3..<8) == nil)
    #expect(try audio.read(source: .call, range: 7..<8) == [0.25])
  }

  @Test func scratchHasNoVisibleFilesAndCloseIsIdempotent() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: directory) }
    let audio = try MeetingRefinementAudio(directory: directory)

    try audio.append(tracks: [.call: [0.5]], startSample: 0, frameCount: 1)
    #expect(audio.isAvailable)
    #expect(try files.contentsOfDirectory(atPath: directory.path).isEmpty)

    audio.close()
    audio.close()
    #expect(!audio.isAvailable)
    #expect(audio.boundaries().isEmpty)
    #expect(try audio.read(source: .call, range: 0..<1) == nil)
    #expect(throws: (any Error).self) {
      try audio.append(tracks: [.call: [0.75]], startSample: 1, frameCount: 1)
    }
  }

  @Test func keepsRetainedAudioWhenLaterCommitsStartAfterTheLimit() throws {
    let audio = try MeetingRefinementAudio()
    try audio.append(tracks: [.call: [0.5]], startSample: 0, frameCount: 1)

    try audio.append(tracks: [.microphone: [0.75]], startSample: MeetingRefinementAudio.maximumSamples, frameCount: 1)

    #expect(audio.isAvailable)
    #expect(try audio.read(source: .call, range: 0..<1) == [0.5])
    #expect(audio.boundaries() == [1])
  }

  @Test func clipsACommitAtTheLimitAndKeepsItsCoveredPrefix() throws {
    let audio = try MeetingRefinementAudio()
    let limit = MeetingRefinementAudio.maximumSamples
    try audio.append(tracks: [.call: [0.25]], startSample: limit - 3, frameCount: 1)
    try audio.append(tracks: [.call: [0.5, 0.75, 1], .microphone: [-0.5, -0.75, -1]],
      startSample: limit - 2, frameCount: 3)
    try audio.append(tracks: [.call: [0.875]], startSample: limit + 1, frameCount: 1)

    #expect(audio.isAvailable)
    #expect(audio.boundaries() == [limit - 2, limit])
    #expect(try audio.read(source: .call, range: (limit - 3)..<limit) == [0.25, 0.5, 0.75])
    #expect(try audio.read(source: .microphone, range: (limit - 2)..<limit) == [-0.5, -0.75])
    #expect(try audio.read(source: .call, range: (limit - 1)..<(limit + 1)) == nil)
  }
}
