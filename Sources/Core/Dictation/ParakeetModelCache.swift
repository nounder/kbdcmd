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
      let descriptor = try openRegularFile(at: url)
      let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      defer { try? handle.close() }

      var hash = SHA256()
      var bytesRead = 0
      while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 1_048_576) }), !chunk.isEmpty {
        try Task.checkCancellation()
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
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as ParakeetModelCache.SnapshotWriteError {
      throw error
    } catch let error as DictationError {
      throw error
    } catch {
      throw DictationError.modelIntegrityFailed("could not read \(path): \(error.localizedDescription)")
    }
  }

  func cloneVerified(from source: URL, into destination: URL) throws -> Bool {
    let descriptor = try openRegularFile(at: source)
    defer { close(descriptor) }
    // Clone from the opened file and verify the private clone Core ML will read.
    guard fclonefileat(descriptor, AT_FDCWD, destination.path, UInt32(CLONE_NOOWNERCOPY)) == 0 else {
      let code = errno
      if code == ENOTSUP || code == EXDEV || code == ENOSYS { return false }
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    guard chmod(destination.path, 0o400) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    try verify(at: destination)
    return true
  }

  private func openRegularFile(at url: URL) throws -> Int32 {
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else {
      throw DictationError.modelIntegrityFailed("could not open \(path)")
    }
    var entry = stat()
    guard fstat(descriptor, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG,
      entry.st_size == byteSize
    else {
      close(descriptor)
      throw DictationError.modelIntegrityFailed("unexpected file type or size for \(path)")
    }
    return descriptor
  }
}

enum ParakeetModelCache {
  struct SnapshotWriteError: LocalizedError {
    let underlying: Error
    var errorDescription: String? { "Could not stage verified model data: \(underlying.localizedDescription)" }
  }

  // Keep the compiled model path stable so Core ML can reuse device specialization.
  static var snapshotRoot: URL {
    FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("org.libred.kbdcmd.verified-models", isDirectory: true)
  }

  /// Holds a shared lease while Core ML may read the staged files.
  final class LoadSnapshot: Sendable {
    let directory: URL
    let vocabularyData: Data?
    private let lease: FileHandle

    init(cache: URL, files: [ModelArtifact], key: String, root: URL = ParakeetModelCache.snapshotRoot) throws {
      lease = try ParakeetModelCache.openSnapshotLease(in: root, operation: LOCK_SH)
      directory = root.appendingPathComponent(key, isDirectory: true)
      try ParakeetModelCache.requireDirectory(cache)
      if let vocabulary = files.first(where: { $0.path == ParakeetModelFiles.vocabulary }) {
        var data = Data()
        try vocabulary.verify(at: vocabulary.location(in: cache)) { data.append($0) }
        vocabularyData = data
      } else {
        vocabularyData = nil
      }

      let compiled = files.filter { $0.path != ParakeetModelFiles.vocabulary }
      if FileManager.default.fileExists(atPath: directory.path) {
        do {
          try ParakeetModelCache.verify(at: directory, files: compiled)
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          // Repair only while no other loader is using the files.
          try ParakeetModelCache.lockSnapshot(lease, operation: LOCK_EX | LOCK_NB)
          if (try? ParakeetModelCache.verify(at: directory, files: compiled)) == nil {
            try Task.checkCancellation()
            try ParakeetModelCache.stageSnapshot(from: cache, files: compiled, at: directory, replacing: true)
          }
          try ParakeetModelCache.lockSnapshot(lease, operation: LOCK_SH)
        }
      } else {
        try ParakeetModelCache.stageSnapshot(from: cache, files: compiled, at: directory, replacing: false)
      }
    }
  }

  static func deleteSnapshots(in root: URL = snapshotRoot, _ body: () throws -> Void) throws {
    let lease = try openSnapshotLease(in: root, operation: LOCK_EX | LOCK_NB)
    defer { try? lease.close() }
    try body()
    for entry in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
      where entry.lastPathComponent != ".lock"
    {
      try FileManager.default.removeItem(at: entry)
    }
  }

  private static func openSnapshotLease(in root: URL, operation: Int32) throws -> FileHandle {
    if mkdir(root.path, 0o700) != 0, errno != EEXIST {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    try requireDirectory(root)
    var entry = stat()
    guard lstat(root.path, &entry) == 0, entry.st_uid == geteuid(), entry.st_mode & 0o077 == 0 else {
      throw DictationError.processingFailed("the verified model staging directory is unsafe")
    }
    let lockPath = root.appendingPathComponent(".lock").path
    let descriptor = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let lease = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    guard fstat(descriptor, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG else {
      throw DictationError.processingFailed("the verified model lock is unsafe")
    }
    try lockSnapshot(lease, operation: operation)
    return lease
  }

  private static func lockSnapshot(_ lease: FileHandle, operation: Int32) throws {
    while flock(lease.fileDescriptor, operation) != 0 {
      let code = errno
      if code == EINTR { continue }
      if code == EWOULDBLOCK {
        throw DictationError.processingFailed("another process is using the model")
      }
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
  }

  private static func stageSnapshot(
    from cache: URL, files: [ModelArtifact], at destination: URL, replacing: Bool
  ) throws {
    let root = destination.deletingLastPathComponent()
    var template = root.appendingPathComponent(".staging.XXXXXX").path.utf8CString
    let path = template.withUnsafeMutableBufferPointer { buffer in
      buffer.baseAddress.flatMap { mkdtemp($0) }.map { String(cString: $0) }
    }
    guard let path else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let staged = URL(fileURLWithPath: path, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: staged) }
    for file in files {
      let source = try file.location(in: cache)
      let target = try file.location(in: staged)
      try requireDirectory(source.deletingLastPathComponent())
      try createDirectory(target.deletingLastPathComponent())
      if try file.cloneVerified(from: source, into: target) { continue }

      let descriptor = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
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

    if replacing {
      try publish(staged, at: destination)
    } else if renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
      let code = errno
      guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
      // Another loader published a snapshot while this one was being staged.
      try verify(at: destination, files: files)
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
