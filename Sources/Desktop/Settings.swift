import Core
import SwiftUI

class SettingsStore: ObservableObject {
  static let shared = SettingsStore()

  @Published var includeMinimizedWindows: Bool {
    didSet { UserDefaults.standard.set(includeMinimizedWindows, forKey: "includeMinimizedWindows") }
  }

  @Published var includeOtherSpacesWindows: Bool {
    didSet {
      UserDefaults.standard.set(includeOtherSpacesWindows, forKey: "includeOtherSpacesWindows")
    }
  }

  @Published var dictationEnabled: Bool {
    didSet { DictationSettings.enabled = dictationEnabled }
  }

  @Published var shortcutBehavior: DictationSettings.ShortcutBehavior {
    didSet { DictationSettings.shortcutBehavior = shortcutBehavior }
  }

  @Published var cancelShortcut: DictationSettings.CancelShortcut {
    didSet { DictationSettings.cancelShortcut = cancelShortcut }
  }

  @Published var microphoneUID: String {
    didSet { DictationSettings.microphoneUID = microphoneUID.isEmpty ? nil : microphoneUID }
  }

  @Published var modelUnloadDelay: DictationSettings.ModelUnloadDelay {
    didSet {
      DictationSettings.modelUnloadDelay = modelUnloadDelay
      Task { await ParakeetTranscriber.shared.updateUnloadDelay() }
    }
  }

  @Published private(set) var microphones: [MicrophoneDevice] = []

  func refreshMicrophones() {
    microphones = MicrophoneDevices.available()
  }

  @Published var muteSystemAudioWhileListening: Bool {
    didSet {
      DictationSettings.muteSystemAudioWhileListening = muteSystemAudioWhileListening
    }
  }

  @Published var inverseTextNormalization: Bool {
    didSet {
      DictationSettings.inverseTextNormalization = inverseTextNormalization
    }
  }

  @Published var hotwordsText: String {
    didSet {
      DictationSettings.hotwords = Self.parseHotwords(hotwordsText)
      applyHotwordsToLoadedModel()
    }
  }

  @Published var hotwordBoost: Float {
    didSet {
      DictationSettings.hotwordBoost = hotwordBoost
      applyHotwordsToLoadedModel()
    }
  }

  private init() {
    self.includeMinimizedWindows = UserDefaults.standard.bool(forKey: "includeMinimizedWindows")
    self.includeOtherSpacesWindows = UserDefaults.standard.bool(forKey: "includeOtherSpacesWindows")
    self.dictationEnabled = DictationSettings.enabled
    self.shortcutBehavior = DictationSettings.shortcutBehavior
    self.cancelShortcut = DictationSettings.cancelShortcut
    self.microphoneUID = DictationSettings.microphoneUID ?? ""
    self.modelUnloadDelay = DictationSettings.modelUnloadDelay
    self.muteSystemAudioWhileListening = DictationSettings.muteSystemAudioWhileListening
    self.inverseTextNormalization = DictationSettings.inverseTextNormalization
    self.hotwordsText = DictationSettings.hotwords.joined(separator: "\n")
    self.hotwordBoost = DictationSettings.hotwordBoost
  }

  private static func parseHotwords(_ text: String) -> [String] {
    text.components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
  }

  private func applyHotwordsToLoadedModel() {
    let phrases = Self.parseHotwords(hotwordsText)
    let boost = hotwordBoost
    Task {
      guard await ParakeetTranscriber.shared.isPrepared else { return }
      try? await ParakeetTranscriber.shared.setHotwords(phrases, boost: boost)
    }
  }
}

struct SettingsView: View {
  @ObservedObject private var settings = SettingsStore.shared
  @ObservedObject private var modelStatus = DictationModelStatus.shared

