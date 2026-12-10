import Darwin
import Foundation

/// Keeps committed speech-model input available for a bounded, local second pass.
/// File descriptors are private to the process and have no directory entries.
public final class MeetingRefinementAudio: @unchecked Sendable {
  static let maximumSamples = 3_600 * ParakeetConstants.sampleRate
  private static let maximumCommits = 16_384
  private static let sampleBytes = MemoryLayout<Float>.stride

  private struct Extent {
    var samples: Range<Int>
    let captureStartSample: Int
  }

  private struct Track {
    let file: FileHandle
    var extents: [Extent] = []

    mutating func record(_ samples: Range<Int>, captureStartSample: Int) {
      if let previous = extents.last, previous.samples.upperBound == samples.lowerBound,
        previous.captureStartSample == captureStartSample
      {
        extents[extents.count - 1].samples = previous.samples.lowerBound..<samples.upperBound
      } else {
        extents.append(Extent(samples: samples, captureStartSample: captureStartSample))
      }
    }
  }

  private enum ScratchError: LocalizedError {
    case closed, invalidCommit, storageLimit

    var errorDescription: String? {
      switch self {
      case .closed: return "The temporary meeting audio is unavailable."
      case .invalidCommit: return "The temporary meeting audio could not be aligned."
      case .storageLimit: return "The temporary meeting audio reached its storage limit."
      }
    }
  }

  private let lock = NSLock()
  private var tracks: [MeetingAudioSource: Track] = [:]
  private var committedThrough = 0
  private var commitEnds: [Int] = []

  public convenience init() throws {
    try self.init(directory: FileManager.default.temporaryDirectory)
  }

  init(directory: URL) throws {
    for source in MeetingAudioSource.allCases {
      tracks[source] = Track(file: try Self.openUnlinkedFile(in: directory))
    }
  }

  public var isAvailable: Bool {
    lock.withLock { !tracks.isEmpty }
  }

  public func close() {
    lock.withLock { discard() }
  }

  func boundaries() -> [Int] {
    lock.withLock { commitEnds }
  }

  /// Offsets use the active-audio clock. Padding before a capture's first
  /// sample and frames already committed during a preceding capture are skipped.
  func append(
    tracks input: [MeetingAudioSource: [Float]], startSample: Int, frameCount: Int, captureStartSample: Int = 0
  ) throws {
    try lock.withLock {
      guard !tracks.isEmpty else { throw ScratchError.closed }
      do {
        let (end, overflow) = startSample.addingReportingOverflow(frameCount)
        guard !overflow, frameCount >= 0, captureStartSample >= 0,
          input.values.allSatisfy({ $0.count >= frameCount })
        else { throw ScratchError.invalidCommit }
        guard end <= Self.maximumSamples else { throw ScratchError.storageLimit }
        let start = max(startSample, captureStartSample, committedThrough)
        guard start < end else { return }
        if !input.isEmpty {
          guard commitEnds.count < Self.maximumCommits else { throw ScratchError.storageLimit }
          let range = start..<end
          let sourceFrames = (start - startSample)..<frameCount
          for (source, samples) in input {
            guard var track = tracks[source] else { throw ScratchError.closed }
            try Self.write(samples, frames: sourceFrames, to: track.file.fileDescriptor, at: start)
            track.record(range, captureStartSample: captureStartSample)
            tracks[source] = track
          }
          commitEnds.append(end)
        }
        committedThrough = end
      } catch {
        discard()
        throw error
      }
    }
  }

  /// A requested window needs continuous audio from one capture on that track.
  /// The sparse gaps between extents are never fed to the refinement decoder.
  func read(source: MeetingAudioSource, range: Range<Int>) throws -> [Float]? {
    try lock.withLock {
      guard let track = tracks[source], !range.isEmpty, range.lowerBound >= 0,
        range.upperBound <= Self.maximumSamples, range.count <= ParakeetConstants.maxModelSamples,
        track.extents.contains(where: {
          $0.samples.lowerBound <= range.lowerBound && $0.samples.upperBound >= range.upperBound
        })
      else { return nil }
      do {
        return try Self.read(track.file.fileDescriptor, range: range)
      } catch {
        discard()
        throw error
      }
    }
  }

  private func discard() {
    tracks.removeAll()
    commitEnds.removeAll()
  }

  private static func openUnlinkedFile(in directory: URL) throws -> FileHandle {
    var path = directory.appendingPathComponent("kbdcmd-meeting-refinement.XXXXXX").path.utf8CString
    return try path.withUnsafeMutableBufferPointer { buffer in
      guard let filename = buffer.baseAddress else { throw ioError(EINVAL) }
      let descriptor = mkostemp(filename, O_CLOEXEC)
      guard descriptor >= 0 else { throw ioError(errno) }
      guard unlink(filename) == 0 else {
        let error = ioError(errno)
        _ = Darwin.close(descriptor)
        throw error
      }
      return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
  }

  private static func write(_ samples: [Float], frames: Range<Int>, to descriptor: Int32, at start: Int) throws {
    try samples.withUnsafeBytes { bytes in
      guard let base = bytes.baseAddress else { throw ScratchError.invalidCommit }
      let source = base.advanced(by: frames.lowerBound * sampleBytes)
      let byteCount = frames.count * sampleBytes
      let offset = start * sampleBytes
      var written = 0
      while written < byteCount {
        let chunk = pwrite(descriptor, source.advanced(by: written), byteCount - written, off_t(offset + written))
        if chunk < 0, errno == EINTR { continue }
        guard chunk > 0 else { throw ioError(chunk == 0 ? EIO : errno) }
        written += chunk
      }
    }
  }

  private static func read(_ descriptor: Int32, range: Range<Int>) throws -> [Float] {
    var samples = [Float](repeating: 0, count: range.count)
    try samples.withUnsafeMutableBytes { bytes in
      guard let base = bytes.baseAddress else { throw ScratchError.invalidCommit }
      let offset = range.lowerBound * sampleBytes
      var received = 0
      while received < bytes.count {
        let chunk = pread(descriptor, base.advanced(by: received), bytes.count - received, off_t(offset + received))
        if chunk < 0, errno == EINTR { continue }
        guard chunk > 0 else { throw ioError(chunk == 0 ? EIO : errno) }
        received += chunk
      }
    }
    return samples
  }

  private static func ioError(_ code: Int32) -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
  }
}
