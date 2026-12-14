import AppKit
import Core
import SwiftUI

extension MeetingTranscriptArchive.Entry {
  var displayDate: String { startedAt.formatted(date: .abbreviated, time: .shortened) }

  var archiveDetails: String { "\(displayDate) · \(durationAndSize)" }
  var sourceDetails: String { detailsWithSource(archiveDetails) }

  func detailsWithSource(_ details: String) -> String {
    title == nil ? details : "\(applicationName) · \(details)"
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
    case view, copy, download, resetTitle, delete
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
    let days: [Catalog.Day]
    var isComplete = true
    var includesTextMatches = false
    var error: String?
  }

  let meeting: MeetingTranscription
  let onOpen: (ArchivedMeetingTranscript) -> Void
  let onDelete: (UUID) -> Void

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.calendar) private var calendar
  @Environment(\.locale) private var locale
  @Environment(\.timeZone) private var timeZone
  @ViewState private var archiveRevision = UUID()
  @ViewState private var loaded: (request: CatalogRequest, catalog: Catalog)?
  @ViewState private var searchText = ""
  @FocusState private var searchFocused: Bool
  @ViewState private var searchResult: SearchResult?
  @ViewState private var slowSearch: SearchRequest?
  @ViewState private var referenceDate = Date.now
  @ViewState private var download: ArchiveTranscriptExport?
  @ViewState private var entryToDelete: UUID?
  @ViewState private var editingID: UUID?
  @ViewState private var loadError: String?
  @ViewState private var actionError: String?
  @ViewState private var isPerformingAction = false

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
    // Keep the filtered list in place while a rename refreshes the catalog.
    let result = search == nil ? nil : searchResult
    let pending = search.flatMap { result?.request == $0 && result?.isComplete == true ? nil : $0 }

    LazyVStack(alignment: .leading, spacing: 16) {
      searchHeader(isSearching: pending != nil && slowSearch == pending)
      if let loadError {
        HStack(spacing: 10) {
          archiveErrorMessage(loadError)
          Spacer(minLength: 0)
          Button("Retry") { archiveRevision = UUID() }
        }
        .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
      }
      if let actionError {
        archiveErrorMessage(actionError)
          .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
      }
      if let error = result?.error {
        archiveErrorMessage(error)
          .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
      }
      if let snapshot, !snapshot.catalog.days.isEmpty {
        let days = result?.days ?? snapshot.catalog.days
        ForEach(days) { day in transcriptGroup(day) }
        if days.isEmpty, let result, result.error == nil {
          WorkspaceStatusMessage(title: "No matching transcripts",
            detail: Text(result.request.query.count < MeetingTranscriptArchive.minimumTextQueryLength
              ? "Enter at least 4 characters to search transcript text."
              : "Try a different title, app, date, start time, or phrase."))
            .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
        }
      } else if loadError == nil {
        if snapshot == nil {
          ProgressView("Loading transcripts…")
            .controlSize(.small)
            .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
        } else {
          WorkspaceStatusMessage(title: "No saved transcripts", detail: Text("Transcripts appear here after you click Stop."))
            .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .modifier(ArchiveTranscriptExporter(document: $download))
    .task(id: load) { await loadCatalog(load) }
    .task(id: search) { await updateSearch(search, in: snapshot?.catalog) }
    .task(id: pending) {
      slowSearch = nil
      guard let pending else { return }
      try? await Task.sleep(for: .milliseconds(400))
      if !Task.isCancelled { slowSearch = pending }
    }
    .onReceive(meeting.archiveDidChange) { _ in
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
  }

  private func searchHeader(isSearching: Bool) -> some View {
    HStack(spacing: 12) {
      WorkspaceDocumentStyle.sectionHeading(Text("Find a transcript"))
      Spacer(minLength: 0)
      HStack(spacing: 6) {
        TextField("Search transcripts", text: $searchText,
          prompt: Text("Search titles, apps, dates, text").foregroundStyle(palette.secondaryText))
          .textFieldStyle(.plain)
          .font(.body)
          .focused($searchFocused)
          .onChange(of: searchText) { editingID = nil }
          .accessibilityHint("Enter at least 4 characters to search transcript text.")
        ZStack {
          if isSearching {
            ProgressView()
              .controlSize(.small)
              .accessibilityLabel("Searching transcripts")
          }
        }
        .frame(width: 14, height: 14)
      }
      .padding(.horizontal, 10)
      .frame(minWidth: 170, idealWidth: 230, maxWidth: 230, minHeight: WorkspaceDocumentStyle.sectionHeaderHeight)
      .modifier(WorkspaceFieldStyle(focused: $searchFocused))
      .help("Search by title, app, date, or start time. Enter at least 4 characters to search transcript text.")
    }
  }

  private func transcriptGroup(_ day: Catalog.Day) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      WorkspaceDocumentStyle.groupHeading(Text(day.title))
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(day.rows) { row in
          if row.id != day.rows.first?.id {
            WorkspaceDocumentStyle.rowDivider
          }
          transcriptRow(row)
        }
      }
      .background(palette.insetFill, in: RoundedRectangle(cornerRadius: 12))
    }
  }

  private func transcriptRow(_ row: Catalog.Row) -> some View {
    let entry = row.entry
    return HStack(spacing: 10) {
      if editingID == entry.id {
        TranscriptTitleEditor(meeting: meeting, entry: entry, rowTime: row.startTime) {
          if editingID == entry.id { editingID = nil }
        }
      } else {
        Button {
          run(.view, for: entry)
        } label: {
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(entry.displayTitle).fontWeight(.medium)
            Text(entry.detailsWithSource("\(row.startTime) · \(entry.durationAndSize)"))
              .font(.caption)
              .foregroundStyle(palette.secondaryText)
              .layoutPriority(1)
          }
          .lineLimit(1)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.vertical, 12)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("View \(entry.displayTitle) transcript, \(entry.sourceDetails)")
        .help("Open \(entry.displayTitle) · \(entry.sourceDetails)")
        .contextMenu { rowActions(for: entry) }
        Menu {
          rowActions(for: entry)
        } label: {
          Image(systemName: "ellipsis")
            .frame(width: 26, height: 24)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Actions for \(entry.displayTitle), \(entry.displayDate)")
        .help("Transcript actions")
      }
    }
    .frame(minHeight: 40)
    .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
    .disabled(isPerformingAction)
    .confirmationDialog("Delete \(entry.displayTitle) transcript?", isPresented: Binding(
      get: { entryToDelete == entry.id },
      set: { if !$0 && entryToDelete == entry.id { entryToDelete = nil } }
    ), titleVisibility: .visible) {
      Button("Delete Transcript", role: .destructive) { run(.delete, for: entry) }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("The transcript from \(entry.displayDate) will be permanently deleted.")
    }
  }

  @ViewBuilder
  private func rowActions(for entry: Entry) -> some View {
    Button("Copy Transcript", systemImage: "doc.on.doc") { run(.copy, for: entry) }
    Button("Download", systemImage: "arrow.down.to.line") { run(.download, for: entry) }
    Divider()
    Button("Rename…", systemImage: "pencil") { editingID = entry.id }
    if entry.title != nil {
      Button("Use App Name", systemImage: "arrow.uturn.backward") { run(.resetTitle, for: entry) }
    }
    Divider()
    Button("Delete…", systemImage: "trash", role: .destructive) { entryToDelete = entry.id }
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
      loadError = "Couldn’t load your saved transcripts. \(error.localizedDescription)"
    }
  }

  private func updateSearch(_ request: SearchRequest?, in catalog: Catalog?) async {
    guard !Task.isCancelled else { return }
    guard let request, let catalog else {
      searchResult = nil
      return
    }
    var metadataDays: [Catalog.Day] = []
    do {
      let metadata = try await catalog.metadataMatches(for: request.query)
      try Task.checkCancellation()
      metadataDays = metadata.days
      guard !metadata.textCandidates.isEmpty else {
        searchResult = SearchResult(request: request, days: metadataDays)
        return
      }
      // Show quick metadata matches immediately unless doing so would drop transcript
      // text matches that the next scan may confirm again.
      if !metadataDays.isEmpty, searchResult?.includesTextMatches != true {
        searchResult = SearchResult(request: request, days: metadataDays, isComplete: false)
      }
      try await Task.sleep(for: .milliseconds(180))
      let ids = try await meeting.archive.matchingTranscriptIDs(containing: request.query, among: metadata.textCandidates)
      let days = try await catalog.days(including: ids, alongside: metadata)
      try Task.checkCancellation()
      searchResult = SearchResult(request: request, days: days, includesTextMatches: !ids.isEmpty)
    } catch {
      guard !Task.isCancelled else { return }
      searchResult = SearchResult(request: request, days: metadataDays,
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
        case .copy:
          let data = try await meeting.archive.textData(for: entry)
          if !NSPasteboard.general.replaceWithPlainText(String(decoding: data, as: UTF8.self)) {
            actionError = "Couldn’t copy the transcript to the clipboard."
          }
        case .download:
          let data = try await meeting.archive.textData(for: entry)
          download = ArchiveTranscriptExport(entry: entry, data: data)
        case .resetTitle:
          try await meeting.rename(entry, to: "")
        case .delete:
          try await meeting.delete(entry)
          onDelete(entry.id)
          archiveRevision = UUID()
        }
      } catch {
        if action == .delete { archiveRevision = UUID() }
        let operation = switch action {
        case .view: "open"
        case .copy: "copy"
        case .download: "download"
        case .resetTitle: "rename"
        case .delete: "delete"
        }
        actionError = "Couldn’t \(operation) the transcript. \(error.localizedDescription)"
      }
    }
  }
}
