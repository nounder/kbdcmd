import Darwin
import Foundation

public enum MeetingOptionalModel: String, CaseIterable, Identifiable, Sendable {
  case neuralEcho
  case speakerDiarization

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .neuralEcho: return "LocalVQE"
    case .speakerDiarization: return "LS-EEND AMI"
    }
  }

  public var downloadSizeBytes: Int { manifest.download.byteSize }

  /// Whether Settings can offer removal, including an incomplete cache.
  public var hasDownloadedFiles: Bool { hasDownloadedFiles(in: Self.cacheDirectory) }

  /// A filesystem-only availability check. The model is hashed before loading.
  public var isDownloaded: Bool { isDownloaded(in: Self.cacheDirectory) }

  func hasDownloadedFiles(in root: URL) -> Bool {
    (try? requireMeetingModelRoot(root)) != nil
      && (try? ParakeetModelCache.requireDirectory(manifest.cacheURL(in: root))) != nil
  }

  func isDownloaded(in root: URL) -> Bool {
    fileAvailability(in: root) == .ready
  }

  func fileAvailability(in root: URL) -> ModelFileAvailability {
    guard hasDownloadedFiles(in: root) else { return .missing }
    let manifest = self.manifest
    return manifest.download.filesPresent(in: manifest.cacheURL(in: root)) ? .ready : .incomplete
  }

  static func installedFiles() async -> [Self: ModelFileAvailability] {
    let root = cacheDirectory
    return Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.fileAvailability(in: root)) })
  }

  func preparedURL(
    in cache: URL = Self.cacheDirectory, phase: @escaping @Sendable (ModelDownloadPhase) -> Void = { _ in }
  ) async throws -> URL {
    try await Self.store.prepare(manifest, in: cache, phase: phase)
  }

  var revision: String { manifest.revision }

  func cachedURL(in cache: URL = Self.cacheDirectory) async throws -> URL? {
    try await Self.store.cachedURL(manifest, in: cache)
  }

  func deleteDownloadedModel(in cache: URL = Self.cacheDirectory) async throws {
    try await Self.store.delete(manifest, in: cache)
  }

  private static let store = MeetingOptionalModelStore()
  private static var cacheDirectory: URL {
    ModelDownloader.modelsDirectory().deletingLastPathComponent()
      .appendingPathComponent("meeting-optional", isDirectory: true)
  }

  private var manifest: MeetingModelManifest {
    switch self {
    case .neuralEcho: return .localVQE
    case .speakerDiarization: return .lsEEND
    }
  }
}

private struct MeetingModelManifest: Sendable {
  let repository: String
  let revision: String
  let bundleName: String
  let remoteSubdirectory: String
  let artifacts: [ModelArtifact]

  func cacheURL(in root: URL) -> URL {
    root.appendingPathComponent("\(bundleName)-\(revision)", isDirectory: true)
  }

  var download: ModelArtifactDownload {
    let source = URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(remoteSubdirectory)")!
    let files = artifacts.map { file in
      ModelArtifact(path: "\(bundleName)/\(file.path)", byteSize: file.byteSize, sha256: file.sha256)
    }
    return ModelArtifactDownload(baseURL: source, files: files, allowsCurlFallback: true)
  }

  // Hashes cover complete file contents at the pinned export revisions.
  static let localVQE = Self(
    repository: "FluidInference/localvqe-coreml",
    revision: "4205430781c240397073d6f7bf676fb4c732fc12",
    bundleName: "localvqe-v1.3-4.8M-256ms.mlmodelc",
    remoteSubdirectory: "",
    artifacts: [
      ModelArtifact(path: "analytics/coremldata.bin", byteSize: 243,
        sha256: "a0e97d957f54c9a144993bfbb9d3d8320def9de35a77844e20fbf0703fa461c6"),
      ModelArtifact(path: "coremldata.bin", byteSize: 3_531,
        sha256: "9ac719cbfbc018ce1f1168062ee1629b77bd86f4881567bca8668591817f402f"),
      ModelArtifact(path: "model.mil", byteSize: 349_829,
        sha256: "11da4803a13bcc357550904fcbfeb4a169b0c4b38e529787aeed8a9b233c528c"),
      ModelArtifact(path: "weights/weight.bin", byteSize: 19_281_728,
        sha256: "fc5f290cbfb497718d9d9568ee965c352bfe4663bab49b30a10e91f8fcfff826"),
    ])

