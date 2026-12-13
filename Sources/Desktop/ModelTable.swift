import Core
import SwiftUI

enum ModelOperation {
  case download, load, unload, delete
}

enum ManagedModel {
  case speech(SpeechModel)
  case meeting(MeetingOptionalModel)

  var title: String {
    switch self {
    case .speech(let model): return model.displayName
    case .meeting(let model): return model.displayName
    }
  }

  var unavailableReason: String? {
    guard case .speech(let model) = self else { return nil }
    return model.unavailableReason
  }

  var detail: String {
    switch self {
    case .speech(.parakeetV3): return "Fast on short dictations. Detects the language automatically and supports hotwords."
    case .speech(.parakeetUltra): return "For noisy recordings. Supports the same hotwords as Parakeet TDT v3."
    case .speech(.cohereNano): return "Detects the language automatically. Longer recordings can take more time to process."
    case .speech(.apple): return "These languages apply only when this model is selected."
    case .meeting(.neuralEcho): return "Reduces playback echo picked up by your microphone."
    case .meeting(.speakerDiarization): return "Numbers the voices in the selected app. Your voice appears as “You”."
    }
  }
}

struct ModelTable<Headings: View, Rows: View>: View {
  @ViewBuilder var headings: () -> Headings
  @ViewBuilder var rows: () -> Rows
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    Grid(horizontalSpacing: 12, verticalSpacing: 0) {
      GridRow {
        Text("Model")
          .padding(.leading, WorkspaceDocumentStyle.cardContentInset)
          .gridColumnAlignment(.leading)
        headings()
        Text("Status").gridColumnAlignment(.trailing)
      }
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(DesktopWindowPalette(colorScheme: colorScheme).secondaryText)
      .frame(height: 30)
      .accessibilityAddTraits(.isHeader)
      rows()
    }
  }
}

