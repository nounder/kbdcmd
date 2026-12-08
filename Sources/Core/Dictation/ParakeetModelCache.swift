import CryptoKit
import Darwin
import Foundation

struct ModelArtifact {
  let path: String
  let byteSize: Int
  let sha256: String

  func location(in directory: URL) throws -> URL {
    let components = path.components(separatedBy: "/")
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
    guard components.allSatisfy({
      !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy { allowed.contains($0) }
    }) else {
      throw DictationError.modelIntegrityFailed("invalid manifest path: \(path)")
    }
    return components.reduce(directory) { $0.appendingPathComponent($1) }
  }

  func verify(at url: URL, consume: (Data) throws -> Void = { _ in }) throws {
    do {
      let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard descriptor >= 0 else {
        throw DictationError.modelIntegrityFailed("could not open \(path)")
      }
      let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      defer { try? handle.close() }
      var entry = stat()
      guard fstat(descriptor, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG,
        entry.st_size == byteSize
      else {
        throw DictationError.modelIntegrityFailed("unexpected file type or size for \(path)")
      }

      var hash = SHA256()
      var bytesRead = 0
      while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
        bytesRead += chunk.count
        guard bytesRead <= byteSize else {
          throw DictationError.modelIntegrityFailed("unexpected file size for \(path)")
        }
        hash.update(data: chunk)
        try consume(chunk)
      }
      let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
      guard bytesRead == byteSize, actual == sha256 else {
        throw DictationError.modelIntegrityFailed("SHA-256 mismatch for \(path)")
      }
    } catch let error as ParakeetModelCache.SnapshotWriteError {
      throw error
    } catch let error as DictationError {
      throw error
    } catch {
      throw DictationError.modelIntegrityFailed("could not read \(path): \(error.localizedDescription)")
    }
  }
}

enum ParakeetModelCache {
  struct SnapshotWriteError: LocalizedError {
    let underlying: Error
    var errorDescription: String? { "Could not stage verified model data: \(underlying.localizedDescription)" }
  }

  /// Owns the verified copy for as long as Core ML may read from it.
  final class LoadSnapshot {
    let directory: URL
    let vocabularyData: Data?

    init(cache: URL, files: [ModelArtifact]) throws {
      let temporaryDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      var template = temporaryDirectory.appendingPathComponent("kbdcmd-model.XXXXXX").path.utf8CString
      let path = template.withUnsafeMutableBufferPointer { buffer in
        buffer.baseAddress.flatMap { mkdtemp($0) }.map { String(cString: $0) }
      }
      guard let path else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
      directory = URL(fileURLWithPath: path, isDirectory: true)
      var vocabulary: Data?
      do {
        try ParakeetModelCache.requireDirectory(cache)
        for file in files {
          let source = try file.location(in: cache)
          try ParakeetModelCache.requireDirectory(source.deletingLastPathComponent())
          if file.path == ParakeetModelFiles.vocabulary {
            var data = Data()
            try file.verify(at: source) { data.append($0) }
            vocabulary = data
            continue
          }
          let destination = try file.location(in: directory)
          try ParakeetModelCache.createDirectory(destination.deletingLastPathComponent())
          let descriptor = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
          guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
          let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
          try file.verify(at: source) { chunk in
            do {
              try output.write(contentsOf: chunk)
            } catch {
              throw SnapshotWriteError(underlying: error)
            }
          }
          guard fchmod(descriptor, 0o400) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
          }
          try output.close()
        }
      } catch {
        try? FileManager.default.removeItem(at: directory)
        throw error
      }
      vocabularyData = vocabulary
    }