  static let lsEEND = Self(
    repository: "FluidInference/ls-eend-coreml",
    revision: "28ce1b1f8ef186729df63b3886fbaae7bc10c4a1",
    bundleName: "ls_eend_ami_500ms.mlmodelc",
    remoteSubdirectory: "optimized/ami/500ms/",
    artifacts: [
      ModelArtifact(path: "analytics/coremldata.bin", byteSize: 243,
        sha256: "8c8d6032e92c8c43fe974f203d4a9041453e83932bbc133eaa00605afe3464b4"),
      ModelArtifact(path: "coremldata.bin", byteSize: 1_395,
        sha256: "984dbda533de03f37b496d41400be4fb0cad97233106f868482ef79302526a38"),
      ModelArtifact(path: "metadata.json", byteSize: 6_999,
        sha256: "11887907e88625e0281a328f159125399ddc794ac1e5af03e6ab03f8e4244a6e"),
      ModelArtifact(path: "model.mil", byteSize: 239_859,
        sha256: "ba9a781d47ce033c41ad334e76d985fc067d7b6c338182f6e6d16e9b4289626b"),
      ModelArtifact(path: "weights/weight.bin", byteSize: 44_426_496,
        sha256: "97952c32e939e275869cf202b0079b5563cf071ca90b2df10a123d1f56e702c5"),
    ])
}

private actor MeetingOptionalModelStore {
  private var preparing: Set<URL> = []

  func cachedURL(_ manifest: MeetingModelManifest, in root: URL) throws -> URL? {
    try Task.checkCancellation()
    var entry = stat()
    if lstat(root.path, &entry) != 0, errno == ENOENT { return nil }
    try requireMeetingModelRoot(root)
    let cache = manifest.cacheURL(in: root)
    if lstat(cache.path, &entry) != 0, errno == ENOENT { return nil }
    try ParakeetModelCache.verify(at: cache, files: manifest.download.files)
    try Task.checkCancellation()
    return cache.appendingPathComponent(manifest.bundleName, isDirectory: true)
  }

  func prepare(
    _ manifest: MeetingModelManifest, in root: URL, phase: @escaping @Sendable (ModelDownloadPhase) -> Void
  ) async throws -> URL {
    try Task.checkCancellation()
    let cache = manifest.cacheURL(in: root)
    let model = cache.appendingPathComponent(manifest.bundleName, isDirectory: true)
    guard preparing.insert(cache).inserted else {
      throw DictationError.downloadFailed("this meeting model is already being prepared")
    }
    defer { preparing.remove(cache) }

    try createPrivateDirectory(root)
    let download = manifest.download
    if download.filesPresent(in: cache) {
      phase(.checkingFiles)
      if try verifyCache(cache, files: download.files) { return model }
    }

    try await download.stage(for: cache, report: phase) { staging in
      do {
        try ParakeetModelCache.publish(staging, at: cache)
      } catch {
        // Another process may have published the same verified revision.
        guard (try? verifyCache(cache, files: download.files)) == true else { throw error }
      }
    }
    return model
  }

  func delete(_ manifest: MeetingModelManifest, in root: URL) throws {
    try Task.checkCancellation()
    let cache = manifest.cacheURL(in: root)
    guard !preparing.contains(cache) else {
      throw DictationError.downloadFailed("wait for this meeting model download to finish")
    }
    var entry = stat()
    if lstat(root.path, &entry) != 0, errno == ENOENT { return }
    try requireMeetingModelRoot(root)
    if lstat(cache.path, &entry) != 0, errno == ENOENT { return }
    try ParakeetModelCache.requireDirectory(cache)

    // Hide the cache atomically before removing it. Other optional models
    // and the speech model live in separate directories and are untouched.
    let removed = root.appendingPathComponent(".remove-\(UUID().uuidString)", isDirectory: true)
    guard renamex_np(cache.path, removed.path, UInt32(RENAME_EXCL)) == 0 else {
      let code = errno
      if code == ENOENT { return }
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    do {
      try FileManager.default.removeItem(at: removed)
    } catch {
      _ = renamex_np(removed.path, cache.path, UInt32(RENAME_EXCL))
      throw error
    }
  }

  private func verifyCache(_ cache: URL, files: [ModelArtifact]) throws -> Bool {
    do {
      try ParakeetModelCache.verify(at: cache, files: files)
    } catch let error as ParakeetModelCache.ChangedDuringLoad {
      throw error
    } catch {
      return false
    }
    try Task.checkCancellation()
    return true
  }

  private func createPrivateDirectory(_ root: URL) throws {
    try ParakeetModelCache.createDirectory(root.deletingLastPathComponent())
    if mkdir(root.path, 0o700) != 0, errno != EEXIST {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    try requireMeetingModelRoot(root)
  }
}

private func requireMeetingModelRoot(_ root: URL) throws {
  try ParakeetModelCache.requireDirectory(root)
  var entry = stat()
  guard lstat(root.path, &entry) == 0, entry.st_uid == geteuid(), entry.st_mode & 0o077 == 0 else {
    throw DictationError.modelIntegrityFailed("the meeting model cache is unsafe")
  }
}
