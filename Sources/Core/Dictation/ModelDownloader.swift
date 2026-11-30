import Foundation

private final class ModelFileDownloads: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private struct Transfer {
    let task: URLSessionDownloadTask
    let report: @Sendable (Int) -> Void
    let completedBytes: Int
    let fileBytes: Int
    let totalBytes: Int
    let continuation: CheckedContinuation<URL, Error>
    var lastPercent: Int
    var result: Result<URL, Error>?
  }

  private let lock = NSLock()
  private var transfer: Transfer?

  // The downloader processes one file at a time and reuses its session.
  func download(
    _ url: URL, in session: URLSession, completedBytes: Int, fileBytes: Int, totalBytes: Int,
    report: @escaping @Sendable (Int) -> Void
  ) async throws -> URL {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        lock.withLock {
          let task = session.downloadTask(with: url)
          transfer = Transfer(
            task: task, report: report, completedBytes: completedBytes, fileBytes: fileBytes,
            totalBytes: totalBytes, continuation: continuation,
            lastPercent: downloadPercent(completedBytes, of: totalBytes))
          if Task.isCancelled {
            task.cancel()
          } else {
            task.resume()
          }
        }
      }
    } onCancel: {
      let task = self.lock.withLock { self.transfer?.task }
      task?.cancel()
    }
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
  ) {
    let update: (report: @Sendable (Int) -> Void, percent: Int)? = lock.withLock {
      guard let current = transfer, current.task == downloadTask, current.result == nil
      else { return nil }
      let status = (downloadTask.response as? HTTPURLResponse)?.statusCode
      guard totalBytesWritten <= Int64(current.fileBytes) else {
        let filename = downloadTask.originalRequest?.url?.lastPathComponent ?? "model file"
        if let status, status != 200 {
          transfer?.result = .failure(DictationError.downloadFailed("HTTP \(status) for \(filename)"))
        } else {
          transfer?.result = .failure(DictationError.modelIntegrityFailed(
            "download exceeded \(current.fileBytes) bytes for \(filename)"))
        }
        downloadTask.cancel()
        return nil
      }
      guard status == 200 else { return nil }
      let received = Int(totalBytesWritten)
      let percent = downloadPercent(current.completedBytes + received, of: current.totalBytes)
      guard percent > current.lastPercent else { return nil }
      transfer?.lastPercent = percent
      return (current.report, percent)
    }
    if let update {
      update.report(update.percent)
    }
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
  ) {
    lock.withLock {
      guard transfer?.task == downloadTask, transfer?.result == nil else { return }
      transfer?.result = Result {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else {
          let filename = downloadTask.originalRequest?.url?.lastPathComponent ?? "model file"
          throw DictationError.downloadFailed("HTTP \(status) for \(filename)")
        }
        // URLSession removes the temporary file when this callback returns.
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: location, to: staged)
        return staged
      }
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
  ) {
    let current: Transfer? = lock.withLock {
      guard let current = transfer, current.task == task else { return nil }
      transfer = nil
      return current
    }
    guard let current else { return }
    if case .failure(let failure) = current.result {
      current.continuation.resume(throwing: failure)
    } else if let error {
      if case .success(let staged) = current.result {
        try? FileManager.default.removeItem(at: staged)
      }
      current.continuation.resume(throwing: error)
    } else {
      current.continuation.resume(with: current.result ?? .failure(
        DictationError.downloadFailed("no model file was received")))
    }
  }
}

private func downloadPercent(_ part: Int, of total: Int) -> Int {
  total > 0 ? min(99, Int(Double(part) / Double(total) * 100)) : 0
}

