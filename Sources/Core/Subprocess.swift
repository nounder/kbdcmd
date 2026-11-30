import Darwin
import Dispatch
import Foundation
import Synchronization

public enum Subprocess {
  public struct Output {
    public let stdout: Data
    public let stderr: Data
    public let status: Int32
  }

  public static func run(executable: String, arguments: [String], input: Data? = nil) throws -> Output {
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

    let readers = DispatchGroup()
    let captured = Mutex((stdout: Result<Data, Error>.success(Data()), stderr: Result<Data, Error>.success(Data())))
    DispatchQueue.global().async(group: readers) {
      let result = drain(stdout.fileHandleForReading)
      captured.withLock { $0.stdout = result }
    }
    DispatchQueue.global().async(group: readers) {
      let result = drain(stderr.fileHandleForReading)
      captured.withLock { $0.stderr = result }
    }

    // Read both pipes while the caller writes input and while the child exits.
    let inputResult = Result {
      if let input, let stdin {
        try write(input, to: stdin.fileHandleForWriting)
      }
    }
    process.waitUntilExit()
    readers.wait()

    try inputResult.get()
    return try captured.withLock {
      Output(stdout: try $0.stdout.get(), stderr: try $0.stderr.get(), status: process.terminationStatus)
    }
  }

  private static func drain(_ handle: FileHandle) -> Result<Data, Error> {
    defer { try? handle.close() }
    return Result { try handle.readToEnd() ?? Data() }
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
