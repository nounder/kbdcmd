import Darwin
import Foundation

public actor MeetingTranscriptArchive {
  public struct Entry: Identifiable, Equatable, Sendable, Codable {
    public let id: UUID
    public let applicationName: String
    public let startedAt: Date
    public let duration: TimeInterval
    public let byteCount: Int
  }

  public static let shared = MeetingTranscriptArchive(directory: defaultDirectory)
  public nonisolated let directory: URL

  public init(directory: URL) {
    self.directory = directory.standardizedFileURL
  }

  private static var defaultDirectory: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .resolvingSymlinksInPath().appendingPathComponent("kbdcmd/meeting-transcripts", isDirectory: true)
  }

  private static let metadataFile = "metadata.json"
  private static let transcriptFile = "transcript.txt"
  private static let maximumMetadataBytes = 64 * 1024

  private enum ArchiveError: LocalizedError {
    case unsafeDirectory
    case invalidMetadata
    case unavailableEntry
    case conflictingEntry
    case unexpectedFiles
    case incompleteDeletion

    var errorDescription: String? {
      switch self {
      case .unsafeDirectory: return "The meeting transcript archive folder is unsafe."
      case .invalidMetadata: return "The transcript's meeting details are invalid."
      case .unavailableEntry: return "The saved meeting transcript is missing or damaged."
      case .conflictingEntry: return "A different transcript is already saved for this meeting."
      case .unexpectedFiles: return "The saved transcript folder contains other files."
      case .incompleteDeletion: return "The archive could not finish deleting the saved transcript."
      }
    }
  }

  public func save(
    id: UUID, applicationName: String, startedAt: Date, duration: TimeInterval, text: String
  ) throws -> Entry? {
    guard text.contains(where: { !$0.isWhitespace }) else { return nil }
    let transcript = Data(text.utf8)
    let entry = Entry(id: id, applicationName: applicationName, startedAt: startedAt, duration: duration,
      byteCount: transcript.count)
    guard Self.isValid(entry) else { throw ArchiveError.invalidMetadata }
    let metadata = try JSONEncoder().encode(entry)
    guard metadata.count <= Self.maximumMetadataBytes else { throw ArchiveError.invalidMetadata }

    guard let archive = try openArchive(create: true) else { throw ArchiveError.unsafeDirectory }
    defer { try? archive.close() }
    let root = archive.fileDescriptor
    let name = id.uuidString
    var existing = stat()
    if fstatat(root, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
      return try matchingEntry(entry, transcript: transcript, in: root)
    }
    guard errno == ENOENT else { throw Self.posixError(errno) }

    let stageName = ".staging-\(UUID().uuidString)"
    guard mkdirat(root, stageName, 0o700) == 0 else { throw Self.posixError(errno) }
    var published = false
    defer { if !published { _ = unlinkat(root, stageName, AT_REMOVEDIR) } }
    let (stage, _) = try Self.openEntryDirectory(stageName, in: root)
    defer { try? stage.close() }
    let stageFD = stage.fileDescriptor
    defer {
      if !published {
        _ = unlinkat(stageFD, Self.metadataFile, 0)
        _ = unlinkat(stageFD, Self.transcriptFile, 0)
      }
    }
    try Self.write(metadata, named: Self.metadataFile, in: stageFD)
    try Self.write(transcript, named: Self.transcriptFile, in: stageFD)

    if renameatx_np(root, stageName, root, name, UInt32(RENAME_EXCL)) == 0 {
      published = true
      return entry
    }
    let error = errno
    guard error == EEXIST else { throw Self.posixError(error) }
    return try matchingEntry(entry, transcript: transcript, in: root)
  }

  public func entries() throws -> [Entry] {
    guard let archive = try openArchive(create: false) else { return [] }
    defer { try? archive.close() }
    return try FileManager.default.contentsOfDirectory(atPath: directory.path).compactMap { name -> Entry? in
      guard let id = UUID(uuidString: name), id.uuidString == name else { return nil }
      return try? Self.readEntry(id, in: archive.fileDescriptor)
    }.sorted { left, right in
      if left.startedAt == right.startedAt { return left.id.uuidString < right.id.uuidString }
      return left.startedAt > right.startedAt
    }
  }

  public func textData(for entry: Entry) throws -> Data {
    guard let archive = try openArchive(create: false) else { throw ArchiveError.unavailableEntry }
    defer { try? archive.close() }
    let (stored, _) = try Self.openEntryDirectory(entry.id.uuidString, in: archive.fileDescriptor)
    defer { try? stored.close() }
    let fd = stored.fileDescriptor
    guard try Self.readMetadata(for: entry.id, in: fd) == entry else { throw ArchiveError.unavailableEntry }
    return try Self.readTranscript(for: entry, in: fd)
  }

  public func delete(_ entry: Entry) throws {
    guard let archive = try openArchive(create: false) else { return }
    defer { try? archive.close() }
    let root = archive.fileDescriptor
    let name = entry.id.uuidString
    var existing = stat()
    if fstatat(root, name, &existing, AT_SYMLINK_NOFOLLOW) != 0 {
      let code = errno
      if code == ENOENT { return }
      throw Self.posixError(code)
    }
    let (stored, identity) = try Self.openEntryDirectory(name, in: root)
    defer { try? stored.close() }
    let fd = stored.fileDescriptor
    guard try Self.readEntry(entry.id, inEntry: fd) == entry else { throw ArchiveError.unavailableEntry }

    let removed = ".deleting-\(UUID().uuidString)"
    guard renameatx_np(root, name, root, removed, UInt32(RENAME_EXCL)) == 0 else {
      let code = errno
      if code == ENOENT { return }
      throw Self.posixError(code)
    }

    var removedBody = false
    do {
      var moved = stat()
      guard fstatat(root, removed, &moved, AT_SYMLINK_NOFOLLOW) == 0,
        moved.st_dev == identity.st_dev, moved.st_ino == identity.st_ino
      else { throw ArchiveError.unavailableEntry }
      try Self.requireArchiveFiles(in: fd)
      guard unlinkat(fd, Self.transcriptFile, 0) == 0 else { throw Self.posixError(errno) }
      removedBody = true
      guard unlinkat(fd, Self.metadataFile, 0) == 0,
        unlinkat(root, removed, AT_REMOVEDIR) == 0
      else { throw Self.posixError(errno) }
    } catch {
      // Restore only while both archived files are intact. An incomplete
      // deletion stays hidden and never replaces a concurrently saved entry.
      if !removedBody, renameatx_np(root, removed, root, name, UInt32(RENAME_EXCL)) == 0 { throw error }
      throw ArchiveError.incompleteDeletion
    }
  }

  private func matchingEntry(_ entry: Entry, transcript: Data, in archive: Int32) throws -> Entry {
    let (stored, _) = try Self.openEntryDirectory(entry.id.uuidString, in: archive)
    defer { try? stored.close() }
    let fd = stored.fileDescriptor
    let saved = try Self.readMetadata(for: entry.id, in: fd)
    guard saved == entry, try Self.readTranscript(for: saved, in: fd) == transcript else {
      throw ArchiveError.conflictingEntry
    }
    return saved
  }

  private func openArchive(create: Bool) throws -> FileHandle? {
    guard directory.isFileURL, directory.resolvingSymlinksInPath().path == directory.path else {
      throw ArchiveError.unsafeDirectory
    }
    if create {
      try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(),
        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      if mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw Self.posixError(errno) }
    }
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0, errno == ENOENT, !create { return nil }
    guard let (archive, _) = Self.privateHandle(fd, type: mode_t(S_IFDIR)) else {
      throw ArchiveError.unsafeDirectory
    }
    return archive
  }

  private static func openEntryDirectory(_ name: String, in archive: Int32) throws -> (FileHandle, stat) {
    let fd = openat(archive, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard let opened = privateHandle(fd, type: mode_t(S_IFDIR)) else {
      throw ArchiveError.unavailableEntry
    }
    return opened
  }

  private static func privateHandle(_ fd: Int32, type: mode_t) -> (FileHandle, stat)? {
    guard fd >= 0 else { return nil }
    var entry = stat()
    guard fstat(fd, &entry) == 0, entry.st_mode & S_IFMT == type,
      entry.st_uid == geteuid(), entry.st_mode & 0o077 == 0
    else {
      close(fd)
      return nil
    }
    return (FileHandle(fileDescriptor: fd, closeOnDealloc: true), entry)
  }

  private static func readEntry(_ id: UUID, in archive: Int32) throws -> Entry {
    let (stored, _) = try openEntryDirectory(id.uuidString, in: archive)
    defer { try? stored.close() }
    return try readEntry(id, inEntry: stored.fileDescriptor)
  }

  private static func readEntry(_ id: UUID, inEntry directory: Int32) throws -> Entry {
    let entry = try readMetadata(for: id, in: directory)
    let (transcript, count) = try openFile(transcriptFile, in: directory)
    defer { try? transcript.close() }
    guard count == entry.byteCount else { throw ArchiveError.unavailableEntry }
    return entry
  }

  private static func requireArchiveFiles(in directory: Int32) throws {
    let fd = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw posixError(errno) }
    guard let stream = fdopendir(fd) else {
      let code = errno
      close(fd)
      throw posixError(code)
    }
    defer { closedir(stream) }

    var expected = [metadataFile, transcriptFile]
    while true {
      errno = 0
      guard let item = readdir(stream) else {
        if errno != 0 { throw posixError(errno) }
        break
      }
      let name = withUnsafeBytes(of: item.pointee.d_name) {
        String(decoding: $0.prefix(Int(item.pointee.d_namlen)), as: UTF8.self)
      }
      guard name != ".", name != ".." else { continue }
      guard let index = expected.firstIndex(of: name) else { throw ArchiveError.unexpectedFiles }
      expected.remove(at: index)
    }
    guard expected.isEmpty else { throw ArchiveError.unavailableEntry }
  }

  private static func readMetadata(for id: UUID, in directory: Int32) throws -> Entry {
    let (file, count) = try openFile(metadataFile, in: directory)
    defer { try? file.close() }
    guard count <= maximumMetadataBytes,
      let data = try file.read(upToCount: count + 1), data.count == count,
      let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.id == id, isValid(entry)
    else { throw ArchiveError.unavailableEntry }
    return entry
  }

  private static func readTranscript(for entry: Entry, in directory: Int32) throws -> Data {
    let (file, count) = try openFile(transcriptFile, in: directory)
    defer { try? file.close() }
    guard count == entry.byteCount, count < Int.max,
      let data = try file.read(upToCount: count + 1), data.count == count,
      String(data: data, encoding: .utf8) != nil
    else { throw ArchiveError.unavailableEntry }
    return data
  }

  private static func openFile(_ name: String, in directory: Int32) throws -> (FileHandle, Int) {
    let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard let (handle, entry) = privateHandle(fd, type: mode_t(S_IFREG)) else {
      throw ArchiveError.unavailableEntry
    }
    guard let count = Int(exactly: entry.st_size), count > 0 else {
      try? handle.close()
      throw ArchiveError.unavailableEntry
    }
    return (handle, count)
  }

  private static func write(_ data: Data, named name: String, in directory: Int32) throws {
    let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw posixError(errno) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try file.write(contentsOf: data)
    try file.synchronize()
    try file.close()
  }

  private static func isValid(_ entry: Entry) -> Bool {
    entry.startedAt.timeIntervalSinceReferenceDate.isFinite
      && (Date.distantPast ... Date.distantFuture).contains(entry.startedAt)
      && entry.duration.isFinite && entry.duration >= 0 && entry.duration < Double(Int64.max)
      && entry.byteCount > 0
  }

  private static func posixError(_ code: Int32) -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
  }
}
