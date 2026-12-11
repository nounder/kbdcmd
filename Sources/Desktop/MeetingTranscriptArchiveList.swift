import Core
import SwiftUI

extension MeetingTranscriptArchive.Entry {
  var displayDate: String { startedAt.formatted(date: .abbreviated, time: .shortened) }

  var archiveDetails: String {
    archiveDetails(start: displayDate)
  }

  func archiveDetails(start: String) -> String {
    let elapsed = Duration.seconds(duration).formatted(.time(
      pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond))
    let size = ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    return "\(start) · \(elapsed) · \(size)"
  }
}

@MainActor
struct MeetingTranscriptArchiveList: View {
  private typealias Entry = MeetingTranscriptArchive.Entry

  private enum TranscriptAction {
    case view, delete
  }

  private struct ContentSearch: Equatable {
    let query: String
    let entries: [Entry]
  }

  private struct ContentResult {
    let search: ContentSearch
    var matches: Set<UUID> = []
    var error: String?
  }

  let meeting: MeetingTranscription
  let onOpen: (ArchivedMeetingTranscript) -> Void
  let onDelete: (UUID) -> Void

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @Environment(\.calendar) private var calendar
  @Environment(\.locale) private var locale
  @State private var archiveRevision = UUID()
  @State private var entries: [Entry]?
  @State private var searchText = ""
  @State private var contentResult: ContentResult?
  @State private var referenceDate = Date.now
  @State private var entryToDelete: UUID?
  @State private var loadError: String?
  @State private var actionError: String?
  @State private var isPerformingAction = false

  private var palette: DesktopWindowPalette { DesktopWindowPalette(colorScheme: colorScheme) }

  var body: some View {
    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    let search = contentSearch(for: query)
    let result = contentResult?.search == search ? contentResult : nil
    let isSearching = search != nil && result == nil

    LazyVStack(alignment: .leading, spacing: 16) {
      searchHeader(isSearching: isSearching)
      if let loadError {
        HStack(spacing: 10) {
          archiveErrorMessage(loadError)
          Spacer(minLength: 0)
          Button("Retry") { archiveRevision = UUID() }
        }
      }
      if let actionError {
        archiveErrorMessage(actionError)
      }
      if let error = result?.error {
        archiveErrorMessage(error)
      }
      if let entries, !entries.isEmpty {
        let groups = visibleGroups(in: entries, query: query, textMatches: result?.matches ?? [])
        ForEach(groups, id: \.day) { group in
          transcriptGroup(day: group.day, entries: group.entries)
        }
        if groups.isEmpty && !isSearching {
          VStack(alignment: .leading, spacing: 4) {
            Text("No matching transcripts").fontWeight(.medium)
            Text(query.count <= 3
              ? "Enter at least 4 characters to search transcript text."
              : "Try a different app, date, start time, or phrase.")
              .font(.caption)
              .foregroundStyle(palette.secondaryText)
          }
          .accessibilityElement(children: .combine)
        }
      } else if loadError == nil {
        if entries == nil {
          ProgressView("Loading transcripts…")
        } else {
          VStack(alignment: .leading, spacing: 4) {
            Text("No saved transcripts")
              .fontWeight(.medium)
            Text("Transcripts appear here after you click Stop.")
              .font(.caption)
              .foregroundStyle(palette.secondaryText)
          }
          .accessibilityElement(children: .combine)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .task(id: archiveRevision) { await loadEntries() }
    .task(id: search) { await searchContents(search) }
    .onReceive(meeting.$lastArchivedTranscriptID.removeDuplicates().dropFirst()) { _ in
      archiveRevision = UUID()
    }
    .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
      referenceDate = .now
    }
  }

  private func searchHeader(isSearching: Bool) -> some View {
    HStack(spacing: 12) {
      WorkspaceDocumentStyle.sectionHeading(Text("Find a transcript"))
      Spacer(minLength: 0)
      if isSearching {
        ProgressView()
          .controlSize(.small)
          .accessibilityLabel("Searching transcript text")
      }
      TextField("Search app, date, time, or text", text: $searchText)
        .textFieldStyle(.roundedBorder)
        .frame(width: 230)
        .accessibilityHint("Enter at least 4 characters to search transcript text.")
        .help("Search by app, date, or start time. Enter at least 4 characters to search transcript text.")
    }
  }

  private func transcriptGroup(day: Date, entries: [Entry]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      WorkspaceDocumentStyle.groupHeading(Text(dayTitle(for: day)))
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(entries) { entry in
          if entry.id != entries.first?.id {
            Rectangle()
              .fill(palette.separator)
              .frame(height: 1 / displayScale)
              .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
          }
          transcriptRow(entry)
        }
      }
      .background(palette.insetFill, in: RoundedRectangle(cornerRadius: 12))
    }
  }

  private func dayTitle(for day: Date) -> String {
    let today = calendar.startOfDay(for: referenceDate)
    if day == today { return String(localized: "Today") }
    if day == calendar.date(byAdding: .day, value: -1, to: today) { return String(localized: "Yesterday") }
    return formattedDate(day, style: .long)
  }

