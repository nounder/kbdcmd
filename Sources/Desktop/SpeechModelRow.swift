import AppKit
import Core
import SwiftUI

struct SpeechModelRow: View {
  let model: SpeechModel
  @ObservedObject var status: DictationModelStatus
  let precision: ParakeetEncoderPrecision
  @Binding var dictation: SpeechModel
  @Binding var live: SpeechModel
  let dictationLocked: Bool
  let liveLocked: Bool
  let appleOptions: AppleSpeechOptions
  let perform: (ModelOperation) -> Void

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.isEnabled) private var isEnabled
  @ViewState private var showsOptions = false
  @ViewState private var confirmingDelete = false
  @ViewState private var downloadFailed = false

  private var palette: DesktopWindowPalette { DesktopWindowPalette(colorScheme: colorScheme) }
  private var assigned: Bool { model == dictation || model == live }
  private var inUse: Bool {
    status.isInUse || (model == dictation && dictationLocked) || (model == live && liveLocked)
  }

  private var selectable: Bool {
    model.unavailableReason == nil && (model == .apple || status.state == .loaded || status.state == .notLoaded)
  }

  private var hasFiles: Bool {
    status.fileAvailability(for: precision) != .missing || status.state == .loaded || status.state == .notLoaded
  }

  private var canDelete: Bool { hasFiles && !assigned && !inUse && !status.state.isBusy }

  static func header(dictationLocked: Bool, liveLocked: Bool) -> some View {
    GridRow {
      Text("Model")
        .padding(.leading, WorkspaceDocumentStyle.cardContentInset)
        .gridColumnAlignment(.leading)
      columnHeading("Dictation", locked: dictationLocked).frame(width: 80)
      columnHeading("Live Transcribe", locked: liveLocked).frame(width: 104)
      Text("Status").gridColumnAlignment(.trailing)
    }
    .font(.subheadline.weight(.semibold))
    .frame(height: 30)
    .accessibilityAddTraits(.isHeader)
  }

  private static func columnHeading(_ title: String, locked: Bool) -> some View {
    Text(title)
      .overlay(alignment: .leading) {
        if locked {
          Image(systemName: "lock.fill").font(.caption2).offset(x: -13)
        }
      }
      .help(locked ? "Finish recording or testing to change this choice." : "Choose a model for \(title).")
  }

  var body: some View {
    GridRow {
      VStack(alignment: .leading, spacing: 4) {
        Text(model.displayName).fontWeight(.medium)
        Text(subtitle)
          .font(.subheadline)
          .foregroundStyle(palette.secondaryText)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.leading, WorkspaceDocumentStyle.cardContentInset)
      .padding(.vertical, 8)
      .accessibilityElement(children: .combine)

      choice(.dictation, selection: $dictation, locked: dictationLocked)
      choice(.liveTranscribe, selection: $live, locked: liveLocked)

      rowStatus
        .lineLimit(1)
        .frame(width: 100, alignment: .trailing)

      WorkspaceOptionsButton(isPresented: $showsOptions) {
        options
      }
      .accessibilityLabel("Options for \(model.displayName)")
      .padding(.trailing, WorkspaceDocumentStyle.cardContentInset)
      .onChange(of: isEnabled) { if !isEnabled { showsOptions = false } }
      .onChange(of: showsOptions && canDelete) { _, allowed in
        if !allowed { confirmingDelete = false }
      }
      .onChange(of: status.state) { previous, current in
        downloadFailed = previous.isDownloading && current == .notDownloaded
      }
    }
  }

  private var subtitle: String {
    guard let bytes = SpeechSelection(model: model, precision: precision).downloadSizeBytes else {
      return model.languageCoverage
    }
    let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    return "\(size) · \(model.languageCoverage)"
  }

  private func choice(_ use: SpeechUse, selection: Binding<SpeechModel>, locked: Bool) -> some View {
    let feature = use == .dictation ? "Dictation" : "Live Transcribe"
    let label = "\(model.displayName) for \(feature)"
    let help: String
    if locked {
      help = "Finish recording or testing to change the \(feature) model."
    } else if selectable {
      help = "Use \(label)"
    } else if let reason = model.unavailableReason {
      help = reason
    } else {
      help = status.state.isBusy ? status.state.displayLabel : "Download \(model.displayName) first."
    }
    return SpeechModelRadioButton(label: label, model: model, selection: selection)
      .fixedSize()
      .disabled(locked || !selectable)
      .help(help)
  }

  @ViewBuilder
  private var rowStatus: some View {
    if model.unavailableReason != nil {
      statusLabel("Unavailable")
    } else if model == .apple {
      if inUse {
        statusLabel("In use", active: true)
      } else {
        statusLabel(appleOptions.needsSetup ? "Needs setup" : "Available")
      }
    } else {
      switch status.state {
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
        .accessibilityLabel("Downloading \(model.displayName)")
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
    .accessibilityLabel("\(model.displayName) · \(status.state.displayLabel)")
    .help(status.state.displayLabel)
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
      .accessibilityLabel(retry ? "Retry downloading \(model.displayName)" : "Download \(model.displayName)")
      .help(retry ? "Finish the incomplete download" : "Download and verify \(model.displayName)")
  }

  private func run(_ operation: ModelOperation) {
    showsOptions = false
    perform(operation)
  }

  @ViewBuilder
  private var options: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(model.displayName).fontWeight(.semibold)
        Spacer()
        if model == .apple || model.unavailableReason != nil || status.state != .notDownloaded {
          rowStatus
        }
      }
      if let detail = model.detail { descriptionText(detail) }
    }
    if let reason = model.unavailableReason {
      Divider()
      descriptionText(reason)
    } else if model == .apple {
      Divider()
      appleOptions
    } else if confirmingDelete && canDelete {
      Divider()
      Text("Delete these files?").fontWeight(.medium)
      descriptionText("You’ll need to download the model again to use it.")
      HStack {
        Button("Cancel") { confirmingDelete = false }
          .keyboardShortcut(.cancelAction)
        Spacer()
        Button("Delete files", role: .destructive) {
          guard canDelete else { return }
          run(.delete)
        }
        .foregroundStyle(palette.destructiveText)
      }
    } else if !status.state.isBusy {
      Divider()
      VStack(alignment: .leading, spacing: 4) {
        if status.state == .notDownloaded {
          downloadButton
          descriptionText("Download and verify the model files on this Mac.")
        } else {
          let loaded = status.state == .loaded
          Button(loaded ? "Unload" : "Load") { run(loaded ? .unload : .load) }
            .disabled(inUse)
          descriptionText(inUse ? "Finish recording or testing to manage this model."
            : loaded ? "Free memory and keep the downloaded files." : "Prepare this model for the next recording.")
        }
      }
      if hasFiles {
        Divider()
        deleteFiles
      }
    }
  }

  private var deleteFiles: some View {
    VStack(alignment: .leading, spacing: 4) {
      Button("Delete files…") { confirmingDelete = true }
        .disabled(!canDelete)
      descriptionText(assigned ? "Choose another model for \(assignedFeatures) before deleting these files."
        : "Remove the downloaded model from this Mac.")
    }
  }

  private var assignedFeatures: String {
    if model == dictation && model == live { return "Dictation and Live Transcribe" }
    return model == dictation ? "Dictation" : "Live Transcribe"
  }

  private func descriptionText(_ text: String) -> some View {
    Text(text)
      .font(.caption)
      .foregroundStyle(palette.secondaryText)
      .fixedSize(horizontal: false, vertical: true)
  }
}

