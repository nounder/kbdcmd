import Core
import SwiftUI

extension MeetingTranscriptArchive.Entry {
  var displayDate: String { startedAt.formatted(date: .abbreviated, time: .shortened) }

  var archiveDetails: String {
    "\(displayDate) · \(durationAndSize)"
  }

  fileprivate var durationAndSize: String {
    let elapsed = Duration.seconds(duration).formatted(.time(
      pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond))
    let size = ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    return "\(elapsed) · \(size)"
  }
}

@MainActor
struct MeetingTranscriptArchiveList: View {
  private typealias Entry = MeetingTranscriptArchive.Entry

  private enum TranscriptAction {
    case view, delete
  }

  private typealias Catalog = MeetingTranscriptArchive.Catalog

  private struct CatalogRequest: Equatable {
    let revision: UUID
    let calendar: Calendar
    let locale: Locale
    let day: Date
  }

  private struct SearchRequest: Equatable {
    let catalog: CatalogRequest
    let query: String
  }

  private struct SearchResult {
    let request: SearchRequest
    var days: [Catalog.Day]
    var isSearchingText: Bool
    var error: String?
  }

  let meeting: MeetingTranscription
  let onOpen: (ArchivedMeetingTranscript) -> Void
  let onDelete: (UUID) -> Void

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @Environment(\.calendar) private var calendar
  @Environment(\.locale) private var locale
  @Environment(\.timeZone) private var timeZone
  @State private var archiveRevision = UUID()
  @State private var loaded: (request: CatalogRequest, catalog: Catalog)?
  @State private var searchText = ""
  @State private var searchResult: SearchResult?
  @State private var referenceDate = Date.now
  @State private var entryToDelete: UUID?
  @State private var loadError: String?
  @State private var actionError: String?
  @State private var isPerformingAction = false

  private var palette: DesktopWindowPalette { DesktopWindowPalette(colorScheme: colorScheme) }

  private var catalogRequest: CatalogRequest {
    var localCalendar = calendar
    localCalendar.timeZone = timeZone
    return CatalogRequest(revision: archiveRevision, calendar: localCalendar, locale: locale,
      day: localCalendar.startOfDay(for: referenceDate))
  }

  var body: some View {
    let load = catalogRequest
    let snapshot = loaded
    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    let search = snapshot.flatMap { snapshot in
      query.isEmpty || snapshot.catalog.days.isEmpty ? nil : SearchRequest(catalog: snapshot.request, query: query)
    }
    let result = searchResult?.request == search ? searchResult : nil
    let isSearching = search != nil && (result?.isSearchingText ?? true)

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
      if let snapshot, !snapshot.catalog.days.isEmpty {
        let days = query.isEmpty ? snapshot.catalog.days : result?.days ?? []
        ForEach(days) { day in transcriptGroup(day) }
        if days.isEmpty && !isSearching && result?.error == nil {
          VStack(alignment: .leading, spacing: 4) {
            Text("No matching transcripts").fontWeight(.medium)
            Text(query.count < MeetingTranscriptArchive.minimumTextQueryLength
              ? "Enter at least 4 characters to search transcript text."
              : "Try a different app, date, start time, or phrase.")
              .font(.caption)
              .foregroundStyle(palette.secondaryText)
          }
          .accessibilityElement(children: .combine)
        }
      } else if loadError == nil {
        if snapshot == nil {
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
    .task(id: load) { await loadCatalog(load) }
    .task(id: search) { await updateSearch(search, in: snapshot?.catalog) }
    .onReceive(meeting.$lastArchivedTranscriptID.removeDuplicates().dropFirst()) { _ in
      archiveRevision = UUID()
    }
    .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
      .merge(with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))) { _ in
      referenceDate = .now
    }
    // A change to the user's time format can leave the locale identifier unchanged.
    .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)
      .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange))) { _ in
      referenceDate = .now
      archiveRevision = UUID()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)
      .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange))) { _ in
      referenceDate = .now
      archiveRevision = UUID()
    }
  }

  private func searchHeader(isSearching: Bool) -> some View {
    HStack(spacing: 12) {
      WorkspaceDocumentStyle.sectionHeading(Text("Find a transcript"))
      Spacer(minLength: 0)
      if isSearching {
        ProgressView()
          .controlSize(.small)
          .accessibilityLabel("Searching transcripts")
      }
      TextField("Search app, date, time, or text", text: $searchText)
        .textFieldStyle(.roundedBorder)
        .frame(width: 230)
        .accessibilityHint("Enter at least 4 characters to search transcript text.")
        .help("Search by app, date, or start time. Enter at least 4 characters to search transcript text.")
    }
  }

  private func transcriptGroup(_ day: Catalog.Day) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      WorkspaceDocumentStyle.groupHeading(Text(day.title))
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(day.rows) { row in
          if row.id != day.rows.first?.id {
            Rectangle()
              .fill(palette.separator)
              .frame(height: 1 / displayScale)
              .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
          }
          transcriptRow(row)
        }
      }
      .background(palette.insetFill, in: RoundedRectangle(cornerRadius: 12))
    }
  }

  private func transcriptRow(_ row: Catalog.Row) -> some View {
    let entry = row.entry
    let date = entry.displayDate
    let durationAndSize = entry.durationAndSize
    let fullDetails = "\(date) · \(durationAndSize)"
    return HStack(spacing: 12) {
      Button {
        run(.view, for: entry)
      } label: {
        HStack(spacing: 12) {
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(entry.applicationName)
              .fontWeight(.medium)
            Text("\(row.startTime) · \(durationAndSize)")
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
      .accessibilityLabel("View \(entry.applicationName) transcript, \(fullDetails)")
      .help("Open \(entry.applicationName) · \(fullDetails)")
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

  private func loadCatalog(_ request: CatalogRequest) async {
    guard !Task.isCancelled else { return }
    loadError = nil
    do {
      let catalog = try await meeting.archive.catalog(calendar: request.calendar, locale: request.locale,
        referenceDate: request.day)
      if !Task.isCancelled { loaded = (request, catalog) }
    } catch {
      guard !Task.isCancelled else { return }
      loaded = nil
      loadError = "Couldn’t open the transcript archive. \(error.localizedDescription)"
    }
  }

  private func updateSearch(_ request: SearchRequest?, in catalog: Catalog?) async {
    guard !Task.isCancelled else { return }
    guard let request, let catalog else {
      searchResult = nil
      return
    }
    do {
      let metadata = try await catalog.metadataMatches(for: request.query)
      try Task.checkCancellation()
      searchResult = SearchResult(request: request, days: metadata.days, isSearchingText: !metadata.textCandidates.isEmpty)
      guard !metadata.textCandidates.isEmpty else { return }
      try await Task.sleep(for: .milliseconds(180))
      let ids = try await meeting.archive.matchingTranscriptIDs(containing: request.query, among: metadata.textCandidates)
      let days = try await catalog.days(including: ids, alongside: metadata)
      try Task.checkCancellation()
      searchResult = SearchResult(request: request, days: days, isSearchingText: false)
    } catch {
      guard !Task.isCancelled else { return }
      let days = searchResult?.request == request ? searchResult?.days ?? [] : []
      searchResult = SearchResult(request: request, days: days, isSearchingText: false,
        error: "Couldn’t search transcript text. \(error.localizedDescription)")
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
