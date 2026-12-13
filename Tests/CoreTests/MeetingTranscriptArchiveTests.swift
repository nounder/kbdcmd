import Foundation
import Testing

@testable import Core

struct MeetingTranscriptArchiveTests {
  private let start = Date(timeIntervalSince1970: 1_700_000_000.25)

  @Test func savedReplacementsAreSearchableWhileSpeakerTimingStaysOriginal() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let rule = WordReplacement(variants: ["ray cast"], replacement: "Raycast", liveTranscribe: true)
    var transcript = LiveMeetingTranscript(replacements: WordReplacements([rule], for: .liveTranscribe)) {
      AttributedString($0.formattedText)
    }
    var turn = timedLine(.call, text: "Ray cast", startSample: 16_000, speakerID: 1)
    turn.timedWords = [
      .init(text: "Ray", startSample: 16_000, endSample: 16_800, speakerID: 1, speakerLabelStatus: .assigned),
      .init(text: "cast", startSample: 16_800, endSample: 17_600, speakerID: 1, speakerLabelStatus: .assigned),
    ]
    transcript.append([turn])
    transcript.setPreview([timedLine(.microphone, text: "Pending", startSample: 19_200)])
    let entry = try #require(try await archive.save(id: UUID(), applicationName: "Zoom", startedAt: start,
      duration: 2, text: transcript.plainText(includingTimestamps: true), turns: transcript.archiveTurns))
    #expect(try await archive.textData(for: entry) == Data("00:01 Speaker 2: Raycast".utf8))
    #expect(try await archive.matchingTranscriptIDs(containing: "raycast", among: [entry]) == [entry.id])
    let saved = try #require(try await archive.timedTurns(for: entry)?.first)
    #expect(saved.text == "Raycast")
    #expect(saved.words == turn.timedWords)
    #expect(saved.speakerID == 1)
  }

  @Test func aLiveTitleSurvivesReopeningWithoutChangingTheSourceOrTranscript() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let text = "00:02 Speaker: Ready for Friday."
    let saved = try await archive.save(id: UUID(), applicationName: "Brave Browser", startedAt: start,
      duration: 5, text: text, title: "  Plan wydania\nna piątek  ")

    let reopened = MeetingTranscriptArchive(directory: directory)
    let entry = try #require(try await reopened.entries().first)
    #expect(entry.id == saved?.id)
    #expect(entry.displayTitle == "Plan wydania na piątek")
    #expect(entry.applicationName == "Brave Browser")
    #expect(try await reopened.textData(for: entry) == Data(text.utf8))
  }

  @Test func aSavedTitleCanBeChangedAndClearedWithoutLosingTimingOrSpeakerLabels() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let line = timedLine(.call, text: "Hello.", startSample: 0, speakerID: 1)
    let text = "00:00 Speaker 2: Hello."
    let original = try #require(try await archive.save(id: UUID(), applicationName: "Zoom", startedAt: start,
      duration: 2, text: text, turns: [line]))
    #expect(original.displayTitle == "Zoom")
    let turns = try await archive.timedTurns(for: original)

    let renamed = try await archive.rename(original, to: "  Roadmap  ")
    #expect(renamed.displayTitle == "Roadmap")
    #expect(renamed.id == original.id)
    let reopened = MeetingTranscriptArchive(directory: directory)
    #expect(try await reopened.entries() == [renamed])
    #expect(try await reopened.textData(for: renamed) == Data(text.utf8))
    #expect(try await reopened.timedTurns(for: renamed) == turns)
    let restored = try await reopened.rename(renamed, to: " \t ")
    #expect(restored == original)
    #expect(try await archive.entries() == [original])
    try await archive.delete(restored)
    #expect(try await archive.entries().isEmpty)
  }

  @Test func searchMatchesTheCurrentTitleAndSourceAppEvenForShortQueries() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let saved = try #require(try await archive.save(id: UUID(), applicationName: "Brave Browser",
      startedAt: start, duration: 10, text: "Something else.", title: "Sprint review"))
    let renamed = try await archive.rename(saved, to: "Q4 Café")
    let catalog = try await archive.catalog(calendar: .current, locale: .current, referenceDate: start)
    for query in ["q", "CAFE", "Brave"] {
      let matches = try await catalog.metadataMatches(for: query)
      #expect(matches.days.flatMap(\.rows).map(\.entry) == [renamed])
      #expect(matches.textCandidates.isEmpty)
    }
    #expect(try await catalog.metadataMatches(for: "Sprint").days.isEmpty)
  }

  @Test func downloadUsesASafeDatedFilenameAndKeepsTheOriginalTitle() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let saved = try #require(try await archive.save(id: UUID(), applicationName: "Zoom", startedAt: start,
      duration: 10, text: "Hello."))
    #expect(saved.downloadFilename(timeZone: .gmt) == "Meeting Transcript 2023-11-14 221320.txt")
    let renamed = try await archive.rename(saved, to: "Wrocław/Łódź: plan")
    #expect(renamed.downloadFilename(timeZone: .gmt) == "Wrocław-Łódź- plan 2023-11-14 221320.txt")
    #expect(renamed.displayTitle == "Wrocław/Łódź: plan")
    let long = try await archive.rename(renamed, to: "../" + String(repeating: "☕️", count: 100))
    let filename = long.downloadFilename(timeZone: .gmt)
    #expect(filename.utf8.count <= 255)
    #expect(!filename.hasPrefix("."))
    #expect(!filename.contains("/"))
    #expect(filename.hasSuffix("☕️ 2023-11-14 221320.txt"))
  }

  @Test func aSaveRetryKeepsTheManualTitleAndStaleEditsCannotOverwriteIt() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let id = UUID()
    let saved = try #require(try await archive.save(id: id, applicationName: "Zoom", startedAt: start,
      duration: 10, text: "Hello."))
    let renamed = try await archive.rename(saved, to: "Roadmap")
    await #expect(throws: (any Error).self) { try await archive.rename(saved, to: "Stale edit") }
    await #expect(throws: (any Error).self) { try await archive.delete(saved) }
    let retry = try await archive.save(id: id, applicationName: "Zoom", startedAt: start,
      duration: 10, text: "Hello.")
    #expect(retry == renamed)
    #expect(try await archive.entries() == [renamed])
  }

  @Test func pastingAnOversizedNameCannotPreventSavingOnStop() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let entry = try #require(try await archive.save(id: UUID(), applicationName: "Zoom", startedAt: start,
      duration: 10, text: "Hello.", title: String(repeating: "☕️", count: 15_000)))
    #expect(entry.displayTitle.hasSuffix("☕️"))
    #expect(try await archive.textData(for: entry) == Data("Hello.".utf8))
    let reset = try await archive.rename(entry, to: "Zoom")
    #expect(reset.title == nil)
  }

  @Test func searchesLegacyTranscriptTextOnlyAfterThreeCharacters() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let matchingID = UUID()
    let otherID = UUID()
    _ = try await archive.save(id: matchingID, applicationName: "Brave Browser", startedAt: start,
      duration: 10, text: "00:02 Speaker: Review the café budget.")
    _ = try await archive.save(id: otherID, applicationName: "Cafe Budget", startedAt: start,
      duration: 10, text: "00:02 You: See you next week.")

    let entries = try await archive.entries()
    #expect(try await archive.matchingTranscriptIDs(containing: " caf ", among: entries).isEmpty)
    #expect(try await archive.matchingTranscriptIDs(containing: " CAFE budget ", among: entries) == [matchingID])
    let removed = try #require(entries.first { $0.id == matchingID })
    try await archive.delete(removed)
    #expect(try await archive.matchingTranscriptIDs(containing: "café", among: entries).isEmpty)
  }

  @Test func searchesTheDisplayedStartTimeAndSkipsTextReadsForMetadataMatches() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "Europe/Warsaw"))
    let start = try Date("2026-12-11T17:00:00Z", strategy: .iso8601)
    let timedEntry = try #require(try await archive.save(id: UUID(), applicationName: "Brave Browser",
      startedAt: start, duration: 2, text: "No time in this transcript."))
    let laterEntry = try #require(try await archive.save(id: UUID(), applicationName: "Zoom",
      startedAt: start.addingTimeInterval(60), duration: 3, text: "Meet again at 18:00."))
    let earlierEntry = try #require(try await archive.save(id: UUID(), applicationName: "Calendar",
      startedAt: start.addingTimeInterval(-86_400), duration: 5, text: "Another meeting."))

    let catalog = try await archive.catalog(calendar: calendar, locale: Locale(identifier: "en_GB"), referenceDate: start)
    let displayedTime = try #require(catalog.days.first?.rows.first(where: { $0.id == timedEntry.id })?.startTime)
    #expect(displayedTime == "18:00")
    let matches = try await catalog.metadataMatches(for: displayedTime)
    #expect(matches.days.flatMap(\.rows).map(\.id) == [timedEntry.id, earlierEntry.id])
    #expect(matches.textCandidates == [laterEntry])
    let textMatches = try await archive.matchingTranscriptIDs(containing: displayedTime, among: matches.textCandidates)
    let combined = try await catalog.days(including: textMatches, alongside: matches)
    #expect(combined.map { $0.rows.map(\.id) } == [[laterEntry.id, timedEntry.id], [earlierEntry.id]])

    let short = try await catalog.metadataMatches(for: "bra")
    #expect(short.days.flatMap(\.rows).map(\.id) == [timedEntry.id])
    #expect(short.textCandidates.isEmpty)
    let allToday = try await catalog.metadataMatches(for: "Today")
    #expect(allToday.textCandidates == [earlierEntry])
  }

  @Test func archiveDateGroupsFollowTheLocalDayAndFormattedLocale() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let start = try Date("2026-12-11T23:05:00Z", strategy: .iso8601)
    let entry = try #require(try await archive.save(id: UUID(), applicationName: "Brave",
      startedAt: start, duration: 2, text: "Hello."))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "Europe/Warsaw"))
    let localDay = try await archive.catalog(calendar: calendar, locale: Locale(identifier: "en_GB"), referenceDate: start)
    #expect(localDay.days.first?.title == "Today")
    #expect(try await localDay.metadataMatches(for: "2026-12-12").days.first?.rows.first?.id == entry.id)
    let nextDay = try await archive.catalog(calendar: calendar, locale: Locale(identifier: "en_GB"),
      referenceDate: start.addingTimeInterval(86_400))
    #expect(nextDay.days.first?.title == "Yesterday")
    #expect(try await nextDay.metadataMatches(for: "Today").days.isEmpty)
    #expect(try await nextDay.metadataMatches(for: "Yesterday").textCandidates.isEmpty)

    calendar.timeZone = .gmt
    let locale = Locale(identifier: "fr_FR")
    let utc = try await archive.catalog(calendar: calendar, locale: locale, referenceDate: start.addingTimeInterval(172_800))
    let date = start.formatted(Date.FormatStyle(date: .long, time: .omitted, locale: locale,
      calendar: calendar, timeZone: calendar.timeZone))
    #expect(utc.days.first?.title == date)
    #expect(try await utc.metadataMatches(for: date).days.first?.rows.first?.id == entry.id)
    #expect(try await utc.metadataMatches(for: "2026-12-11").days.first?.rows.first?.id == entry.id)
    #expect(try await utc.metadataMatches(for: "2026-12-12").days.isEmpty)
  }

  @Test func persistsMetadataAndExactExportBytesAcrossReopening() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let id = UUID()
    let text = "00:02 Speaker 1: Zażółć gęślą jaźń.\n\n00:04 You: Thanks ☕️.\n"
    let saved = try await archive.save(id: id, applicationName: "Brave Browser", startedAt: start,
      duration: 96.75, text: text)
    #expect(saved?.id == id)

    let reopened = MeetingTranscriptArchive(directory: directory)
    let entries = try await reopened.entries()
    #expect(entries.count == 1)
    let record = try #require(entries.first)
    #expect(record.id == id)
    #expect(record.applicationName == "Brave Browser")
    #expect(record.startedAt == start)
    #expect(record.duration == 96.75)
    #expect(record.byteCount == text.utf8.count)
    #expect(try await reopened.textData(for: record) == Data(text.utf8))
    #expect(try await reopened.timedTurns(for: record) == nil)

    let session = directory.appendingPathComponent(id.uuidString)
    let paths = [directory, session, session.appendingPathComponent("metadata.json"),
      session.appendingPathComponent("transcript.txt")]
    for path in paths {
      let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
      let permissions = try #require(attributes[.posixPermissions] as? Int)
      #expect(permissions & 0o077 == 0)
    }
  }

  @Test func persistsTimedTurnsWithStableSpeakerIDsAndExactExportBytes() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let remote = timedLine(.call, text: "Zażółć.", startSample: 32_000, speakerID: 1)
    let local = timedLine(.microphone, text: "Thanks.", startSample: 40_000)
    let lines = [remote, local]
    let text = lines.map { $0.plainText(includingTimestamp: true) }.joined(separator: "\n\n")
    let saved = try await archive.save(id: UUID(), applicationName: "Brave Browser", startedAt: start,
      duration: 5, text: text, turns: lines)
    let record = try #require(saved)
    let reopened = MeetingTranscriptArchive(directory: directory)

    #expect(try await reopened.entries() == [record])
    #expect(record.byteCount == text.utf8.count)
    #expect(try await reopened.textData(for: record) == Data(text.utf8))
    let read = try await reopened.timedTurns(for: record)
    let turns = try #require(read)
    #expect(turns.map(\.source) == [.call, .microphone])
    #expect(turns.map(\.text) == ["Zażółć.", "Thanks."])
    #expect(turns.map(\.startSample) == [32_000, 40_000])
    #expect(turns.map(\.endSample) == [33_600, 41_600])
    #expect(turns.map(\.speakerID) == [1, nil])
    #expect(turns.map(\.speakerLabelStatus) == [.assigned, .unknown])
    #expect(turns.map(\.words) == lines.map(\.timedWords))
    let sidecar = directory.appendingPathComponent(record.id.uuidString).appendingPathComponent("timed-turns.json")
    let attributes = try FileManager.default.attributesOfItem(atPath: sidecar.path)
    #expect((attributes[.posixPermissions] as? Int) == 0o600)

    try await reopened.delete(record)
    #expect(try await reopened.entries().isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
  }

  @Test func aRetryMustMatchBothTextAndTimedTurns() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let id = UUID()
    let text = "00:02 Speaker 2: Hello."
    let line = timedLine(.call, text: "Hello.", startSample: 32_000, speakerID: 1)
    let saved = try await archive.save(id: id, applicationName: "Zoom", startedAt: start,
      duration: 5, text: text, turns: [line])
    let reopened = MeetingTranscriptArchive(directory: directory)
    let retried = try await reopened.save(id: id, applicationName: "Zoom", startedAt: start,
      duration: 5, text: text, turns: [line])
    #expect(retried == saved)

    let shifted = timedLine(.call, text: "Hello.", startSample: 32_001, speakerID: 1)
    await #expect(throws: (any Error).self) {
      try await reopened.save(id: id, applicationName: "Zoom", startedAt: start, duration: 5,
        text: text, turns: [shifted])
    }
    await #expect(throws: (any Error).self) {
      try await reopened.save(id: id, applicationName: "Zoom", startedAt: start, duration: 5, text: text)
    }
  }

  @Test(arguments: [nil, Data(), Data("{".utf8)] as [Data?])
  func deletesTranscriptWithMissingOrDamagedTimings(_ replacement: Data?) async throws {
    let manager = FileManager.default
    let directory = archiveDirectory()
    defer { try? manager.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let line = timedLine(.call, text: "Hello.", startSample: 0, speakerID: 0)
    let text = "00:00 Speaker 1: Hello."
    let saved = try await archive.save(id: UUID(), applicationName: "Zoom", startedAt: start,
      duration: 2, text: text, turns: [line])
    let record = try #require(saved)
    let sidecar = directory.appendingPathComponent(record.id.uuidString).appendingPathComponent("timed-turns.json")
    if let replacement {
      try replacement.write(to: sidecar)
    } else {
      try manager.removeItem(at: sidecar)
    }

    let reopened = MeetingTranscriptArchive(directory: directory)
    #expect(try await reopened.entries() == [record])
    #expect(try await reopened.textData(for: record) == Data(text.utf8))
    await #expect(throws: (any Error).self) { try await reopened.timedTurns(for: record) }

    try await reopened.delete(record)
    #expect(try await reopened.entries().isEmpty)
    #expect(try manager.contentsOfDirectory(atPath: directory.path).isEmpty)
  }

  @Test func refusesToReadOrDeleteLinkedTimingsButKeepsPlainTextAvailable() async throws {
    let manager = FileManager.default
    let root = archiveDirectory()
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: root) }
    let directory = root.appendingPathComponent("archive", isDirectory: true)
    let archive = MeetingTranscriptArchive(directory: directory)
    let line = timedLine(.call, text: "Hello.", startSample: 0, speakerID: 0)
    let text = "00:00 Speaker 1: Hello."
    let saved = try await archive.save(id: UUID(), applicationName: "Zoom", startedAt: start,
      duration: 2, text: text, turns: [line])
    let record = try #require(saved)
    let sidecar = directory.appendingPathComponent(record.id.uuidString).appendingPathComponent("timed-turns.json")
    let outside = root.appendingPathComponent("external.json")
    let bytes = try Data(contentsOf: sidecar)
    try manager.moveItem(at: sidecar, to: outside)
    try manager.createSymbolicLink(at: sidecar, withDestinationURL: outside)

    await #expect(throws: (any Error).self) { try await archive.timedTurns(for: record) }
    await #expect(throws: (any Error).self) { try await archive.delete(record) }
    #expect(try await archive.entries() == [record])
    #expect(try await archive.textData(for: record) == Data(text.utf8))
    #expect(try manager.destinationOfSymbolicLink(atPath: sidecar.path) == outside.path)
    #expect(try Data(contentsOf: outside) == bytes)
  }

  @Test func invalidTimingCannotPublishAnArchive() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let outside = timedLine(.call, text: "Hello.", startSample: 33_600, speakerID: 0)
    await #expect(throws: (any Error).self) {
      try await archive.save(id: UUID(), applicationName: "Zoom", startedAt: start,
        duration: 2, text: "Speaker 1: Hello.", turns: [outside])
    }
    #expect(try await archive.entries().isEmpty)
  }

  @Test func listsNewestFirstAndDeduplicatesRetriedSession() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let newer = UUID()
    let older = UUID()
    let newerStart = start.addingTimeInterval(120)
    let latest = "Speaker: The newer discussion."
    _ = try await archive.save(id: newer, applicationName: "Brave Browser", startedAt: newerStart,
      duration: 14, text: latest)
    _ = try await archive.save(id: older, applicationName: "Zoom", startedAt: start,
      duration: 28, text: "Speaker: The earlier discussion.")

    let reopened = MeetingTranscriptArchive(directory: directory)
    let retried = try await reopened.save(id: newer, applicationName: "Brave Browser", startedAt: newerStart,
      duration: 14, text: latest)
    #expect(retried?.id == newer)
    await #expect(throws: (any Error).self) {
      try await reopened.save(id: newer, applicationName: "Brave Browser", startedAt: newerStart,
        duration: 14, text: "Speaker: The older discussion.")
    }
    let entries = try await reopened.entries()
    #expect(entries.map(\.id) == [newer, older])
    let record = try #require(entries.first)
    #expect(try await reopened.textData(for: record) == Data(latest.utf8))
  }

  @Test func skipsIncompleteAndMalformedEntries() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let intact = UUID()
    let missingBody = UUID()
    let damagedMetadata = UUID()
    for (offset, id) in [intact, missingBody, damagedMetadata].enumerated() {
      _ = try await archive.save(id: id, applicationName: "Brave Browser",
        startedAt: start.addingTimeInterval(Double(offset)), duration: 20, text: "Speaker: Recorded text.")
    }
    let body = directory.appendingPathComponent(missingBody.uuidString).appendingPathComponent("transcript.txt")
    try FileManager.default.removeItem(at: body)
    let metadata = directory.appendingPathComponent(damagedMetadata.uuidString).appendingPathComponent("metadata.json")
    try Data("{ malformed".utf8).write(to: metadata, options: .atomic)

    let reopened = MeetingTranscriptArchive(directory: directory)
    let visible = try await reopened.entries()
    #expect(visible.map(\.id) == [intact])
    let record = try #require(visible.first)
    #expect(try await reopened.textData(for: record) == Data("Speaker: Recorded text.".utf8))
  }

  @Test func deletionRemovesOnlyTheSelectedTranscriptAndCanBeRetriedAfterReopening() async throws {
    let manager = FileManager.default
    let directory = archiveDirectory()
    defer { try? manager.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let removed = try await archive.save(id: UUID(), applicationName: "Brave Browser", startedAt: start,
      duration: 20, text: "Speaker: Remove this one.")
    let keptText = "Speaker: Keep this café transcript."
    let kept = try await archive.save(id: UUID(), applicationName: "Zoom", startedAt: start.addingTimeInterval(60),
      duration: 12, text: keptText)
    let selected = try #require(removed)
    let remaining = try #require(kept)
    let selectedDirectory = directory.appendingPathComponent(selected.id.uuidString)

    try await archive.delete(selected)

    #expect(!manager.fileExists(atPath: selectedDirectory.path))
    #expect(try manager.contentsOfDirectory(atPath: directory.path) == [remaining.id.uuidString])
    #expect(try await archive.entries() == [remaining])
    let reopened = MeetingTranscriptArchive(directory: directory)
    try await reopened.delete(selected)
    #expect(try await reopened.entries() == [remaining])
    #expect(try await reopened.textData(for: remaining) == Data(keptText.utf8))
    await #expect(throws: (any Error).self) { try await reopened.textData(for: selected) }
  }

  @Test func deletionRefusesStaleMetadataAndPreservesUnrelatedFiles() async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)
    let text = "Speaker: Recorded text."
    let saved = try await archive.save(id: UUID(), applicationName: "Brave Browser", startedAt: start,
      duration: 12, text: text)
    let record = try #require(saved)
    let stale = MeetingTranscriptArchive.Entry(id: record.id, applicationName: record.applicationName,
      startedAt: record.startedAt, duration: record.duration + 1, byteCount: record.byteCount)

    await #expect(throws: (any Error).self) { try await archive.delete(stale) }
    #expect(try await archive.entries() == [record])
    #expect(try await archive.textData(for: record) == Data(text.utf8))

    let notes = directory.appendingPathComponent(record.id.uuidString).appendingPathComponent("notes.txt")
    let notesData = Data("Unrelated notes.".utf8)
    try notesData.write(to: notes)

    await #expect(throws: (any Error).self) { try await archive.delete(record) }
    #expect(try await archive.entries() == [record])
    #expect(try await archive.textData(for: record) == Data(text.utf8))
    #expect(try Data(contentsOf: notes) == notesData)
  }

  @Test(arguments: ["", " \n\t\r\n"])
  func blankTranscriptLeavesArchiveEmpty(_ text: String) async throws {
    let directory = archiveDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = MeetingTranscriptArchive(directory: directory)

    let saved = try await archive.save(id: UUID(), applicationName: "Brave Browser", startedAt: start,
      duration: 20, text: text)

    #expect(saved == nil)
    #expect(try await archive.entries().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  @Test func refusesToExportOrDeleteLinkedTranscript() async throws {
    let manager = FileManager.default
    let root = archiveDirectory()
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: root) }
    let directory = root.appendingPathComponent("archive", isDirectory: true)
    let archive = MeetingTranscriptArchive(directory: directory)
    let id = UUID()
    let saved = try await archive.save(id: id, applicationName: "Brave Browser", startedAt: start,
      duration: 12, text: "Speaker: Recorded text.")
    let record = try #require(saved)
    let outside = root.appendingPathComponent("external.txt")
    let externalBytes = Data("Speaker: External text.".utf8)
    #expect(externalBytes.count == record.byteCount)
    try externalBytes.write(to: outside)

    let body = directory.appendingPathComponent(id.uuidString).appendingPathComponent("transcript.txt")
    try manager.removeItem(at: body)
    try manager.createSymbolicLink(at: body, withDestinationURL: outside)

    #expect(try await archive.entries().isEmpty)
    await #expect(throws: (any Error).self) { try await archive.textData(for: record) }
    await #expect(throws: (any Error).self) { try await archive.delete(record) }
    #expect(try manager.destinationOfSymbolicLink(atPath: body.path) == outside.path)
    #expect(try Data(contentsOf: outside) == externalBytes)
  }

  private func archiveDirectory() -> URL {
    FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("kbdcmd-transcripts-\(UUID().uuidString)", isDirectory: true)
  }

  private func timedLine(
    _ source: MeetingAudioSource, text: String, startSample: Int, speakerID: Int? = nil
  ) -> MeetingTranscriptLine {
    let endSample = startSample + 1_600
    var line = MeetingTranscriptLine(source: source, text: text, encoderFrame: 0, lastEncoderFrame: 0)
    line.elapsedSample = startSample
    line.pastEndSample = endSample
    line.playbackSpeaker = speakerID
    line.timedWords = [
      .init(text: text, startSample: startSample, endSample: endSample, speakerID: speakerID,
        speakerLabelStatus: speakerID == nil ? .unknown : .assigned)
    ]
    return line
  }
}
