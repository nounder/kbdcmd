import Darwin
import Dispatch
import Foundation
import Synchronization

public enum Subprocess {
  public enum CaptureError: LocalizedError {
    case outputLimitExceeded(stream: String, limit: Int)

    public var errorDescription: String? {
      switch self {
      case .outputLimitExceeded(let stream, let limit):
        return "Helper \(stream) exceeded the \(limit)-byte capture limit."
      }
    }
  }

  public struct Output: Sendable {
    public let stdout: Data
    public let stderr: Data
    public let status: Int32
  }

  public static func run(executable: String, arguments: [String], input: Data? = nil) throws -> Output {
    try run(executable: executable, arguments: arguments, input: input, outputLimit: 8 * 1_024 * 1_024)
  }

  static func run(
    executable: String, arguments: [String], input: Data?, outputLimit: Int,
    onStart: (Process) -> Void = { _ in }
  ) throws -> Output {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments

    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr

    let stdin = input.map { _ in Pipe() }
    if let stdin {
      guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      process.standardInput = stdin
    }

    try process.run()
    onStart(process)

    let readers = DispatchGroup()
    let captured = Mutex(CapturedOutput())
    func capture(_ pipe: Pipe, stream: String, at key: WritableKeyPath<CapturedOutput, Data>) {
      do {
        let data = try drain(pipe.fileHandleForReading, stream: stream, limit: outputLimit)
        captured.withLock { $0[keyPath: key] = data }
      } catch {
        let failedFirst = captured.withLock { state in
          guard state.firstError == nil else { return false }
          state.firstError = error
          return true
        }
        if failedFirst, process.isRunning { process.terminate() }
      }
    }
    DispatchQueue.global().async(group: readers) {
      capture(stdout, stream: "stdout", at: \.stdout)
    }
    DispatchQueue.global().async(group: readers) {
      capture(stderr, stream: "stderr", at: \.stderr)
    }

    // Read both pipes while the caller writes input and while the child exits.
    let inputResult = Result {
      if let input, let stdin {
        try write(input, to: stdin.fileHandleForWriting)
      }
    }
    process.waitUntilExit()
    readers.wait()

    return try captured.withLock {
      if let error = $0.firstError { throw error }
      try inputResult.get()
      return Output(stdout: $0.stdout, stderr: $0.stderr, status: process.terminationStatus)
    }
  }

  private struct CapturedOutput {
    var stdout = Data()
    var stderr = Data()
    var firstError: Error?
  }

  private static func drain(_ handle: FileHandle, stream: String, limit: Int) throws -> Data {
    defer { try? handle.close() }
    var data = Data()
    while let chunk = try handle.read(upToCount: 64 * 1_024), !chunk.isEmpty {
      guard chunk.count <= limit - data.count else {
        throw CaptureError.outputLimitExceeded(stream: stream, limit: limit)
      }
      data.append(chunk)
    }
    return data
  }

  private static func write(_ input: Data, to handle: FileHandle) throws {
    defer { try? handle.close() }
    try input.withUnsafeBytes { buffer in
      guard let address = buffer.baseAddress else { return }
      var offset = 0
      while offset < buffer.count {
        let count = Darwin.write(handle.fileDescriptor, address.advanced(by: offset), buffer.count - offset)
        if count > 0 {
          offset += count
          continue
        }
        let error = count < 0 ? errno : EIO
        if error == EINTR { continue }
        // A child may exit or close stdin early. Report its status and diagnostics.
        if error == EPIPE { return }
        throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
      }
    }
  }
}
