import Foundation
import Testing

@testable import Core

struct ParakeetModelCacheTests {
  private let artifact = ModelArtifact(
    path: "Encoder.mlmodelc/weights/weight.bin", byteSize: 3,
    sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

  @Test func settingsInventoryDistinguishesPartialFilesAndEncoderPrecisions() async throws {
    let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(await ModelDownloader.fileAvailability(precision: .int8, in: directory) == .missing)

    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    for name in ParakeetModelFiles.required(precision: .int8) {
      let url = directory.appendingPathComponent(name)
      if name == ParakeetModelFiles.vocabulary {
        try Data().write(to: url)
      } else {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
      }
    }
    #expect(await ModelDownloader.fileAvailability(precision: .int8, in: directory) == .incomplete)
    try Data(String(repeating: "0", count: 40).utf8).write(to: directory.appendingPathComponent(".complete-int8"))
    #expect(await ModelDownloader.fileAvailability(precision: .int8, in: directory) == .incomplete)
    try Data(ParakeetModelManifest.revision.utf8).write(to: directory.appendingPathComponent(".complete-int8"))
    #expect(await ModelDownloader.fileAvailability(precision: .int8, in: directory) == .ready)
    #expect(await ModelDownloader.fileAvailability(precision: .int4, in: directory) == .incomplete)

    try FileManager.default.removeItem(at: directory.appendingPathComponent(ParakeetModelFiles.vocabulary))
    #expect(await ModelDownloader.fileAvailability(precision: .int8, in: directory) == .incomplete)
  }

  @Test func rejectsSameSizeCorruption() throws {
    try withTemporaryDirectory { cache in
      let file = try writeArtifact(in: cache)
      try ParakeetModelCache.verify(at: cache, files: [artifact])

      try Data("abd".utf8).write(to: file)
      #expect(throws: DictationError.self) {
        try ParakeetModelCache.verify(at: cache, files: [artifact])
      }
      let copy = cache.appendingPathComponent("staged.bin")
      #expect(!ParakeetModelCache.copyVerified(artifact, from: cache, into: copy))
      #expect(!FileManager.default.fileExists(atPath: copy.path))
    }
  }