struct ModelTableRow<Columns: View>: View {
  let model: ManagedModel
  let subtitle: String
  let state: ModelLifecycleState
  let availability: ModelFileAvailability
  let inUse: Bool
  var assignedFeatures: String?
  var appleOptions: AppleSpeechOptions?
  var cohereOptions: CohereSpeechOptions?
  var unloadDelay: Binding<DictationSettings.ModelUnloadDelay>?
  let perform: (ModelOperation) -> Void
  @ViewBuilder var columns: () -> Columns

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.isEnabled) private var isEnabled
  @ViewState private var showsOptions = false
  @ViewState private var confirmingDelete = false
  @ViewState private var downloadFailed = false

  private var palette: DesktopWindowPalette { DesktopWindowPalette(colorScheme: colorScheme) }
  private var hasFiles: Bool {
    availability != .missing || state == .loaded || state == .notLoaded
  }

  private var canDelete: Bool { hasFiles && assignedFeatures == nil && !inUse && !state.isBusy }

  var body: some View {
    GridRow {
      VStack(alignment: .leading, spacing: 4) {
        Text(model.title).fontWeight(.medium)
        Text(subtitle)
          .font(.subheadline)
          .foregroundStyle(palette.secondaryText)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.leading, WorkspaceDocumentStyle.cardContentInset)
      .padding(.vertical, 8)
      .accessibilityElement(children: .combine)

      columns()

      rowStatus
        .lineLimit(1)
        .frame(width: 100, alignment: .trailing)

      WorkspaceOptionsButton(isPresented: $showsOptions) {
        options
      }
      .accessibilityLabel("Options for \(model.title)")
      .padding(.trailing, WorkspaceDocumentStyle.cardContentInset)
      .onChange(of: isEnabled) { if !isEnabled { showsOptions = false } }
      .onChange(of: showsOptions && canDelete) { _, allowed in
        if !allowed { confirmingDelete = false }
      }
      .onChange(of: state) { previous, current in
        downloadFailed = previous.isDownloading && current == .notDownloaded
      }
    }
  }

  @ViewBuilder
  private var rowStatus: some View {
    if model.unavailableReason != nil {
      statusLabel("Unavailable")
    } else if let appleOptions {
      if inUse {
        statusLabel("In use", active: true)
      } else {
        statusLabel(appleOptions.needsSetup ? "Needs setup" : "Available")
      }
    } else {
      switch state {
      case .notDownloaded:
        downloadButton
      case .notLoaded:
        statusLabel("Installed")
      case .loaded:
        statusLabel(inUse ? "In use" : "Loaded", active: true)
      case .downloading(let percent):
        HStack(spacing: 6) {
          ProgressView(value: Double(percent), total: 100)
            .progressViewStyle(.linear)
            .frame(width: 54)
          statusLabel("\(percent)%").monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Downloading \(model.title)")
        .accessibilityValue("\(percent)%")
      case .preparingDownload: progress("Starting…")
      case .verifyingDownload: progress("Verifying…")
      case .checkingFiles: progress("Checking…")
      case .loading: progress("Preparing…")
      case .deleting: progress("Deleting…")
      }
    }
  }

  private func progress(_ label: String) -> some View {
    HStack(spacing: 6) {
      ProgressView().controlSize(.small)
      statusLabel(label)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(model.title) · \(state.displayLabel)")
    .help(state.displayLabel)
  }

  private func statusLabel(_ text: String, active: Bool = false) -> some View {
    HStack(spacing: 5) {
      if active {
        Circle().fill(.green).frame(width: 7, height: 7).accessibilityHidden(true)
      }
      Text(text)
    }
    .font(.subheadline)
    .foregroundStyle(palette.secondaryText)
  }

  private var downloadButton: some View {
    let retry = hasFiles || downloadFailed
    return Button(retry ? "Retry" : "Download") { run(.download) }
      .disabled(inUse)
      .accessibilityLabel(retry ? "Retry downloading \(model.title)" : "Download \(model.title)")
      .help(retry ? "Finish the incomplete download" : "Download and verify \(model.title)")
  }

  private func run(_ operation: ModelOperation) {
    showsOptions = false
    perform(operation)
  }

  @ViewBuilder
  private var options: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(model.title).fontWeight(.semibold)
        Spacer()
        if appleOptions != nil || model.unavailableReason != nil || state != .notDownloaded {
          rowStatus
        }
      }
      if model.unavailableReason == nil { descriptionText(model.detail) }
    }
    if let cohereOptions {
      Divider()
      cohereOptions
      descriptionText("Clean can omit fillers and repeated words. Verbatim aims to keep them. Results vary by language.")
    }
    if let reason = model.unavailableReason {
      Divider()
      descriptionText(reason)
    } else if let appleOptions {
      Divider()
      appleOptions
    } else if confirmingDelete && canDelete {
      Divider()
      Text("Delete these files?").fontWeight(.medium)
      descriptionText("You’ll need to download the model again to use it.")
      HStack {
        Spacer(minLength: 0)
        Button("Cancel") { confirmingDelete = false }
          .keyboardShortcut(.cancelAction)
        Button("Delete files", role: .destructive) {
          guard canDelete else { return }
          run(.delete)
        }
        .foregroundStyle(palette.destructiveText)
      }
    } else if !state.isBusy {
      Divider()
      if state == .notDownloaded {
        WorkspaceOptionRow(detail: Text("Download and verify the model files.")) {
          downloadButton
        }
      } else {
        let loaded = state == .loaded
        let detail = inUse ? "Finish recording or testing to manage this model."
          : loaded ? "Free memory and keep the downloaded files." : "Prepare this model for the next recording."
        WorkspaceOptionRow(detail: Text(detail)) {
          Button(loaded ? "Unload" : "Load") { run(loaded ? .unload : .load) }
            .disabled(inUse)
        }
      }
      if let unloadDelay {
        Divider()
        HStack(spacing: 8) {
          Text("Unload when idle")
          Spacer()
          ModelUnloadPicker(title: "Unload when idle", selection: unloadDelay)
        }
      }
      if hasFiles {
        Divider()
        deleteFiles
      }
    }
  }

  private var deleteFiles: some View {
    let detail = assignedFeatures.map { "Choose another model for \($0) first." }
      ?? "Remove this model from your Mac."
    return WorkspaceOptionRow(detail: Text(detail)) {
      Button("Delete files…") { confirmingDelete = true }
        .disabled(!canDelete)
    }
  }

  private func descriptionText(_ text: String) -> some View {
    Text(text)
      .font(.caption)
      .foregroundStyle(palette.secondaryText)
      .fixedSize(horizontal: false, vertical: true)
  }
}

struct ModelUnloadPicker: View {
  let title: String
  @Binding var selection: DictationSettings.ModelUnloadDelay

  var body: some View {
    Picker(title, selection: $selection) {
      ForEach(DictationSettings.ModelUnloadDelay.allCases) { delay in
        Text(delay.label).tag(delay)
      }
    }
    .settingsMenu()
  }
}