    deinit {
      try? FileManager.default.removeItem(at: directory)
    }
  }

  struct ChangedDuringLoad: LocalizedError {
    var errorDescription: String? { "Model files changed during verification or loading. Try again." }
  }

  struct Verification {
    fileprivate let entries: [URL: EntryIdentity]

    func requireUnchanged() throws {
      for (url, expected) in entries {
        guard (try? EntryIdentity(at: url)) == expected else {
          throw ChangedDuringLoad()
        }
      }
    }
  }

  fileprivate struct EntryIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int

    init(at url: URL) throws {
      var entry = stat()
      guard lstat(url.path, &entry) == 0 else {
        throw DictationError.modelIntegrityFailed("model entry disappeared: \(url.lastPathComponent)")
      }
      device = entry.st_dev
      inode = entry.st_ino
      size = entry.st_size
      modifiedSeconds = entry.st_mtimespec.tv_sec
      modifiedNanos = entry.st_mtimespec.tv_nsec
      changedSeconds = entry.st_ctimespec.tv_sec
      changedNanos = entry.st_ctimespec.tv_nsec
    }
  }

  /// Checks the files and the full contents of each compiled model directory
  /// before passing it to Core ML. Other encoder variants may share the cache.
  @discardableResult
  static func verify(at directory: URL, files: [ModelArtifact]) throws -> Verification {
    try requireDirectory(directory)
    var entries = [directory: try EntryIdentity(at: directory)]
    var expectedChildren: [String: Set<String>] = [:]
    for file in files {
      let url = try file.location(in: directory)
      try requireDirectory(url.deletingLastPathComponent())
      let components = file.path.components(separatedBy: "/")
      for index in 1..<components.count {
        let parentPath = components.prefix(index).joined(separator: "/")
        let parent = directory.appendingPathComponent(parentPath)
        if entries[parent] == nil { entries[parent] = try EntryIdentity(at: parent) }
        expectedChildren[parentPath, default: []].insert(components[index])
      }
      entries[url] = try EntryIdentity(at: url)
      do {
        try file.verify(at: url)
      } catch {
        try Verification(entries: entries).requireUnchanged()
        throw error
      }
    }
    let verification = Verification(entries: entries)
    for (parent, expected) in expectedChildren {
      let path = directory.appendingPathComponent(parent).path
      guard let children = try? FileManager.default.contentsOfDirectory(atPath: path),
        Set(children) == expected
      else {
        try verification.requireUnchanged()
        throw DictationError.modelIntegrityFailed("unexpected contents in \(parent)")
      }
    }
    try verification.requireUnchanged()
    return verification
  }

  static func copyVerified(
    _ file: ModelArtifact, from cache: URL, into destination: URL
  ) -> Bool {
    let fileManager = FileManager.default
    do {
      let source = try file.location(in: cache)
      try requireDirectory(source.deletingLastPathComponent())
      let attributes = try fileManager.attributesOfItem(atPath: source.path)
      guard attributes[.type] as? FileAttributeType == .typeRegular,
        attributes[.size] as? Int == file.byteSize
      else { return false }
      try fileManager.copyItem(at: source, to: destination)
      try file.verify(at: destination)
      return true
    } catch {
      try? fileManager.removeItem(at: destination)
      return false
    }
  }

  static func requireDirectory(_ url: URL) throws {
    let path = url.standardizedFileURL
    guard (try? FileManager.default.attributesOfItem(atPath: path.path)[.type]) as? FileAttributeType == .typeDirectory,
      path.resolvingSymlinksInPath().path == path.path
    else {
      throw DictationError.modelIntegrityFailed("model folder is missing or unsafe: \(path.lastPathComponent)")
    }
  }

  static func createDirectory(_ url: URL) throws {
    let fileManager = FileManager.default
    if !fileManager.fileExists(atPath: url.path) {
      try createDirectory(url.deletingLastPathComponent())
      try fileManager.createDirectory(at: url, withIntermediateDirectories: false)
    }
    try requireDirectory(url)
  }

  /// Publish the complete model together with its marker and keep the old
  /// cache intact if the replacement fails.
  static func publish(_ staged: URL, at destination: URL) throws {
    try requireDirectory(destination.deletingLastPathComponent())
    let fileManager = FileManager.default
    if fileManager.fileExists(atPath: destination.path) {
      try requireDirectory(destination)
      guard renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
        let code = errno
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
      }
    } else {
      try fileManager.moveItem(at: staged, to: destination)
    }
  }
}
