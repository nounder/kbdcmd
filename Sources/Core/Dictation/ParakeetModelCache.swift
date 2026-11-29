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

  func verify(at url: URL) throws {
    do {
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      guard attributes[.type] as? FileAttributeType == .typeRegular,
        attributes[.size] as? Int == byteSize
      else {
        throw DictationError.modelIntegrityFailed("unexpected file type or size for \(path)")
      }

      let handle = try FileHandle(forReadingFrom: url)
      defer { try? handle.close() }
      var hash = SHA256()
      var bytesRead = 0
      while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
        bytesRead += chunk.count
        guard bytesRead <= byteSize else {
          throw DictationError.modelIntegrityFailed("unexpected file size for \(path)")
        }
        hash.update(data: chunk)
      }
      let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
      guard bytesRead == byteSize, actual == sha256 else {
        throw DictationError.modelIntegrityFailed("SHA-256 mismatch for \(path)")
      }
    } catch let error as DictationError {
      throw error
    } catch {
      throw DictationError.modelIntegrityFailed("could not read \(path): \(error.localizedDescription)")
    }
  }
}

enum ParakeetModelCache {
  /// Checks the files and the full contents of each compiled model directory
  /// before passing it to Core ML. Other encoder variants may share the cache.
  static func verify(at directory: URL, files: [ModelArtifact]) throws {
    try requireDirectory(directory)
    var expectedChildren: [String: Set<String>] = [:]
    for file in files {
      let url = try file.location(in: directory)
      try requireDirectory(url.deletingLastPathComponent())
      try file.verify(at: url)

      let components = file.path.components(separatedBy: "/")
      for index in 1..<components.count {
        let parent = components.prefix(index).joined(separator: "/")
        expectedChildren[parent, default: []].insert(components[index])
      }
    }
    for (parent, expected) in expectedChildren {
      let path = directory.appendingPathComponent(parent).path
      guard let children = try? FileManager.default.contentsOfDirectory(atPath: path),
        Set(children) == expected
      else {
        throw DictationError.modelIntegrityFailed("unexpected contents in \(parent)")
      }
    }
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