private extension SpeechModel {
  var languageCoverage: String {
    switch self {
    case .parakeetV3, .parakeetUltra: return "25 languages"
    case .cohereNano: return "14 languages"
    case .apple: return "Managed by macOS"
    }
  }

  var detail: String? {
    switch self {
    case .parakeetV3: return "Fast on short dictations. Detects the language automatically and supports hotwords."
    case .parakeetUltra: return "For noisy recordings. Supports the same hotwords as Parakeet TDT v3."
    case .cohereNano: return "Detects the language automatically. Longer recordings can take more time to process."
    case .apple: return nil
    }
  }
}

struct AppleSpeechOptions: View {
  struct Choice {
    @Binding var language: String
    let locked: Bool

    func selection(in languages: AppleSpeechLanguages) -> Binding<String> {
      Binding(get: { languages.resolved(language) ?? "" }, set: { language = $0 })
    }
  }

  let languages: AppleSpeechLanguages?
  let dictation: Choice?
  let live: Choice?
  let installing: String?
  let install: (String) -> Void

  var needsSetup: Bool {
    guard let languages else { return false }
    return [dictation, live].compactMap { $0 }.contains { !languages.isInstalled($0.language) }
  }

  var body: some View {
    if let languages {
      if languages.supported.isEmpty {
        Text("No speech languages are available on this Mac.")
      } else if dictation == nil && live == nil {
        overview(languages)
      } else {
        let groups = languageGroups(languages)
        if let dictation {
          picker("Dictation language", choice: dictation, languages: languages, groups: groups)
        }
        if let live {
          picker("Live Transcribe language", choice: live, languages: languages, groups: groups)
        }
      }
    } else {
      progress("Checking languages…")
    }
  }

