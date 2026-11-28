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
      guard let current = transfer, current.task == downloadTask, current.fileBytes > 0,
        (downloadTask.response as? HTTPURLResponse)?.statusCode == 200
      else { return nil }
      let received = min(Int(totalBytesWritten), current.fileBytes)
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
    let result = Result {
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
    lock.withLock { transfer?.result = result }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
  ) {
    let current = lock.withLock {
      let current = transfer
      transfer = nil
      return current
    }
    guard let current else { return }
    if let error {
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

  private struct TreeEntry: Decodable {
    struct Lfs: Decodable {
      let size: Int
    }
    let type: String
    let path: String
    let size: Int
    let lfs: Lfs?

    var byteSize: Int { lfs?.size ?? size }
  }

  public static func modelsDirectory() -> URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("kbdcmd/models/parakeet-tdt-0.6b-v3")
  }

  public static func modelsPresent(precision: ParakeetEncoderPrecision) -> Bool {
    let directory = modelsDirectory()
    let marker = directory.appendingPathComponent(".complete-\(precision.rawValue)")
    guard FileManager.default.fileExists(atPath: marker.path) else { return false }
    return ParakeetModelFiles.required(precision: precision).allSatisfy {
      FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
    }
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
    let marker = directory.appendingPathComponent(".complete-\(precision.rawValue)")

    if force {
      try? FileManager.default.removeItem(at: directory)
    } else if Self.modelsPresent(precision: precision) {
      progress(1.0, "already downloaded")
      return
    }
    downloadInProgress = true
    defer { downloadInProgress = false }
    DictationModelStatus.shared.set(.preparingDownload)
    progress(0, "Preparing download")
    defer {
      DictationModelStatus.shared.set(
        Self.modelsPresent(precision: precision) ? .notLoaded : .notDownloaded)
    }

    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    var files: [TreeEntry] = []
    for name in ParakeetModelFiles.required(precision: precision) {
      if name.hasSuffix(".mlmodelc") {
        files.append(contentsOf: try await listFiles(under: name))
      } else {
        files.append(TreeEntry(type: "file", path: name, size: 0, lfs: nil))
      }
    }

    let totalBytes = files.reduce(0) { $0 + $1.byteSize }
    var downloadedBytes = 0
    DictationModelStatus.shared.set(.downloading(0))
    let downloads = ModelFileDownloads()
    let session = URLSession(configuration: .default, delegate: downloads, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }

    let report: @Sendable (Int, String) -> Void = { percent, path in
      DictationModelStatus.shared.set(.downloading(percent))
      progress(Double(percent) / 100, path)
    }

    for file in files {
      try Task.checkCancellation()
      let destination = directory.appendingPathComponent(file.path)

      if !force, file.byteSize > 0,
        let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path),
        (attributes[.size] as? Int) == file.byteSize
      {
        downloadedBytes += file.byteSize
        report(downloadPercent(downloadedBytes, of: totalBytes), file.path)
        continue
      }

      try FileManager.default.createDirectory(
        at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

      let url = URL(string: "https://huggingface.co/\(ParakeetModelFiles.repo)/resolve/main/\(file.path)")!
      let temporary = try await downloads.download(
        url, in: session, completedBytes: downloadedBytes, fileBytes: file.byteSize,
        totalBytes: totalBytes
      ) { percent in
        report(percent, file.path)
      }
      defer { try? FileManager.default.removeItem(at: temporary) }
      try Task.checkCancellation()
      if file.byteSize > 0,
        let attributes = try? FileManager.default.attributesOfItem(atPath: temporary.path),
        let size = attributes[.size] as? Int, size != file.byteSize
      {
        throw DictationError.downloadFailed(
          "size mismatch for \(file.path): got \(size), expected \(file.byteSize)")
      }

      try? FileManager.default.removeItem(at: destination)
      try FileManager.default.moveItem(at: temporary, to: destination)

      downloadedBytes += file.byteSize
      report(downloadPercent(downloadedBytes, of: totalBytes), file.path)
    }

    try Data().write(to: marker, options: .atomic)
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

  private func listFiles(under path: String) async throws -> [TreeEntry] {
    let url = URL(
      string: "https://huggingface.co/api/models/\(ParakeetModelFiles.repo)/tree/main/\(path)?recursive=true")!
    let (data, response) = try await URLSession.shared.data(from: url)
    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
      let status = (response as? HTTPURLResponse)?.statusCode ?? -1
      throw DictationError.downloadFailed("HTTP \(status) listing \(path)")
    }
    let entries = try JSONDecoder().decode([TreeEntry].self, from: data)
    let files = entries.filter { $0.type == "file" }
    guard !files.isEmpty else {
      throw DictationError.downloadFailed("no files listed under \(path)")
    }
    return files
  }
}
