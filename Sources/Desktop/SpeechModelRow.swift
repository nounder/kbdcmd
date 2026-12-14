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

  private var inUse: Bool {
    status.isInUse || (model == dictation && dictationLocked) || (model == live && liveLocked)
  }

  private var selectable: Bool {
    model.unavailableReason == nil && (model == .apple || status.state == .loaded || status.state == .notLoaded)
  }

  @ViewBuilder
  static func headings(dictationLocked: Bool, liveLocked: Bool) -> some View {
    columnHeading("Dictation", locked: dictationLocked).frame(width: 80)
    columnHeading("Live Transcribe", locked: liveLocked).frame(width: 104)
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
    ModelTableRow(
      model: .speech(model), subtitle: subtitle, state: status.state,
      availability: status.fileAvailability(for: precision), inUse: inUse,
      assignedFeatures: assignedFeatures, appleOptions: model == .apple ? appleOptions : nil,
      cohereOptions: model == .cohereNano ? .init(dictationLocked: dictationLocked, liveLocked: liveLocked) : nil,
      perform: perform
    ) {
      choice(.dictation, selection: $dictation, locked: dictationLocked)
      choice(.liveTranscribe, selection: $live, locked: liveLocked)
    }
  }

  private var assignedFeatures: String? {
    if model == dictation && model == live { return "Dictation and Live Transcribe" }
    if model == dictation { return "Dictation" }
    if model == live { return "Live Transcribe" }
    return nil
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
}

private extension SpeechModel {
  var languageCoverage: String {
    switch self {
    case .parakeetV3, .parakeetUltra: return "25 languages"
    case .cohereNano: return "14 languages"
    case .apple: return "Managed by macOS"
    }
  }
}

struct CohereSpeechOptions: View {
  let dictationLocked: Bool
  let liveLocked: Bool
  @AppStorage(SpeechUse.dictation.cohereModeKey) private var dictationMode = SpeechUse.dictation.defaultCohereMode
  @AppStorage(SpeechUse.liveTranscribe.cohereModeKey) private var liveMode = SpeechUse.liveTranscribe.defaultCohereMode

  var body: some View {
    picker("Dictation", mode: $dictationMode, locked: dictationLocked)
    picker("Live Transcribe", mode: $liveMode, locked: liveLocked)
  }

  private func picker(_ title: String, mode: Binding<CohereTranscriptMode>, locked: Bool) -> some View {
    HStack(spacing: 8) {
      Text(title)
      Spacer()
      Picker("\(title) mode", selection: mode) {
        Text("Clean").tag(CohereTranscriptMode.clean)
        Text("Verbatim").tag(CohereTranscriptMode.verbatim)
      }
      .settingsMenu()
    }
    .disabled(locked)
    .help(locked ? "Finish recording or testing to change this mode." : "Choose how Cohere transcribes \(title).")
  }
}

struct AppleSpeechOptions: View {
  struct Choice {
    @Binding var language: String
    let usesApple: Bool
    let locked: Bool

    func selection(in languages: AppleSpeechLanguages) -> Binding<String> {
      Binding(get: { languages.resolved(language) ?? "" }, set: { language = $0 })
    }
  }

  let languages: AppleSpeechLanguages?
  let dictation: Choice
  let live: Choice
  let installing: String?
  let install: (String) -> Void

  var needsSetup: Bool {
    guard let languages else { return false }
    return [dictation, live].contains { $0.usesApple && !languages.isInstalled($0.language) }
  }

  var body: some View {
    if let languages {
      if languages.supported.isEmpty {
        Text("No speech languages are available on this Mac.")
      } else {
        let groups = languageGroups(languages)
        picker("Dictation language", choice: dictation, languages: languages, groups: groups)
        picker("Live Transcribe language", choice: live, languages: languages, groups: groups)
        Divider()
        overview(languages)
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