  var body: some View {
    Form {
      Section {
        LabeledContent("Window cycling") {
          VStack(alignment: .leading, spacing: 6) {
            Toggle("Include minimized windows", isOn: $settings.includeMinimizedWindows)
            Toggle("Include windows from other Spaces", isOn: $settings.includeOtherSpacesWindows)
            settingNote("These options include more windows when cycling through an app's windows.")
          }
        }
      }

      Section("Dictation") {
        Toggle("Enable dictation (Fn)", isOn: $settings.dictationEnabled)
        VStack(alignment: .leading, spacing: 4) {
          Picker("Shortcut behavior", selection: $settings.shortcutBehavior) {
            ForEach(DictationSettings.ShortcutBehavior.allCases) { behavior in
              Text(behavior.rawValue).tag(behavior)
            }
          }
          settingNote(shortcutBehaviorDescription)
        }
        .disabled(!settings.dictationEnabled)
        VStack(alignment: .leading, spacing: 4) {
          Picker("Cancel shortcut", selection: $settings.cancelShortcut) {
            ForEach(DictationSettings.CancelShortcut.allCases) { shortcut in
              Text(shortcut.label).tag(shortcut)
            }
          }
          settingNote("Press this key while recording to discard the audio without inserting text.")
        }
        .disabled(!settings.dictationEnabled)
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Picker("Microphone", selection: $settings.microphoneUID) {
              Text("Default").tag("")
              ForEach(settings.microphones) { device in
                Text(device.name).tag(device.id)
              }
              if !settings.microphoneUID.isEmpty &&
                !settings.microphones.contains(where: { $0.id == settings.microphoneUID }) {
                Text("Unavailable microphone").tag(settings.microphoneUID)
              }
            }
            Button {
              settings.refreshMicrophones()
            } label: {
              Image(systemName: "arrow.clockwise")
            }
            .help("Refresh microphones")
          }
          settingNote("Default follows the microphone selected in macOS Sound settings. Changes apply to the next recording.")
        }
        .disabled(!settings.dictationEnabled)
        VStack(alignment: .leading, spacing: 4) {
          Toggle(
            "Mute system audio while listening",
            isOn: $settings.muteSystemAudioWhileListening
          )
          settingNote("Temporarily mutes playback while recording, then restores its previous mute state.")
        }
        .disabled(!settings.dictationEnabled)
        VStack(alignment: .leading, spacing: 2) {
          Toggle("Format numbers, dates, and times", isOn: $settings.inverseTextNormalization)
          Text("\"ten thirty a m\" becomes \"10:30 AM\"")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .disabled(!settings.dictationEnabled)
        LabeledContent("Model") {
          modelRow
        }
        VStack(alignment: .leading, spacing: 4) {
          Picker("Unload model", selection: $settings.modelUnloadDelay) {
            ForEach(DictationSettings.ModelUnloadDelay.allCases) { delay in
              Text(delay.label).tag(delay)
            }
          }
          settingNote(modelUnloadDescription)
        }
      }

      Section("Custom vocabulary") {
        VStack(alignment: .leading, spacing: 5) {
          Text("Hotwords")
            .font(.headline)
          TextEditor(text: $settings.hotwordsText)
            .font(.body)
            .frame(maxWidth: .infinity, minHeight: 82)
            .padding(4)
            .overlay {
              RoundedRectangle(cornerRadius: 5)
                .stroke(.separator, lineWidth: 1)
            }
          Text("One name, acronym, or phrase per line")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        VStack(alignment: .leading, spacing: 4) {
          Text("Recognition strength")
            .font(.headline)
          Slider(value: $settings.hotwordBoost, in: 0.5...8, step: 0.5)
            .accessibilityValue(recognitionStrengthLabel)
          HStack {
            Text("Subtle")
            Spacer()
            Text("Balanced")
            Spacer()
            Text("Aggressive")
          }
          .font(.caption2)
          .foregroundStyle(.secondary)
          Text("Higher strength recognizes configured terms more often, but may increase false positives.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .formStyle(.grouped)
    .frame(width: 500, height: 520)
    .onAppear {
      modelStatus.refresh()
      settings.refreshMicrophones()
    }
  }

  private var recognitionStrengthLabel: String {
    switch settings.hotwordBoost {
    case ..<2: return "Subtle"
    case ..<6: return "Balanced"
    default: return "Aggressive"
    }
  }

  private var shortcutBehaviorDescription: String {
    switch settings.shortcutBehavior {
    case .auto:
      return "Hold Fn to record until release, or double-tap Fn to start a hands-free recording. Press Fn again to finish."
    case .hold:
      return "Hold Fn while speaking. Release it to transcribe; a quick tap does nothing."
    case .toggle:
      return "Tap Fn once to start recording and again to stop and transcribe. You do not need to hold it."
    }
  }

  private var modelUnloadDescription: String {
    switch settings.modelUnloadDelay {
    case .never:
      return "Keep the model in memory after use for faster dictation."
    case .immediately:
      return "Free model memory as soon as dictation finishes. The next recording reloads it."
    default:
      return "Free model memory after this much idle time. The downloaded model stays on disk and reloads when needed."
    }
  }

  private func settingNote(_ message: String) -> some View {
    Text(message)
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder
  private var modelRow: some View {
    switch modelStatus.state {
    case .notDownloaded:
      HStack {
        Text("Not downloaded (~500 MB)")
          .foregroundStyle(.secondary)
        Button("Download") { downloadAndLoad() }
      }
    case .downloading(let percent):
      HStack {
        ProgressView().controlSize(.small)
        Text("Downloading… \(percent)%")
          .foregroundStyle(.secondary)
      }
    case .notLoaded:
      HStack {
        Text("Unloaded (downloaded)")
          .foregroundStyle(.secondary)
        Button("Load") { load() }
      }
    case .loading:
      HStack {
        ProgressView().controlSize(.small)
        Text("Loading into memory…")
          .foregroundStyle(.secondary)
      }
    case .loaded:
      HStack(spacing: 6) {
        Circle().fill(.green).frame(width: 8, height: 8)
        Text("Loaded in memory")
          .foregroundStyle(.secondary)
        Button("Unload") {
          Task { await ParakeetTranscriber.shared.unloadIfIdle() }
        }
        .disabled(modelStatus.isInUse)
        .help(modelStatus.isInUse ? "Finish dictation before unloading the model" : "Free model memory now")
      }
    }
  }

  private func downloadAndLoad() {
    Task {
      try? await ModelDownloader.shared.download(
        precision: DictationSettings.encoderPrecision) { _, _ in }
      load()
    }
  }

  private func load() {
    Task {
      try? await ParakeetTranscriber.shared.prepare(precision: DictationSettings.encoderPrecision)
      try? await ParakeetTranscriber.shared.warmUp()
    }
  }
}
