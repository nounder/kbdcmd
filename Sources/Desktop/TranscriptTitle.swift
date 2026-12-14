import Core
import SwiftUI

struct TranscriptTitleButton: View {
  let title: String
  let details: String
  let edit: () -> Void
  @ViewState private var hovered = false
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    Button(action: edit) {
      HStack(spacing: 5) {
        Text(title)
          .font(.body.weight(.semibold))
          .foregroundStyle(Color.primary)
          .lineLimit(1)
        Image(systemName: "pencil")
          .font(.caption.weight(.medium))
          .foregroundStyle(hovered ? Color.accentColor : DesktopWindowPalette(colorScheme: colorScheme).secondaryText)
          .fixedSize()
      }
      .frame(height: MeetingTranscriptStyle.toolbarContentHeight)
      .background {
        RoundedRectangle(cornerRadius: 6)
          .fill(hovered ? Color.primary.opacity(0.06) : Color.clear)
          .padding(.horizontal, -4)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .accessibilityLabel("Rename transcript, \(title)")
    .accessibilityHint(details)
    .help("Rename \(title) · \(details)")
  }
}

/// One inline field for the recording, its saved copy and the Transcripts list.
struct TranscriptTitleEditor: View {
  let meeting: MeetingTranscription
  var entry: MeetingTranscriptArchive.Entry?
  var rowTime: String?
  let dismiss: () -> Void
  @ViewState private var savedDraft: String?
  @ViewState private var selection: TextSelection?
  @ViewState private var isSaving = false
  @ViewState private var error: String?
  @FocusState private var focused: Bool
  @Environment(\.isEnabled) private var isEnabled

  private var application: String { entry?.applicationName ?? meeting.activeApplicationName ?? "" }
  private var original: String { entry?.displayTitle ?? meeting.activeTitle ?? application }

  private var draft: Binding<String> {
    Binding {
      if let entry { return savedDraft ?? entry.displayTitle }
      return meeting.liveTitleDraft ?? original
    } set: { value in
      let limited = MeetingTranscriptArchive.Entry.limitedTitle(value)
      if entry != nil { savedDraft = limited }
      else { meeting.liveTitleDraft = limited }
    }
  }

  var body: some View {
    let name = MeetingTranscriptArchive.Entry.normalizedTitle(draft.wrappedValue, applicationName: application)
    HStack(spacing: 8) {
      TextField("Transcript name", text: draft, selection: $selection)
        .textFieldStyle(.plain)
        .focused($focused)
        .onSubmit(save)
        .onExitCommand(perform: dismiss)
        .padding(.horizontal, 9)
        .frame(height: WorkspaceDocumentStyle.sectionHeaderHeight)
        .modifier(WorkspaceFieldStyle(focused: $focused))
        .accessibilityHint("Press Return to save or Escape to cancel. Clear the name to use the app name.")
      if let rowTime {
        Text("\(application) · \(rowTime)")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Button("Cancel", action: dismiss)
      Button(name == nil && original != application ? "Use App Name" : "Save", action: save)
        .buttonStyle(.borderedProminent)
        .disabled((name ?? application) == original)
    }
    .disabled(isSaving)
    .onAppear {
      focused = true
      let value = draft.wrappedValue
      selection = TextSelection(range: value.startIndex..<value.endIndex)
    }
    .onChange(of: isEnabled) { _, enabled in
      if !enabled { save() }
    }
    .alert("Couldn’t rename the transcript", isPresented: Binding(
      get: { error != nil }, set: { if !$0 { error = nil } }
    )) {
      Button("OK") { focused = true }
    } message: {
      Text(error ?? "")
    }
  }

  private func save() {
    guard !isSaving else { return }
    guard let entry else {
      meeting.commitLiveTitle()
      return
    }
    guard let savedDraft, savedDraft != entry.displayTitle else {
      dismiss()
      return
    }
    isSaving = true
    Task {
      defer { isSaving = false }
      do {
        try await meeting.rename(entry, to: savedDraft)
        dismiss()
      } catch {
        self.error = error.localizedDescription
      }
    }
  }
}
