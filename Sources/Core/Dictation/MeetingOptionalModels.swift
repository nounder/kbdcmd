import Darwin
import Foundation

public enum MeetingOptionalModel: String, CaseIterable, Identifiable, Sendable {
  case neuralEcho
  case speakerDiarization

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .neuralEcho: return "LocalVQE"
    case .speakerDiarization: return "pyannote Community-1"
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
    case .speakerDiarization: return .community
    }
  }
}

private struct MeetingModelManifest: Sendable {
  let repository: String
  let revision: String
  // A single compiled bundle (echo) or a directory of cooperating networks (labels).
  let cacheName: String
  let singleBundle: Bool
  let artifacts: [ModelArtifact]

  func cacheURL(in root: URL) -> URL {
    root.appendingPathComponent("\(cacheName)-\(revision)", isDirectory: true)
  }

  func modelURL(in cache: URL) -> URL {
    singleBundle ? cache.appendingPathComponent(cacheName, isDirectory: true) : cache
  }

  var download: ModelArtifactDownload {
    let source = URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/")!
    let files = singleBundle ? artifacts.map { file in
      ModelArtifact(path: "\(cacheName)/\(file.path)", byteSize: file.byteSize, sha256: file.sha256)
    } : artifacts
    return ModelArtifactDownload(baseURL: source, files: files, allowsCurlFallback: true)
  }

  // Hashes cover complete file contents at the pinned export revisions.
  static let localVQE = Self(
    repository: "FluidInference/localvqe-coreml",
    revision: "4205430781c240397073d6f7bf676fb4c732fc12",
    cacheName: "localvqe-v1.3-4.8M-256ms.mlmodelc",
    singleBundle: true,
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

  static let community = Self(
    repository: "FluidInference/speaker-diarization-coreml",
    revision: "7eab74f3463c736418d0eb10296261ae581146c9",
    cacheName: "pyannote-community-1",
    singleBundle: false,
    artifacts: [
      ModelArtifact(path: "Embedding.mlmodelc/analytics/coremldata.bin", byteSize: 243,
        sha256: "8d6706436639b53830b4dbe8aaf9c9a843f7f582d63e16f3cb8bb7c6ccd58682"),
      ModelArtifact(path: "Embedding.mlmodelc/coremldata.bin", byteSize: 704,
        sha256: "4a705bac27d151d9642f37609296042a15602a42253039e0921dc9e75da7e004"),
      ModelArtifact(path: "Embedding.mlmodelc/metadata.json", byteSize: 2_818,
        sha256: "1854371eb6b438fb8aeac96afb45c999af7902581c06afdfcd7ff3cb1ce66be5"),
      ModelArtifact(path: "Embedding.mlmodelc/model.mil", byteSize: 78_432,
        sha256: "22fa958aef72a561c21f874a07cbdcd30fdf40ee961c0bc2fb67c119273b46d3"),
      ModelArtifact(path: "Embedding.mlmodelc/weights/weight.bin", byteSize: 13_412_288,
        sha256: "99356b2985b8d43880a657024d941d450b38820451ccff903f76ed4e52d1868b"),
      ModelArtifact(path: "FBank.mlmodelc/analytics/coremldata.bin", byteSize: 243,
        sha256: "0e8bd3a8b82ac123580989f490e4d9245127c535857630b543311268accc3f0a"),
      ModelArtifact(path: "FBank.mlmodelc/coremldata.bin", byteSize: 853,
        sha256: "57ac436bb0671cbb5527a339134d695f752eb77f7a18966b93c6835335595759"),
      ModelArtifact(path: "FBank.mlmodelc/metadata.json", byteSize: 3_409,
        sha256: "2623785f5d186893b82d01e84aa33a7704ef763c3309e02055f22dc9d871ce9a"),
      ModelArtifact(path: "FBank.mlmodelc/model.mil", byteSize: 15_667,
        sha256: "27aaeb21569e81bdbe2eef87789f50a37cfea800039bd134448a9417de2f30ed"),
      ModelArtifact(path: "FBank.mlmodelc/weights/weight.bin", byteSize: 1_776_896,
        sha256: "9e83fdd3ea78064b078069e4d9141603c61c47a27fd19e7e3142ff7476f8db36"),
      ModelArtifact(path: "PldaRho.mlmodelc/analytics/coremldata.bin", byteSize: 243,
        sha256: "8940ea6044dbcbefa22da8cc41e0b485e1fb5ed89aecaf37c6e0c483a97ddcd7"),
      ModelArtifact(path: "PldaRho.mlmodelc/coremldata.bin", byteSize: 763,
        sha256: "4d9741477f721c79b09fcdfe455110c4b7d4272e2de3496bf1729d966d3ee418"),
      ModelArtifact(path: "PldaRho.mlmodelc/metadata.json", byteSize: 2_749,
        sha256: "b314cf25a93e46b4076883a6f5a2f8848b73c3851bd9d36074d067f35a1c7945"),
      ModelArtifact(path: "PldaRho.mlmodelc/model.mil", byteSize: 7_613,
        sha256: "83aee2e5310d19b5f202aea97d07a0e12102556d1b32ef3ed08b36f7f9725041"),
      ModelArtifact(path: "PldaRho.mlmodelc/weights/weight.bin", byteSize: 200_192,
        sha256: "80f7d229202636d372428c90596f11a91545f07da77259f07153aaf225914a36"),
      ModelArtifact(path: "Segmentation.mlmodelc/analytics/coremldata.bin", byteSize: 243,
        sha256: "64265f8e7ad41a5f68d630c15288c2499cca5892ad49e20096819cdeac004cdb"),
      ModelArtifact(path: "Segmentation.mlmodelc/coremldata.bin", byteSize: 812,
        sha256: "ea51481b8bd3e496ad3cf16f066ddaa37f20e8772eaac76b3393c28de20e06bc"),
      ModelArtifact(path: "Segmentation.mlmodelc/metadata.json", byteSize: 3_410,
        sha256: "88dbf0b07208fe142e1729c2b4c974ad3599fcb2ae5d5f18fce782b225384124"),
      ModelArtifact(path: "Segmentation.mlmodelc/model.mil", byteSize: 43_063,
        sha256: "d37e4ce30b406a6b34f765f769b9baed3178cc0c2b2e299c641daa43a052dd3f"),
      ModelArtifact(path: "Segmentation.mlmodelc/weights/weight.bin", byteSize: 5_959_360,
        sha256: "c3189a64946c75bc24fcb98afe89ad78c52bdbadfdf65e857fb1b81e2cc9fbb2"),
      ModelArtifact(path: "plda-parameters.json", byteSize: 89_416,
        sha256: "38ee28d4269c076cef254ee760bbd811f0738a92e0f01f9699ad372828c5de8f"),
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
    return manifest.modelURL(in: cache)
  }

  func prepare(
    _ manifest: MeetingModelManifest, in root: URL, phase: @escaping @Sendable (ModelDownloadPhase) -> Void
  ) async throws -> URL {
    try Task.checkCancellation()
    let cache = manifest.cacheURL(in: root)
    let model = manifest.modelURL(in: cache)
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