public actor ModelDownloader {
  public static let shared = ModelDownloader()
  private var downloadInProgress = false
  private var deletionInProgress = false

  private static let modelDirectory = FileManager.default
    .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .resolvingSymlinksInPath()
    .appendingPathComponent("kbdcmd/models/parakeet-tdt-0.6b-v3")

  public static func modelsDirectory() -> URL { modelDirectory }

  public static func modelsPresent(precision: ParakeetEncoderPrecision) -> Bool {
    let directory = modelsDirectory()
    let marker = completionMarker(for: precision, in: directory)
    guard FileManager.default.fileExists(atPath: marker.path) else { return false }
    return ParakeetModelFiles.required(precision: precision).allSatisfy {
      FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
    }
  }

  static func discardCompletionMarker(for precision: ParakeetEncoderPrecision) {
    let directory = modelsDirectory()
    guard (try? ParakeetModelCache.requireDirectory(directory)) != nil else { return }
    try? FileManager.default.removeItem(at: completionMarker(for: precision, in: directory))
  }

  private static func completionMarker(for precision: ParakeetEncoderPrecision, in directory: URL) -> URL {
    directory.appendingPathComponent(".complete-\(precision.rawValue)")
  }

  public func download(
    precision: ParakeetEncoderPrecision = .int8,
    force: Bool = false,
    progress: @escaping @Sendable (Double, String) -> Void = { _, _ in }
  ) async throws {
    guard !downloadInProgress, !deletionInProgress else {
      throw DictationError.downloadFailed("another model operation is in progress")
    }
    let directory = Self.modelsDirectory()
    let files = ParakeetModelManifest.files(for: precision)
    if !force, Self.modelsPresent(precision: precision) {
      do {
        try ParakeetModelCache.verify(at: directory, files: files)
        progress(1.0, "already downloaded")
        return
      } catch let error as ParakeetModelCache.ChangedDuringLoad {
        throw error
      } catch {
        Self.discardCompletionMarker(for: precision)
      }
    }
    downloadInProgress = true
    defer { downloadInProgress = false }
    DictationModelStatus.shared.set(.preparingDownload)
    progress(0, "Preparing download")
    defer {
      DictationModelStatus.shared.set(
        Self.modelsPresent(precision: precision) ? .notLoaded : .notDownloaded)
    }

    let fileManager = FileManager.default
    let parent = directory.deletingLastPathComponent()
    try ParakeetModelCache.createDirectory(parent)
    if fileManager.fileExists(atPath: directory.path) {
      try ParakeetModelCache.requireDirectory(directory)
    }
    let staging = parent.appendingPathComponent(".parakeet-download-\(UUID().uuidString)")
    try fileManager.createDirectory(
      at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fileManager.removeItem(at: staging) }

    let totalBytes = files.reduce(0) { $0 + $1.byteSize }
    var downloadedBytes = 0
    DictationModelStatus.shared.set(.downloading(0))
    let downloads = ModelFileDownloads()
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    let session = URLSession(configuration: configuration, delegate: downloads, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }

    let report: @Sendable (Int, String) -> Void = { percent, path in
      DictationModelStatus.shared.set(.downloading(percent))
      progress(Double(percent) / 100, path)
    }

    for file in files {
      try Task.checkCancellation()
      let destination = try file.location(in: staging)
      try fileManager.createDirectory(
        at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

      if !force, ParakeetModelCache.copyVerified(file, from: directory, into: destination) {
        downloadedBytes += file.byteSize
        report(downloadPercent(downloadedBytes, of: totalBytes), file.path)
        continue
      }

      let url = URL(string:
        "https://huggingface.co/\(ParakeetModelFiles.repo)/resolve/\(ParakeetModelManifest.revision)/\(file.path)")!
      let temporary = try await downloads.download(
        url, in: session, completedBytes: downloadedBytes, fileBytes: file.byteSize,
        totalBytes: totalBytes
      ) { percent in
        report(percent, file.path)
      }
      defer { try? fileManager.removeItem(at: temporary) }
      try Task.checkCancellation()
      try file.verify(at: temporary)
      try fileManager.moveItem(at: temporary, to: destination)

      downloadedBytes += file.byteSize
      report(downloadPercent(downloadedBytes, of: totalBytes), file.path)
    }

    try retainOtherEncoders(excluding: precision, from: directory, in: staging)
    try Task.checkCancellation()
    try writeCompletionMarker(for: precision, in: staging)
    try ParakeetModelCache.publish(staging, at: directory)
    progress(1.0, "done")
  }

  public func deleteModels() async throws {
    guard !downloadInProgress, !deletionInProgress else {
      throw DictationError.downloadFailed("wait for the current model operation to finish")
    }
    deletionInProgress = true
    defer { deletionInProgress = false }
    try await ParakeetTranscriber.shared.deleteDownloadedModels()
  }

  // Keep any installed encoder for the other precision by reusing only its
  // verified files. The rest of the model is shared between both encoders.
  private func retainOtherEncoders(
    excluding precision: ParakeetEncoderPrecision, from cache: URL, in staging: URL
  ) throws {
    let fileManager = FileManager.default
    for other in ParakeetEncoderPrecision.allCases where other != precision {
      guard Self.modelsPresent(precision: other) else { continue }
      let files = ParakeetModelManifest.files(for: other).filter { $0.path.hasPrefix(other.encoderFileName + "/") }
      let copied = try files.allSatisfy { file in
        try Task.checkCancellation()
        let destination = try file.location(in: staging)
        try fileManager.createDirectory(
          at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        return ParakeetModelCache.copyVerified(file, from: cache, into: destination)
      }
      if copied {
        try writeCompletionMarker(for: other, in: staging)
      } else {
        try fileManager.removeItem(at: staging.appendingPathComponent(other.encoderFileName))
      }
    }
  }

  private func writeCompletionMarker(for precision: ParakeetEncoderPrecision, in directory: URL) throws {
    try Data(ParakeetModelManifest.revision.utf8).write(
      to: Self.completionMarker(for: precision, in: directory), options: .atomic)
  }
}
