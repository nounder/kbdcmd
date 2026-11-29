import Darwin
import Foundation

struct KeybindingsFileStorage {
  let directory: URL
  private let filename = "keys.json"

  func read() throws -> Data? {
    try withPrivateDirectory { folder in
      let descriptor = openat(folder, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      if descriptor < 0, errno == ENOENT { return nil }
      guard descriptor >= 0 else { throw fileError() }
      let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      var status = stat()
      guard fstat(descriptor, &status) == 0 else { throw fileError() }
      try requireOwnedRegularFile(status)
      guard fchmod(descriptor, 0o600) == 0 else { throw fileError() }
      return try handle.readToEnd()
    }
  }

  func write(_ data: Data) throws {
    try withPrivateDirectory { folder in
      var status = stat()
      if fstatat(folder, filename, &status, AT_SYMLINK_NOFOLLOW) == 0 {
        try requireOwnedRegularFile(status)
      } else if errno != ENOENT {
        throw fileError()
      }

      let temporary = ".keys-\(UUID().uuidString)"
      let descriptor = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
      guard descriptor >= 0 else { throw fileError() }
      defer { _ = unlinkat(folder, temporary, 0) }
      let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      guard fchmod(descriptor, 0o600) == 0 else { throw fileError() }
      try handle.write(contentsOf: data)
      try handle.close()
      guard renameat(folder, temporary, folder, filename) == 0 else { throw fileError() }
    }
  }

  private func withPrivateDirectory<T>(_ body: (Int32) throws -> T) throws -> T {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw fileError() }
    defer { close(descriptor) }
    var status = stat()
    guard fstat(descriptor, &status) == 0 else { throw fileError() }
    guard status.st_uid == geteuid() else { throw CocoaError(.fileWriteNoPermission) }
    guard fchmod(descriptor, 0o700) == 0 else { throw fileError() }
    return try body(descriptor)
  }

  private func requireOwnedRegularFile(_ status: stat) throws {
    guard status.st_mode & S_IFMT == S_IFREG, status.st_uid == geteuid(), status.st_nlink == 1 else {
      throw CocoaError(.fileReadNoPermission)
    }
  }

  private func fileError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }
}
