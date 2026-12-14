import Darwin
import Foundation

enum ModelDownloadPhase: Equatable, Sendable {
  case checkingFiles
  case preparingDownload
  case downloading(Int, file: String)
  case verifyingDownload
}

struct ModelArtifactDownload {
  let baseURL: URL
  let files: [ModelArtifact]
  var allowsCurlFallback = false

  var byteSize: Int { files.reduce(0) { $0 + $1.byteSize } }

  /// A quick status check. Verification always checks the pinned digests.
  func filesPresent(in directory: URL) -> Bool {
    guard (try? ParakeetModelCache.requireDirectory(directory)) != nil else { return false }
    return files.allSatisfy { file in
      guard let url = try? file.location(in: directory),
        (try? ParakeetModelCache.requireDirectory(url.deletingLastPathComponent())) != nil
      else { return false }
      var entry = stat()
      return lstat(url.path, &entry) == 0 && entry.st_mode & S_IFMT == S_IFREG
        && entry.st_size == file.byteSize
    }
  }

  /// Build a complete private tree beside the cache and validate it before
  /// publication. The caller can add markers or preserve other model variants.
  func stage(
    for destination: URL, reuse: Bool = true, configuration: URLSessionConfiguration? = nil,
    report: @escaping @Sendable (ModelDownloadPhase) -> Void = { _ in },
    publish: (URL) throws -> Void
  ) async throws {
    try Task.checkCancellation()
    report(.preparingDownload)

    let manager = FileManager.default
    let parent = destination.deletingLastPathComponent()
    try ParakeetModelCache.createDirectory(parent)
    if manager.fileExists(atPath: destination.path) {
      try ParakeetModelCache.requireDirectory(destination)
    }
    let staging = parent.appendingPathComponent(".model-download-\(UUID().uuidString)", isDirectory: true)
    try manager.createDirectory(at: staging, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? manager.removeItem(at: staging) }

    let downloads = ModelFileDownloads(temporaryDirectory: staging)
    let configuration = configuration ?? .ephemeral
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    if allowsCurlFallback {
      configuration.timeoutIntervalForRequest = 6
      configuration.timeoutIntervalForResource = 900
    }
    let session = URLSession(configuration: configuration, delegate: downloads, delegateQueue: nil)
    defer { session.invalidateAndCancel() }

    let totalBytes = byteSize
    var completedBytes = 0
    var useCurl = false
    for file in files {
      try Task.checkCancellation()
      let target = try file.location(in: staging)
      try ParakeetModelCache.createDirectory(target.deletingLastPathComponent())
      if !reuse || !ParakeetModelCache.copyVerified(file, from: destination, into: target) {
        let url = try file.location(in: baseURL)
        var downloaded: URL?
        if !useCurl {
          do {
            downloaded = try await downloads.download(url, in: session,
              completedBytes: completedBytes, fileBytes: file.byteSize, totalBytes: totalBytes) { percent in
              report(.downloading(percent, file: file.path))
            }
          } catch let error as URLError where allowsCurlFallback && Self.isConnectionFailure(error.code) {
            try Task.checkCancellation()
            useCurl = true
          }
        }
        try Task.checkCancellation()
        if let downloaded {
          try manager.moveItem(at: downloaded, to: target)
        } else {
          try await ModelCurlTransfer().download(url, to: target,
            completedBytes: completedBytes, fileBytes: file.byteSize, totalBytes: totalBytes) { percent in
            report(.downloading(percent, file: file.path))
          }
        }
      }
      try manager.setAttributes([.posixPermissions: 0o400], ofItemAtPath: target.path)
      completedBytes += file.byteSize
      report(.downloading(downloadPercent(completedBytes, of: totalBytes), file: file.path))
    }

    report(.verifyingDownload)
    try Task.checkCancellation()
    try ParakeetModelCache.verify(at: staging, files: files)
    try Task.checkCancellation()
    try publish(staging)
  }

  private static func isConnectionFailure(_ code: URLError.Code) -> Bool {
    [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
      .dnsLookupFailed, .notConnectedToInternet].contains(code)
  }
}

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
  private let temporaryDirectory: URL
  private var transfer: Transfer?

  init(temporaryDirectory: URL) {
    self.temporaryDirectory = temporaryDirectory
  }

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
        let staged = temporaryDirectory.appendingPathComponent(UUID().uuidString)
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

// Some system network configurations prevent URLSession from reaching the
// model host while the system curl client can connect. Keep the same pinned
// URL and verification path when falling back to that transport.
private final class ModelCurlTransfer: @unchecked Sendable {
  private let lock = NSLock()
  private var process: Process?
  private var cancelled = false

  func download(
    _ url: URL, to target: URL, completedBytes: Int, fileBytes: Int, totalBytes: Int,
    report: @escaping @Sendable (Int) -> Void
  ) async throws {
    // Stream large weights directly into private staging. Small files may
    // have redirect responses larger than the requested file itself.
    let arguments = ["-q", "--fail", "--silent", "--show-error", "--location",
      "--proto", "=https", "--proto-redir", "=https", "--max-redirs", "6",
      "--connect-timeout", "8", "--max-time", "900", "--max-filesize", String(max(fileBytes, 16_384)),
      "--output", target.path, url.absoluteString]
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      // A single set of weights can account for almost the entire transfer.
      let progress = Task(priority: .utility) {
        var last = downloadPercent(completedBytes, of: totalBytes)
        guard downloadPercent(completedBytes + fileBytes, of: totalBytes) > last else { return }
        while (try? await Task.sleep(for: .milliseconds(200))) != nil {
          var entry = stat()
          guard lstat(target.path, &entry) == 0 else { continue }
          let bytes = min(fileBytes, Int(entry.st_size))
          let percent = downloadPercent(completedBytes + bytes, of: totalBytes)
          if percent > last {
            last = percent
            report(percent)
          }
        }
      }
      let transfer = await Task.detached(priority: .utility) {
        try Subprocess.run(executable: "/usr/bin/curl", arguments: arguments, input: nil,
          outputLimit: 4096, onStart: self.started)
      }.result
      progress.cancel()
      await progress.value
      try Task.checkCancellation()
      let output = try transfer.get()
      guard output.status == 0 else {
        throw DictationError.downloadFailed("curl exited with code \(output.status) while downloading a model")
      }
      guard try target.resourceValues(forKeys: [.fileSizeKey]).fileSize == fileBytes else {
        throw DictationError.modelIntegrityFailed("unexpected model download size")
      }
    } onCancel: {
      let process = self.lock.withLock {
        self.cancelled = true
        return self.process
      }
      if let process, process.isRunning { process.terminate() }
    }
  }

  private func started(_ process: Process) {
    let shouldCancel = lock.withLock {
      self.process = process
      return cancelled
    }
    if shouldCancel, process.isRunning { process.terminate() }
  }
}