  private func formattedDate(_ date: Date, style: Date.FormatStyle.DateStyle) -> String {
    date.formatted(Date.FormatStyle(date: style, time: .omitted, locale: locale,
      calendar: calendar, timeZone: calendar.timeZone))
  }

  private func startTime(for entry: Entry) -> String {
    entry.startedAt.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale,
      calendar: calendar, timeZone: calendar.timeZone))
  }

  private func visibleGroups(
    in entries: [Entry], query: String, textMatches: Set<UUID>
  ) -> [(day: Date, entries: [Entry])] {
    let groups = Dictionary(grouping: entries) { calendar.startOfDay(for: $0.startedAt) }
    return groups.sorted { $0.key > $1.key }.compactMap { day, entries in
      if query.isEmpty || dateMatches(day, query: query) { return (day, entries) }
      let matches = entries.filter { entry in
        entry.applicationName.localizedStandardContains(query)
          || textMatches.contains(entry.id)
          || startTime(for: entry).localizedStandardContains(query)
      }
      return matches.isEmpty ? nil : (day, matches)
    }
  }

  private func dateMatches(_ day: Date, query: String) -> Bool {
    let isoDate = day.formatted(Date.ISO8601FormatStyle(timeZone: calendar.timeZone)
      .year().month().day().dateSeparator(.dash))
    return [dayTitle(for: day), formattedDate(day, style: .long), formattedDate(day, style: .abbreviated),
      formattedDate(day, style: .numeric), isoDate].contains { $0.localizedStandardContains(query) }
  }

  private func transcriptRow(_ entry: Entry) -> some View {
    let date = entry.displayDate
    let details = entry.archiveDetails(start: startTime(for: entry))
    return HStack(spacing: 12) {
      Button {
        run(.view, for: entry)
      } label: {
        HStack(spacing: 12) {
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(entry.applicationName)
              .fontWeight(.medium)
            Text(details)
              .font(.caption)
              .foregroundStyle(palette.secondaryText)
              .layoutPriority(1)
          }
          .lineLimit(1)
          Spacer(minLength: 0)
          Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(palette.secondaryText)
            .accessibilityHidden(true)
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("View \(entry.applicationName) transcript, \(entry.archiveDetails)")
      .help("Open \(entry.applicationName) · \(entry.archiveDetails)")
      Button("Delete…", role: .destructive) { entryToDelete = entry.id }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Delete \(entry.applicationName) transcript from \(date)")
        .help("Remove this transcript from the archive")
    }
    .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
    .disabled(isPerformingAction)
    .confirmationDialog("Delete \(entry.applicationName) transcript?", isPresented: Binding(
      get: { entryToDelete == entry.id },
      set: { if !$0 && entryToDelete == entry.id { entryToDelete = nil } }
    ), titleVisibility: .visible) {
      Button("Delete Transcript", role: .destructive) { run(.delete, for: entry) }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("The transcript from \(date) will be permanently removed from the archive.")
    }
  }

  private func archiveErrorMessage(_ message: String) -> some View {
    Label(message, systemImage: "exclamationmark.triangle")
      .font(.caption)
      .foregroundStyle(palette.secondaryText)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func loadEntries() async {
    loadError = nil
    do {
      let savedEntries = try await meeting.archive.entries()
      if !Task.isCancelled { entries = savedEntries }
    } catch {
      if !Task.isCancelled { loadError = "Couldn’t open the transcript archive. \(error.localizedDescription)" }
    }
  }

  private func contentSearch(for query: String) -> ContentSearch? {
    guard query.count > 3, let entries, !entries.isEmpty else { return nil }
    return ContentSearch(query: query, entries: entries)
  }

  private func searchContents(_ search: ContentSearch?) async {
    guard let search else {
      contentResult = nil
      return
    }
    do {
      try await Task.sleep(for: .milliseconds(180))
      let matches = try await meeting.archive.matchingTranscriptIDs(containing: search.query, among: search.entries)
      if !Task.isCancelled { contentResult = ContentResult(search: search, matches: matches) }
    } catch {
      if !Task.isCancelled {
        contentResult = ContentResult(search: search,
          error: "Couldn’t search transcript text. \(error.localizedDescription)")
      }
    }
  }

  private func run(_ action: TranscriptAction, for entry: Entry) {
    guard !isPerformingAction else { return }
    isPerformingAction = true
    actionError = nil
    Task {
      defer { isPerformingAction = false }
      do {
        switch action {
        case .view:
          let data = try await meeting.archive.textData(for: entry)
          onOpen(ArchivedMeetingTranscript(entry: entry, data: data))
        case .delete:
          try await meeting.archive.delete(entry)
          entries?.removeAll { $0.id == entry.id }
          onDelete(entry.id)
          archiveRevision = UUID()
        }
      } catch {
        if action == .delete { archiveRevision = UUID() }
        let operation = switch action {
        case .view: "open"
        case .delete: "delete"
        }
        actionError = "Couldn’t \(operation) the transcript. \(error.localizedDescription)"
      }
    }
  }
}
