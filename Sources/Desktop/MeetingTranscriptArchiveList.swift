import Core
import SwiftUI

extension MeetingTranscriptArchive.Entry {
  var displayDate: String { startedAt.formatted(date: .abbreviated, time: .shortened) }

  var archiveDetails: String {
    let elapsed = Duration.seconds(duration).formatted(.time(
      pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond))
    let size = ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    return "\(displayDate) · \(elapsed) · \(size)"
  }
}

@MainActor
struct MeetingTranscriptArchiveList: View {
  private enum TranscriptAction {
    case view, delete
  }

  let meeting: MeetingTranscription
  let onOpen: (ArchivedMeetingTranscript) -> Void
  let onDelete: (UUID) -> Void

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
    VStack(alignment: .leading, spacing: 10) {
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
      if let entries, !entries.isEmpty {
        LazyVStack(alignment: .leading, spacing: 0) {
          ForEach(entries) { entry in
            if entry.id != entries.first?.id {
              Rectangle()
                .fill(palette.separator)
                .frame(height: 1 / displayScale)
                .padding(.horizontal, 16)
            }
            transcriptRow(entry)
          }
        }
        .background(palette.insetFill, in: RoundedRectangle(cornerRadius: 12))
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
    .onReceive(meeting.$lastArchivedTranscriptID.removeDuplicates().dropFirst()) { _ in
      archiveRevision = UUID()
    }
  }

  private func transcriptRow(_ entry: MeetingTranscriptArchive.Entry) -> some View {
    let date = entry.displayDate
    let details = entry.archiveDetails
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
      .accessibilityLabel("View \(entry.applicationName) transcript, \(details)")
      .help("Open \(entry.applicationName) · \(details)")
      Button("Delete…", role: .destructive) { entryToDelete = entry.id }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Delete \(entry.applicationName) transcript from \(date)")
        .help("Remove this transcript from the archive")
    }
    .padding(.horizontal, 16)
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

  private func run(_ action: TranscriptAction, for entry: MeetingTranscriptArchive.Entry) {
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
