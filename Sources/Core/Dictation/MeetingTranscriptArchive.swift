import Darwin
import Foundation

public actor MeetingTranscriptArchive {
  public struct Entry: Identifiable, Equatable, Sendable, Codable {
    public let id: UUID
    public let applicationName: String
    public fileprivate(set) var title: String?
    public var displayTitle: String { title ?? applicationName }
    public let startedAt: Date
    public let duration: TimeInterval
    public let byteCount: Int
    let timedTurnsByteCount: Int?

    init(
      id: UUID, applicationName: String, startedAt: Date, duration: TimeInterval, byteCount: Int,
      timedTurnsByteCount: Int? = nil, title: String? = nil
    ) {
      self.id = id
      self.applicationName = applicationName
      self.title = Self.normalizedTitle(title, applicationName: applicationName)
      self.startedAt = startedAt
      self.duration = duration
      self.byteCount = byteCount
      self.timedTurnsByteCount = timedTurnsByteCount
    }

    // Keep even a large paste well inside the metadata budget after JSON escaping.
    public static func limitedTitle(_ value: String) -> String {
      prefix(of: value, fitting: 4096)
    }

    private static func prefix(of value: String, fitting bytes: Int) -> String {
      guard value.utf8.count > bytes else { return value }
      var result = ""
      for character in value {
        guard result.utf8.count + character.utf8.count <= bytes else { break }
        result.append(character)
      }
      return result
    }

    public static func normalizedTitle(_ title: String?, applicationName: String) -> String? {
      guard let title else { return nil }
      let name = limitedTitle(title).split(whereSeparator: \.isWhitespace).joined(separator: " ")
      return name.isEmpty || name == applicationName ? nil : name
    }

    public func downloadFilename(timeZone: TimeZone = .current) -> String {
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = timeZone
      formatter.dateFormat = "yyyy-MM-dd HHmmss"
      let suffix = " \(formatter.string(from: startedAt)).txt"
      let safeTitle = (title ?? "")
        .replacingOccurrences(of: #"[\\/:?*"<>|\x00-\x1F]+"#, with: "-", options: .regularExpression)
        .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
      let stem = Self.prefix(of: safeTitle, fitting: Int(NAME_MAX) - suffix.utf8.count)
      return (stem.isEmpty ? "Meeting Transcript" : stem) + suffix
    }
  }

  public struct TimedTurn: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable {
      case call, microphone
    }

    public let source: Source
    public let text: String
    public let startSample: Int
    public let endSample: Int
    public let speakerID: Int?
    public let speakerLabelStatus: MeetingTranscriptLine.SpeakerLabelStatus
    public let words: [MeetingTranscriptLine.TimedWord]

    fileprivate init(_ line: MeetingTranscriptLine) {
      source = line.source == .call ? .call : .microphone
      text = line.text
      startSample = line.startSample
      endSample = line.endSample
      speakerID = line.speakerID
      speakerLabelStatus = line.speakerLabelStatus
      words = line.timedWords
    }
  }

  private struct TimedTranscript: Codable {
    let version: Int
    let sampleRate: Int
    let turns: [TimedTurn]
  }

  public static let shared = MeetingTranscriptArchive(directory: defaultDirectory)
  public static let minimumTextQueryLength = 4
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
  private static let timedTurnsFile = "timed-turns.json"
  private static let maximumMetadataBytes = 64 * 1024
  private static let maximumTimedTurnsBytes = 32 * 1024 * 1024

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
    id: UUID, applicationName: String, startedAt: Date, duration: TimeInterval, text: String,
    turns: [MeetingTranscriptLine]? = nil, title: String? = nil
  ) throws -> Entry? {
    guard text.contains(where: { !$0.isWhitespace }) else { return nil }
    let transcript = Data(text.utf8)
    let encoder = JSONEncoder()
    var timedTurns: [TimedTurn]?
    var timing: Data?
    if let turns, !turns.isEmpty {
      let payload = turns.map(TimedTurn.init)
      guard Self.validTiming(payload, duration: duration) else { throw ArchiveError.invalidMetadata }
      let data = try encoder.encode(TimedTranscript(version: 1, sampleRate: ParakeetConstants.sampleRate, turns: payload))
      if data.count <= Self.maximumTimedTurnsBytes {
        timedTurns = payload
        timing = data
      }
    }
    let entry = Entry(id: id, applicationName: applicationName, startedAt: startedAt, duration: duration,
      byteCount: transcript.count, timedTurnsByteCount: timing?.count, title: title)
    guard Self.isValid(entry) else { throw ArchiveError.invalidMetadata }
    let metadata = try encoder.encode(entry)
    guard metadata.count <= Self.maximumMetadataBytes else { throw ArchiveError.invalidMetadata }
    var files = [(Self.metadataFile, metadata), (Self.transcriptFile, transcript)]
    if let timing { files.append((Self.timedTurnsFile, timing)) }

    guard let archive = try openArchive(create: true) else { throw ArchiveError.unsafeDirectory }
    defer { try? archive.close() }
    let root = archive.fileDescriptor
    let name = id.uuidString
    var existing = stat()
    if fstatat(root, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
      return try matchingEntry(entry, transcript: transcript, turns: timedTurns, in: root)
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
        for (name, _) in files { _ = unlinkat(stageFD, name, 0) }
      }
    }
    for (name, data) in files { try Self.write(data, named: name, in: stageFD) }

    if renameatx_np(root, stageName, root, name, UInt32(RENAME_EXCL)) == 0 {
      published = true
      return entry
    }
    let error = errno
    guard error == EEXIST else { throw Self.posixError(error) }
    return try matchingEntry(entry, transcript: transcript, turns: timedTurns, in: root)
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
    return try Self.textData(for: entry, in: archive.fileDescriptor)
  }

  /// Search the saved plain text off the main actor and independently of archive writes.
  public nonisolated func matchingTranscriptIDs(containing query: String, among entries: [Entry]) async throws -> Set<UUID> {
    let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard query.count >= Self.minimumTextQueryLength, !entries.isEmpty else { return [] }
    try Task.checkCancellation()
    guard let archive = try openArchive(create: false) else { return [] }
    defer { try? archive.close() }
    var matches: Set<UUID> = []
    for entry in entries {
      try Task.checkCancellation()
      // An entry can disappear while a search is reading the archive.
      guard let data = try? Self.textData(for: entry, in: archive.fileDescriptor) else { continue }
      if String(decoding: data, as: UTF8.self).localizedStandardContains(query) {
        matches.insert(entry.id)
      }
    }
    return matches
  }

  private static func textData(for entry: Entry, in archive: Int32) throws -> Data {
    let (stored, _) = try openEntryDirectory(entry.id.uuidString, in: archive)
    defer { try? stored.close() }
    let fd = stored.fileDescriptor
    guard try readMetadata(for: entry.id, in: fd) == entry else { throw ArchiveError.unavailableEntry }
    return try readTranscript(for: entry, in: fd)
  }

  /// Older text-only entries have no timed turns. Samples use the meeting's 16 kHz timeline.
  public func timedTurns(for entry: Entry) throws -> [TimedTurn]? {
    guard let archive = try openArchive(create: false) else { throw ArchiveError.unavailableEntry }
    defer { try? archive.close() }
    let (stored, _) = try Self.openEntryDirectory(entry.id.uuidString, in: archive.fileDescriptor)
    defer { try? stored.close() }
    let fd = stored.fileDescriptor
    guard try Self.readMetadata(for: entry.id, in: fd) == entry else { throw ArchiveError.unavailableEntry }
    return try Self.readTimedTurns(for: entry, in: fd)
  }

  public func rename(_ entry: Entry, to title: String) throws -> Entry {
    guard let archive = try openArchive(create: false) else { throw ArchiveError.unavailableEntry }
    defer { try? archive.close() }
    let root = archive.fileDescriptor
    let (stored, _) = try Self.openEntryDirectory(entry.id.uuidString, in: root)
    defer { try? stored.close() }
    let fd = stored.fileDescriptor
    var updated = try Self.readEntry(entry.id, inEntry: fd)
    guard updated == entry else { throw ArchiveError.unavailableEntry }
    updated.title = Entry.normalizedTitle(title, applicationName: entry.applicationName)
    guard updated != entry else { return entry }
    let metadata = try JSONEncoder().encode(updated)
    guard metadata.count <= Self.maximumMetadataBytes else { throw ArchiveError.invalidMetadata }

    // Stage outside the entry so an interrupted rename can't leave a file that blocks deletion.
    let temporary = ".renaming-\(UUID().uuidString)"
    defer { _ = unlinkat(root, temporary, 0) }
    try Self.write(metadata, named: temporary, in: root)
    guard renameat(root, temporary, fd, Self.metadataFile) == 0 else { throw Self.posixError(errno) }
    return updated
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

    var removedFile = false
    do {
      var moved = stat()
      guard fstatat(root, removed, &moved, AT_SYMLINK_NOFOLLOW) == 0,
        moved.st_dev == identity.st_dev, moved.st_ino == identity.st_ino
      else { throw ArchiveError.unavailableEntry }
      let filenames = try Self.deletableFiles(for: entry, in: fd)
      try Self.requireArchiveFiles(filenames, in: fd)
      for filename in filenames {
        guard unlinkat(fd, filename, 0) == 0 else { throw Self.posixError(errno) }
        removedFile = true
      }
      guard unlinkat(root, removed, AT_REMOVEDIR) == 0 else { throw Self.posixError(errno) }
    } catch {
      // Restore only if this deletion has removed no files. A partial
      // deletion stays hidden and never replaces a concurrently saved entry.
      if !removedFile, renameatx_np(root, removed, root, name, UInt32(RENAME_EXCL)) == 0 { throw error }
      throw ArchiveError.incompleteDeletion
    }
  }

  private func matchingEntry(
    _ entry: Entry, transcript: Data, turns: [TimedTurn]?, in archive: Int32
  ) throws -> Entry {
    let (stored, _) = try Self.openEntryDirectory(entry.id.uuidString, in: archive)
    defer { try? stored.close() }
    let fd = stored.fileDescriptor
    let saved = try Self.readMetadata(for: entry.id, in: fd)
    // A retry may arrive after the user renamed this recording.
    var expected = entry
    expected.title = saved.title
    guard saved == expected, try Self.readTranscript(for: saved, in: fd) == transcript,
      try Self.readTimedTurns(for: saved, in: fd) == turns
    else {
      throw ArchiveError.conflictingEntry
    }
    return saved
  }

  private nonisolated func openArchive(create: Bool) throws -> FileHandle? {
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

  private static func deletableFiles(for entry: Entry, in directory: Int32) throws -> [String] {
    var files = [transcriptFile, metadataFile]
    guard entry.timedTurnsByteCount != nil else { return files }

    // The timing sidecar is optional for deletion. Check its type and privacy
    // if present so missing or damaged timing data can't trap readable text.
    let fd = openat(directory, timedTurnsFile, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0, errno == ENOENT { return files }
    guard let (file, _) = privateHandle(fd, type: mode_t(S_IFREG)) else {
      throw ArchiveError.unavailableEntry
    }
    try file.close()
    files.insert(timedTurnsFile, at: 1)
    return files
  }

  private static func requireArchiveFiles(_ filenames: [String], in directory: Int32) throws {
    let fd = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw posixError(errno) }
    guard let stream = fdopendir(fd) else {
      let code = errno
      close(fd)
      throw posixError(code)
    }
    defer { closedir(stream) }

    var expected = filenames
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

  private static func readTimedTurns(for entry: Entry, in directory: Int32) throws -> [TimedTurn]? {
    guard let expectedCount = entry.timedTurnsByteCount else { return nil }
    let (file, count) = try openFile(timedTurnsFile, in: directory)
    defer { try? file.close() }
    guard count == expectedCount, count <= maximumTimedTurnsBytes,
      let data = try file.read(upToCount: count + 1), data.count == count,
      let timing = try? JSONDecoder().decode(TimedTranscript.self, from: data),
      timing.version == 1, timing.sampleRate == ParakeetConstants.sampleRate,
      validTiming(timing.turns, duration: entry.duration)
    else { throw ArchiveError.unavailableEntry }
    return timing.turns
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
      && (entry.timedTurnsByteCount.map { (1...maximumTimedTurnsBytes).contains($0) } ?? true)
  }

  private static func validTiming(_ turns: [TimedTurn], duration: TimeInterval) -> Bool {
    guard let limit = Int(exactly: ceil(duration * Double(ParakeetConstants.sampleRate))) else { return false }
    return turns.allSatisfy { turn in
      turn.startSample >= 0 && turn.startSample <= turn.endSample && turn.endSample <= limit
        && turn.words.allSatisfy { word in
          turn.startSample <= word.startSample && word.startSample <= word.endSample && word.endSample <= turn.endSample
        }
    }
  }

  private static func posixError(_ code: Int32) -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
  }
}