  @ViewBuilder
  private func overview(_ languages: AppleSpeechLanguages) -> some View {
    // macOS reports each region separately. Keep the variants in the menus.
    let installed = Set(languages.supported.filter(languages.installed.contains).map(baseLanguageName))
    let others = Set(languages.supported.map(baseLanguageName)).subtracting(installed)
    languageList("Installed", names: installed)
    languageList("Available to download", names: others)
    Text("Select this model for Dictation or Live Transcribe to choose a language and region.")
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func baseLanguageName(_ identifier: String) -> String {
    guard let code = Locale(identifier: identifier).language.languageCode?.identifier else { return identifier }
    return Locale.current.localizedString(forLanguageCode: code) ?? code
  }

  @ViewBuilder
  private func languageList(_ title: String, names: Set<String>) -> some View {
    if !names.isEmpty {
      VStack(alignment: .leading, spacing: 4) {
        Text(title).fontWeight(.medium).accessibilityAddTraits(.isHeader)
        Text(names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.joined(separator: ", "))
          .font(.subheadline)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func progress(_ title: String) -> some View {
    HStack(spacing: 5) {
      ProgressView().controlSize(.small)
      Text(title).font(.caption).foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
  }

  private func picker(
    _ title: String, choice: Choice, languages: AppleSpeechLanguages, groups: [LanguageGroup]
  ) -> some View {
    let selected = languages.resolved(choice.language)
    return VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text(title).fontWeight(.medium)
        Spacer()
        if let selected {
          if languages.installed.contains(selected) {
            Text("Installed").font(.caption).foregroundStyle(.secondary)
          } else if installing == selected {
            progress("Downloading…")
          } else {
            Button("Download") { install(selected) }
              .disabled(installing != nil)
              .accessibilityLabel("Download \(languageName(selected))")
          }
        }
      }
      .frame(minHeight: 24)
      Picker(title, selection: choice.selection(in: languages)) {
        if selected == nil { Text("Choose a language").tag("") }
        ForEach(groups) { group in
          Section(group.title) {
            ForEach(group.languages, id: \.self) { identifier in
              Text(languageName(identifier)).tag(identifier)
            }
          }
        }
      }
      .settingsMenu(width: nil)
      .disabled(installing != nil)
    }
    .disabled(choice.locked)
    .help(choice.locked ? "Finish recording or testing to change the language." : title)
  }

  private struct LanguageGroup: Identifiable {
    let title: String
    let languages: [String]
    var id: String { title }
  }

  private func languageGroups(_ languages: AppleSpeechLanguages) -> [LanguageGroup] {
    let sorted = languages.supported.sorted {
      languageName($0).localizedStandardCompare(languageName($1)) == .orderedAscending
    }
    return [
      LanguageGroup(title: "Installed", languages: sorted.filter(languages.installed.contains)),
      LanguageGroup(title: "Available to download", languages: sorted.filter { !languages.installed.contains($0) }),
    ].filter { !$0.languages.isEmpty }
  }

  private func languageName(_ identifier: String) -> String {
    Locale.current.localizedString(forIdentifier: identifier) ?? identifier
  }
}

/// A SwiftUI radio-group picker lays out its own list. Use native radio cells
/// so each feature can have a selection in the same grid of model rows.
private struct SpeechModelRadioButton: NSViewRepresentable {
  let label: String
  let model: SpeechModel
  @Binding var selection: SpeechModel

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSButton {
    let button = NSButton(radioButtonWithTitle: "", target: context.coordinator, action: #selector(Coordinator.choose))
    button.setAccessibilityRole(.radioButton)
    return button
  }

  func updateNSView(_ button: NSButton, context: Context) {
    button.setAccessibilityLabel(label)
    button.isEnabled = context.environment.isEnabled
    button.state = selection == model ? .on : .off
    context.coordinator.select = { selection = model }
  }

  final class Coordinator: NSObject {
    var select: (() -> Void)?

    @objc func choose() { select?() }
  }
}