  @Test func detectsReplacementAfterVerification() throws {
    try withTemporaryDirectory { cache in
      let file = try writeArtifact(in: cache)
      let verification = try ParakeetModelCache.verify(at: cache, files: [artifact])
      try verification.requireUnchanged()
      try Data("abc".utf8).write(to: file, options: .atomic)

      #expect(throws: ParakeetModelCache.ChangedDuringLoad.self) {
        try verification.requireUnchanged()
      }
      try ParakeetModelCache.verify(at: cache, files: [artifact])
    }
  }

  @Test func copiesVerifiedFilesAndRetainsTheVerifiedVocabularyBytes() throws {
    try withTemporaryDirectory { cache in
      let file = try writeArtifact(in: cache)
      let vocabulary = ModelArtifact(path: ParakeetModelFiles.vocabulary, byteSize: 3, sha256: artifact.sha256)
      let vocabularyURL = try vocabulary.location(in: cache)
      let original = Data("abc".utf8)
      try original.write(to: vocabularyURL)

      let root = cache.appendingPathComponent("snapshots", isDirectory: true)
      let snapshot = try ParakeetModelCache.LoadSnapshot(
        cache: cache, files: [artifact, vocabulary], key: "fixture", root: root)
      try Data("new".utf8).write(to: file)
      #expect(try Data(contentsOf: artifact.location(in: snapshot.directory)) == original)
      #expect(snapshot.vocabularyData == original)

      let reused = try ParakeetModelCache.LoadSnapshot(
        cache: cache, files: [artifact, vocabulary], key: "fixture", root: root)
      #expect(reused.directory == snapshot.directory)
      #expect(try Data(contentsOf: artifact.location(in: reused.directory)) == original)
      try Data("new".utf8).write(to: vocabularyURL)
      #expect(throws: DictationError.self) {
        try ParakeetModelCache.LoadSnapshot(cache: cache, files: [artifact, vocabulary], key: "fixture", root: root)
      }
    }
  }

  @Test func repairsAnInvalidSnapshotAfterItsLeaseEnds() throws {
    try withTemporaryDirectory { cache in
      _ = try writeArtifact(in: cache)
      let root = cache.appendingPathComponent("snapshots", isDirectory: true)
      let stagedFile: URL
      do {
        let snapshot = try ParakeetModelCache.LoadSnapshot(
          cache: cache, files: [artifact], key: "repair", root: root)
        stagedFile = try artifact.location(in: snapshot.directory)
      }
      try FileManager.default.removeItem(at: stagedFile)
      try Data("new".utf8).write(to: stagedFile)
      let repaired = try ParakeetModelCache.LoadSnapshot(
        cache: cache, files: [artifact], key: "repair", root: root)
      #expect(try artifact.location(in: repaired.directory) == stagedFile)
      #expect(try Data(contentsOf: stagedFile) == Data("abc".utf8))
    }
  }

  @Test func deletionPreservesFilesUntilTheLastSnapshotLeaseEnds() throws {
    try withTemporaryDirectory { cache in
      _ = try writeArtifact(in: cache)
      let root = cache.appendingPathComponent("snapshots", isDirectory: true)
      let staged: URL
      do {
        let snapshot = try ParakeetModelCache.LoadSnapshot(
          cache: cache, files: [artifact], key: "leased", root: root)
        staged = snapshot.directory
        withExtendedLifetime(snapshot) {
          #expect(throws: DictationError.self) {
            try ParakeetModelCache.deleteSnapshots(in: root) {
              Issue.record("Deletion ran while a model held a shared lease")
            }
          }
          #expect(FileManager.default.fileExists(atPath: staged.path))
        }
      }

      try ParakeetModelCache.deleteSnapshots(in: root) {}
      #expect(!FileManager.default.fileExists(atPath: staged.path))
      #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(".lock").path))
    }
  }

  @Test func rejectsUnexpectedFilesInCompiledModel() throws {
    try withTemporaryDirectory { cache in
      let file = try writeArtifact(in: cache)
      let extra = file.deletingLastPathComponent().appendingPathComponent("extra.bin")
      try Data().write(to: extra)
      #expect(throws: DictationError.self) {
        try ParakeetModelCache.verify(at: cache, files: [artifact])
      }
    }
  }

  @Test func rejectsLinkedFilesAndFoldersEvenWhenBytesMatch() throws {
    try withTemporaryDirectory { directory in
      let fileManager = FileManager.default
      let cache = directory.appendingPathComponent("cache")
      let outside = directory.appendingPathComponent("elsewhere")
      let source = try writeArtifact(in: outside)
      let file = try artifact.location(in: cache)
      let weights = file.deletingLastPathComponent()

      try fileManager.createDirectory(at: weights, withIntermediateDirectories: true)
      try fileManager.createSymbolicLink(at: file, withDestinationURL: source)
      #expect(throws: DictationError.self) {
        try ParakeetModelCache.verify(at: cache, files: [artifact])
      }

      try fileManager.removeItem(at: weights)
      try fileManager.createSymbolicLink(at: weights, withDestinationURL: source.deletingLastPathComponent())
      #expect(throws: DictationError.self) {
        try ParakeetModelCache.verify(at: cache, files: [artifact])
      }
    }
  }

  @Test func rejectsPathsOutsideTheCache() throws {
    let root = FileManager.default.temporaryDirectory
    for path in ["../weights.bin", "/weights.bin", "Encoder.mlmodelc/../weights.bin"] {
      let invalid = ModelArtifact(path: path, byteSize: artifact.byteSize, sha256: artifact.sha256)
      #expect(throws: DictationError.self) { try invalid.location(in: root) }
    }
  }

  @Test func publishesReplacementWithoutOverwritingTheExistingDirectory() throws {
    try withTemporaryDirectory { directory in
      let cache = directory.appendingPathComponent("cache")
      let staging = directory.appendingPathComponent("staging")
      let original = try writeArtifact(in: cache)
      try Data("old".utf8).write(to: original)
      _ = try writeArtifact(in: staging)

      try ParakeetModelCache.publish(staging, at: cache)
      try ParakeetModelCache.verify(at: cache, files: [artifact])
      let swappedOut = try artifact.location(in: staging)
      #expect(try Data(contentsOf: swappedOut) == Data("old".utf8))
    }
  }

  private func writeArtifact(in directory: URL) throws -> URL {
    let file = try artifact.location(in: directory)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("abc".utf8).write(to: file)
    return file
  }

  private func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
    let fileManager = FileManager.default
    let directory = fileManager.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent(UUID().uuidString)
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? fileManager.removeItem(at: directory) }
    try body(directory)
  }
}
