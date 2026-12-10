import AppKit
import Core
import SwiftUI
import UniformTypeIdentifiers

private extension MeetingTranscriptArchive.Entry {
  var displayDate: String { startedAt.formatted(date: .abbreviated, time: .shortened) }
}

struct MeetingTranscriptArchiveList: View {
  private enum TranscriptAction {
    case view, download, delete
  }

  private static let filenameDate: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HHmmss"
    return formatter
  }()

  let meeting: MeetingTranscription
  let archivedTranscriptWindow: ArchivedMeetingTranscriptWindow

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @State private var archiveRevision = UUID()
  @State private var entries: [MeetingTranscriptArchive.Entry]?
  @State private var entryToDelete: UUID?
  @State private var loadError: String?
  @State private var actionError: String?
  @State private var isPerformingAction = false

  private var palette: DesktopWindowPalette { DesktopWindowPalette(colorScheme: colorScheme) }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("Transcript archive")
        .fontWeight(.semibold)
        .accessibilityAddTraits(.isHeader)
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 5)

      if let loadError {
        HStack(spacing: 10) {
          archiveErrorMessage(loadError)
          Spacer(minLength: 0)
          Button("Retry") { Task { await loadEntries() } }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
      }
      if let actionError {
        archiveErrorMessage(actionError)
          .padding(.horizontal, 14)
          .padding(.vertical, 8)
      }

      if let entries {
        if entries.isEmpty {
          Text("Transcripts appear here after you click Stop.")
            .font(.caption)
            .foregroundStyle(palette.secondaryText)
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        } else {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(entries) { entry in
              if entry.id != entries.first?.id {
                Rectangle()
                  .fill(palette.separator)
                  .frame(height: 1 / displayScale)
                  .padding(.leading, 14)
              }
              transcriptRow(entry)
            }
          }
        }
      } else if loadError == nil {
        ProgressView("Loading transcripts…")
          .font(.caption)
          .padding(.horizontal, 14)
          .padding(.bottom, 12)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .task(id: archiveRevision) { await loadEntries() }
    .onReceive(meeting.$lastArchivedTranscriptID.removeDuplicates().dropFirst()) { _ in
      archiveRevision = UUID()
    }
  }

  private func transcriptRow(_ entry: MeetingTranscriptArchive.Entry) -> some View {
    let date = entry.displayDate
    let duration = Duration.seconds(entry.duration).formatted(.time(
      pattern: entry.duration >= 3600 ? .hourMinuteSecond : .minuteSecond))
    let size = ByteCountFormatter.string(fromByteCount: Int64(entry.byteCount), countStyle: .file)
    let details = "\(date) · \(duration) · \(size)"
    return HStack(spacing: 8) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(entry.applicationName)
          .fontWeight(.medium)
          .help(entry.applicationName)
        Text(details)
          .font(.caption)
          .foregroundStyle(palette.secondaryText)
          .layoutPriority(1)
          .help(details)
      }
      .lineLimit(1)
      .accessibilityElement(children: .combine)
      Spacer(minLength: 4)
      HStack(spacing: 8) {
        Button("View") { run(.view, for: entry) }
          .accessibilityLabel("View \(entry.applicationName) transcript from \(date)")
          .help("Open the saved transcript")
        Button("Download…") { run(.download, for: entry) }
          .accessibilityLabel("Download \(entry.applicationName) transcript from \(date)")
          .help("Save a plain-text copy of this transcript")
        Button("Delete…", role: .destructive) { entryToDelete = entry.id }
          .accessibilityLabel("Delete \(entry.applicationName) transcript from \(date)")
          .help("Remove this transcript from the archive")
      }
      .fixedSize(horizontal: true, vertical: false)
      .disabled(isPerformingAction)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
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

  private func run(_ action: TranscriptAction, for entry: MeetingTranscriptArchive.Entry) {
    guard !isPerformingAction else { return }
    let window = NSApp.keyWindow
    isPerformingAction = true
    actionError = nil
    Task {
      defer { isPerformingAction = false }
      do {
        switch action {
        case .view:
          let data = try await meeting.archive.textData(for: entry)
          archivedTranscriptWindow.show(
            text: String(decoding: data, as: UTF8.self), entryID: entry.id,
            title: "\(entry.applicationName) \(entry.displayDate)", relativeTo: window)
        case .download:
          let data = try await meeting.archive.textData(for: entry)
          try await exportTranscript(data, startedAt: entry.startedAt, from: window)
        case .delete:
          try await meeting.archive.delete(entry)
          archivedTranscriptWindow.close(ifShowing: entry.id)
          entries?.removeAll { $0.id == entry.id }
          archiveRevision = UUID()
        }
      } catch {
        if action == .delete { archiveRevision = UUID() }
        let operation = switch action {
        case .view: "open"
        case .download: "download"
        case .delete: "delete"
        }
        actionError = "Couldn’t \(operation) the transcript. \(error.localizedDescription)"
      }
    }
  }

  private func exportTranscript(_ data: Data, startedAt: Date, from window: NSWindow?) async throws {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.plainText]
    panel.canCreateDirectories = true
    panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    panel.nameFieldStringValue = "Meeting Transcript \(Self.filenameDate.string(from: startedAt)).txt"
    let response = if let window, window.isVisible {
      await panel.beginSheetModal(for: window)
    } else {
      await panel.begin()
    }
    guard response == .OK, let destination = panel.url else { return }
    try await Task.detached(priority: .userInitiated) {
      try data.write(to: destination, options: .atomic)
    }.value
  }
}
