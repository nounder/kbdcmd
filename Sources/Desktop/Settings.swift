import AppKit
import Core
import ServiceManagement
import SwiftUI

final class LoginItemSettings: ObservableObject {
  @Published private(set) var status = SMAppService.mainApp.status
  @Published private(set) var legacyInstallation = LegacyLaunchAgent.Installation.absent
  @Published private(set) var errorMessage: String?

  private let legacyAgent = LegacyLaunchAgent()

  var isRegistered: Bool { status == .enabled || status == .requiresApproval }
  var description: String {
    switch legacyInstallation {
    case .installed: return "The CLI daemon is configured to start at login."
    case .unrecognized: return "A custom Kbdcmd launch agent is installed. Manage it separately before enabling app startup here."
    case .absent: break
    }
    switch status {
    case .enabled: return "Kbdcmd will start when you log in."
    case .requiresApproval: return "Allow Kbdcmd in System Settings → General → Login Items."
    case .notRegistered, .notFound: return "Start Kbdcmd automatically when you log in."
    @unknown default: return "Check Login Items in System Settings."
    }
  }

  func refresh() {
    status = SMAppService.mainApp.status
    legacyInstallation = legacyAgent.installation
  }

  func setRegistered(_ registered: Bool) {
    defer { refresh() }
    if registered && legacyAgent.installation != .absent { return }
    do {
      if registered {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
      errorMessage = nil
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func switchToMenuBarApp() {
    defer { refresh() }
    do {
      try legacyAgent.migrate {
        let service = SMAppService.mainApp
        if service.status != .enabled && service.status != .requiresApproval {
          try service.register()
        }
      }
      errorMessage = nil
    } catch {
      errorMessage = error.localizedDescription
    }
  }
}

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

  @Published var appSwitchingEnabled = ShortcutFeature.appSwitching.isEnabled {
    didSet { ShortcutFeature.appSwitching.isEnabled = appSwitchingEnabled }
  }

  @Published var capsLockShortcutsEnabled: Bool {
    didSet { KeyListener.shared.capsLockShortcutsEnabled = capsLockShortcutsEnabled }
  }

  @Published var clickHintsEnabled = ShortcutFeature.clickHints.isEnabled {
    didSet { ShortcutFeature.clickHints.isEnabled = clickHintsEnabled }
  }

  @Published var dateSnippetsEnabled = ShortcutFeature.dateSnippets.isEnabled {
    didSet { ShortcutFeature.dateSnippets.isEnabled = dateSnippetsEnabled }
  }

  @Published var dictationEnabled: Bool {
    didSet { DictationSettings.enabled = dictationEnabled }
  }

  @Published var transcribeShortcut: TranscribeShortcut {
    didSet { DictationController.shared.transcribeShortcut = transcribeShortcut }
  }

  @Published var shortcutBehavior: DictationSettings.ShortcutBehavior {
    didSet { DictationSettings.shortcutBehavior = shortcutBehavior }
  }

  @Published var cancelShortcut: DictationSettings.CancelShortcut {
    didSet { DictationSettings.cancelShortcut = cancelShortcut }
  }

  @Published var dictationInsertMode = DictationSettings.insertMode {
    didSet { DictationSettings.insertMode = dictationInsertMode }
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
      guard hotwordsText.utf8.prefix(8_193).count <= 8_192 else {
        hotwordError = "Custom vocabulary is too large."
        return
      }
      let phrases = Self.parseHotwords(hotwordsText)
      do {
        try DictationSettings.validateHotwords(phrases)
        hotwordError = nil
        DictationSettings.hotwords = phrases
        applyHotwordsToLoadedModel()
      } catch {
        hotwordError = error.localizedDescription
      }
    }
  }

  @Published private(set) var hotwordError: String?
  private var hotwordUpdateTask: Task<Void, Never>?

  @Published var hotwordBoost: Float {
    didSet {
      DictationSettings.hotwordBoost = hotwordBoost
      applyHotwordsToLoadedModel()
    }
  }

  private init() {
    self.includeMinimizedWindows = UserDefaults.standard.bool(forKey: "includeMinimizedWindows")
    self.includeOtherSpacesWindows = UserDefaults.standard.bool(forKey: "includeOtherSpacesWindows")
    self.capsLockShortcutsEnabled = KeyListener.shared.capsLockShortcutsEnabled
    self.dictationEnabled = DictationSettings.enabled
    self.transcribeShortcut = DictationController.shared.transcribeShortcut
    self.shortcutBehavior = DictationSettings.shortcutBehavior
    self.cancelShortcut = DictationSettings.cancelShortcut
    self.microphoneUID = DictationSettings.microphoneUID ?? ""
    self.modelUnloadDelay = DictationSettings.modelUnloadDelay
    self.muteSystemAudioWhileListening = DictationSettings.muteSystemAudioWhileListening
    self.inverseTextNormalization = DictationSettings.inverseTextNormalization
    let savedHotwords = DictationSettings.hotwords
    do {
      try DictationSettings.validateHotwords(savedHotwords)
      self.hotwordsText = savedHotwords.joined(separator: "\n")
    } catch {
      self.hotwordsText = ""
      self.hotwordError = "The saved vocabulary exceeds the current limits. Enter a smaller list to replace it."
    }
    self.hotwordBoost = DictationSettings.hotwordBoost
  }

  private static func parseHotwords(_ text: String) -> [String] {
    text.components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
  }

  private func applyHotwordsToLoadedModel() {
    let phrases = DictationSettings.hotwords
    let boost = hotwordBoost
    hotwordUpdateTask?.cancel()
    hotwordUpdateTask = Task {
      guard (try? await Task.sleep(for: .milliseconds(200))) != nil,
        await ParakeetTranscriber.shared.isPrepared
      else { return }
      try? await ParakeetTranscriber.shared.setHotwords(phrases, boost: boost)
    }
  }
}

struct SettingsView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @ObservedObject private var settings = SettingsStore.shared
  @ObservedObject private var modelStatus = DictationModelStatus.shared
  @StateObject private var loginItem = LoginItemSettings()
  @StateObject private var shortcutRecorder = TranscribeShortcutRecorder()
  @State private var showStartupSwitchConfirmation = false
  @State private var showDeleteConfirmation = false
  @State private var operationError: String?

  private var palette: DesktopWindowPalette { DesktopWindowPalette(colorScheme: colorScheme) }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        settingsGroup("General") {
          launchAtLoginRow
          if let error = loginItem.errorMessage {
            Text(error)
              .font(.caption)
              .foregroundStyle(.red)
              .padding(.horizontal, 14)
              .padding(.bottom, 8)
          }
        }

        settingsGroup("Features") {
          toggleRow(
            "Enable Caps Lock shortcuts",
            detail: "Use Caps Lock to move and resize windows or scroll.",
            isOn: $settings.capsLockShortcutsEnabled
          )
          rowDivider
          toggleRow(
            "Enable click hints",
            detail: "Press Right Command + / to show keyboard labels for clickable items.",
            isOn: $settings.clickHintsEnabled
          )
          rowDivider
          toggleRow(
            "Enable date snippets",
            detail: "Type tdf for YYYY-MM-DD or tds for YYMMDD.",
            isOn: $settings.dateSnippetsEnabled
          )
        }

        settingsGroup("App switching") {
          toggleRow(
            "Enable app switching",
            detail: "Use Right Command and an assigned key to switch apps or cycle their windows.",
            isOn: $settings.appSwitchingEnabled
          )
          rowDivider
          toggleRow("Include minimized windows", detail: "Show minimized windows when cycling.", isOn: $settings.includeMinimizedWindows)
            .disabled(!settings.appSwitchingEnabled)
          rowDivider
          toggleRow(
            "Include windows from other Spaces",
            detail: "Unavailable in this build.",
            isOn: $settings.includeOtherSpacesWindows
          )
          .disabled(true)
        }

        settingsGroup("Dictation") {
          toggleRow("Enable dictation", isOn: $settings.dictationEnabled)
          rowDivider
          transcribeShortcutRow
            .disabled(!settings.dictationEnabled)
          rowDivider
          settingRow("Shortcut behavior", detail: shortcutBehaviorDescription) {
            Picker("Shortcut behavior", selection: $settings.shortcutBehavior) {
              ForEach(DictationSettings.ShortcutBehavior.allCases) { behavior in
                Text(behavior.rawValue).tag(behavior)
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 150, alignment: .trailing)
          }
          .disabled(!settings.dictationEnabled)
          rowDivider
          settingRow("Cancel shortcut", detail: "Discard a recording without inserting text.") {
            Picker("Cancel shortcut", selection: $settings.cancelShortcut) {
              ForEach(DictationSettings.CancelShortcut.allCases) { shortcut in
                Text(shortcut.label).tag(shortcut)
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 150, alignment: .trailing)
          }
          .disabled(!settings.dictationEnabled)
          rowDivider
          settingRow("Insert text using", detail: insertionModeDescription) {
            Picker("Insert text using", selection: $settings.dictationInsertMode) {
              ForEach(DictationSettings.InsertMode.allCases) { mode in
                Text(mode.label).tag(mode)
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 150, alignment: .trailing)
          }
          .disabled(!settings.dictationEnabled)
          rowDivider
          settingRow("Microphone", detail: "Default follows macOS Sound settings. Changes apply to the next recording.") {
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
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 150, alignment: .trailing)
            Button {
              settings.refreshMicrophones()
            } label: {
              Image(systemName: "arrow.clockwise")
            }
            .help("Refresh microphones")
          }
          .disabled(!settings.dictationEnabled)
          rowDivider
          toggleRow("Mute system audio", detail: "Restore the previous mute state when recording ends.", isOn: $settings.muteSystemAudioWhileListening)
            .disabled(!settings.dictationEnabled)
          rowDivider
          toggleRow("Format numbers, dates, and times", detail: "For example, “ten thirty a m” becomes “10:30 AM”.", isOn: $settings.inverseTextNormalization)
            .disabled(!settings.dictationEnabled)
          rowDivider
          settingRow("NVIDIA Parakeet TDT v3", detail: "Offline dictation in 25 languages.") {
            modelRow
          }
          rowDivider
          settingRow("Unload model", detail: modelUnloadDescription) {
            Picker("Unload model", selection: $settings.modelUnloadDelay) {
              ForEach(DictationSettings.ModelUnloadDelay.allCases) { delay in
                Text(delay.label).tag(delay)
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 150, alignment: .trailing)
            .disabled(!settings.dictationEnabled || !canSetModelUnloadDelay)
          }
        }

        settingsGroup("Custom vocabulary") {
          VStack(alignment: .leading, spacing: 8) {
            rowLabel(
              "Hotwords",
              detail: "Help dictation recognize words it often gets wrong, such as “Kbdcmd” or a teammate’s name. Enter one word or phrase per line."
            )
            TextEditor(text: $settings.hotwordsText)
              .accessibilityLabel("Hotwords")
              .scrollContentBackground(.hidden)
              .padding(8)
              .frame(height: 90)
              .background(palette.insetFill, in: RoundedRectangle(cornerRadius: 8))
              .overlay {
                RoundedRectangle(cornerRadius: 8)
                  .strokeBorder(palette.separator, lineWidth: 1 / displayScale)
              }
            if let error = settings.hotwordError {
              Text(error)
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
            }
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 10)
          rowDivider
          VStack(alignment: .leading, spacing: 8) {
            HStack {
              Text("Recognition strength")
              Spacer()
              Text(recognitionStrengthLabel)
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
            }
            Slider(value: $settings.hotwordBoost, in: 0.5...8)
              .accessibilityValue(recognitionStrengthLabel)
            HStack {
              Text("Subtle")
              Spacer()
              Text("Balanced")
              Spacer()
              Text("Aggressive")
            }
            .font(.caption)
            .foregroundStyle(palette.secondaryText)
            Text("Higher strength favors your hotwords more, but can insert them when you said something else.")
              .font(.caption)
              .foregroundStyle(palette.secondaryText)
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 10)
        }
      }
      .padding(.horizontal, 15)
      .padding(.vertical, 12)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .font(.callout)
    .controlSize(.small)
    .frame(width: 600, height: 660)
    .clipped()
    .background { DesktopWindowSurface().ignoresSafeArea() }
    .onAppear {
      modelStatus.refresh()
      settings.refreshMicrophones()
      loginItem.refresh()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      loginItem.refresh()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
      shortcutRecorder.stop()
    }
    .onChange(of: settings.dictationEnabled) { _, enabled in
      if !enabled { shortcutRecorder.stop() }
    }
    .onDisappear { shortcutRecorder.stop() }
    .confirmationDialog("Delete the downloaded model?", isPresented: $showDeleteConfirmation) {
      Button("Delete Model", role: .destructive) { deleteModel() }
    } message: {
      Text("The model will need to be downloaded again before dictation can use it.")
    }
    .alert("Model operation failed", isPresented: Binding(
      get: { operationError != nil },
      set: { if !$0 { operationError = nil } }
    )) {
      Button("OK") { operationError = nil }
    } message: {
      Text(operationError ?? "")
    }
  }

  private var launchAtLoginRow: some View {
    settingRow("Launch at login", detail: loginItem.description) {
      if loginItem.legacyInstallation == .installed {
        Button("Switch to menu bar app…") { showStartupSwitchConfirmation = true }
          .fixedSize()
      } else {
        settingsSwitch("Launch at login", isOn: Binding(
          get: { loginItem.isRegistered },
          set: { loginItem.setRegistered($0) }
        ))
        .disabled(loginItem.legacyInstallation == .unrecognized && !loginItem.isRegistered)
      }
    }
    .alert("Switch to the menu bar app?", isPresented: $showStartupSwitchConfirmation) {
      Button("Cancel", role: .cancel) {}
      Button("Switch") { loginItem.switchToMenuBarApp() }
    } message: {
      Text("Kbdcmd will stop the CLI daemon, back up its launch agent, and set the menu bar app to start when you log in.")
    }
  }

  private var transcribeShortcutRow: some View {
    settingRow(
      "Transcribe shortcut",
      detail: shortcutRecorder.isRecording
        ? "Press a modifier and a key, or Fn by itself. Press Escape to cancel."
        : "Use this shortcut to record and transcribe your voice."
    ) {
      Button(shortcutRecorder.isRecording ? "Press shortcut…" : settings.transcribeShortcut.label) {
        if shortcutRecorder.isRecording {
          shortcutRecorder.stop()
        } else {
          shortcutRecorder.start { settings.transcribeShortcut = $0 }
        }
      }
      .accessibilityLabel("Transcribe shortcut")
      .accessibilityValue(shortcutRecorder.isRecording ? "Recording" : settings.transcribeShortcut.label)
      .help(shortcutRecorder.isRecording ? "Cancel recording the shortcut" : "Record a new shortcut")

      Button {
        shortcutRecorder.stop()
        settings.transcribeShortcut = .fn
      } label: {
        Image(systemName: "arrow.clockwise")
      }
      .accessibilityLabel("Reset transcribe shortcut to Fn")
      .help("Reset to Fn")
      .disabled(settings.transcribeShortcut == .fn && !shortcutRecorder.isRecording)
    }
  }

  private func settingsGroup<Content: View>(
    _ title: String, @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title)
        .fontWeight(.semibold)
        .accessibilityAddTraits(.isHeader)
        .padding(.leading, 14)
      VStack(spacing: 0, content: content)
        .background(palette.insetFill, in: RoundedRectangle(cornerRadius: 12))
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var rowDivider: some View {
    Rectangle()
      .fill(palette.separator)
      .frame(height: 1 / displayScale)
      .padding(.leading, 14)
  }

  private func settingRow<Control: View>(
    _ title: String, detail: String? = nil, @ViewBuilder control: () -> Control
  ) -> some View {
    HStack(spacing: 10) {
      rowLabel(title, detail: detail)
        .frame(maxWidth: .infinity, alignment: .leading)
      HStack(spacing: 8, content: control)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .frame(maxWidth: .infinity)
  }

  private func rowLabel(_ title: String, detail: String?) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(title)
      if let detail {
        Text(detail)
          .font(.caption)
          .foregroundStyle(palette.secondaryText)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func toggleRow(
    _ title: String, detail: String? = nil, isOn: Binding<Bool>
  ) -> some View {
    settingRow(title, detail: detail) {
      settingsSwitch(title, isOn: isOn)
    }
  }

  private func settingsSwitch(_ title: String, isOn: Binding<Bool>) -> some View {
    Toggle(title, isOn: isOn)
      .toggleStyle(.switch)
      .labelsHidden()
  }

  private var recognitionStrengthLabel: String {
    switch settings.hotwordBoost {
    case ..<2: return "Subtle"
    case ..<6: return "Balanced"
    default: return "Aggressive"
    }
  }

  private var modelAvailableOnDisk: Bool {
    guard !modelStatus.state.isDownloading else { return false }
    return FileManager.default.fileExists(atPath: ModelDownloader.modelsDirectory().path)
  }

  private var canSetModelUnloadDelay: Bool {
    switch modelStatus.state {
    case .notDownloaded, .preparingDownload, .downloading: return false
    case .notLoaded, .checkingFiles, .loading, .loaded: return true
    }
  }

  private func deleteModel() {
    Task {
      do {
        try await ModelDownloader.shared.deleteModels()
      } catch {
        operationError = error.localizedDescription
      }
    }
  }

  private var shortcutBehaviorDescription: String {
    switch settings.shortcutBehavior {
    case .auto:
      return "Hold the shortcut to record, or press it twice for hands-free recording. Press it again to finish."
    case .hold:
      return "Hold the shortcut while speaking. Release it to transcribe. A quick tap does nothing."
    case .toggle:
      return "Press the shortcut once to start recording and again to stop and transcribe."
    }
  }

  private var insertionModeDescription: String {
    switch settings.dictationInsertMode {
    case .paste: return "Paste into the original focused field and leave the transcript on the clipboard."
    case .type: return "Keep the clipboard untouched. Copy the transcript if the field doesn’t support direct insertion."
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

  private var modelRow: some View {
    let hasModelFiles = modelAvailableOnDisk
    return HStack(spacing: 8) {
      modelStatusContent(hasModelFiles: hasModelFiles)
      if hasModelFiles {
        Button("Delete files…", role: .destructive) {
          showDeleteConfirmation = true
        }
        .disabled(modelStatus.isInUse || modelStatus.state.isLoading)
        .help("Remove the downloaded model to free disk space")
      }
    }
    .lineLimit(1)
    .fixedSize(horizontal: true, vertical: false)
  }

  @ViewBuilder
  private func modelStatusContent(hasModelFiles: Bool) -> some View {
    switch modelStatus.state {
    case .notDownloaded:
      HStack {
        Text(hasModelFiles ? "Download incomplete" : "Not downloaded (~500 MB)")
          .font(.caption)
          .foregroundStyle(palette.secondaryText)
        Button("Download") { downloadModel() }
      }
    case .preparingDownload:
      modelProgress("Preparing download…")
    case .downloading(let percent):
      modelProgress(percent == 0 ? "Downloading…" : "Downloading… \(percent)%")
    case .notLoaded:
      HStack {
        Text("Unloaded")
          .font(.caption)
          .foregroundStyle(palette.secondaryText)
        Button("Load") { load() }
          .disabled(!settings.dictationEnabled)
      }
    case .checkingFiles:
      modelProgress("Checking model files…")
    case .loading:
      modelProgress("Preparing model…")
    case .loaded:
      HStack(spacing: 6) {
        Circle().fill(.green).frame(width: 8, height: 8)
        Text("Loaded")
          .font(.caption)
          .foregroundStyle(palette.secondaryText)
        Button("Unload") {
          Task { await ParakeetTranscriber.shared.unloadIfIdle() }
        }
        .disabled(modelStatus.isInUse)
        .help(modelStatus.isInUse ? "Finish transcription before unloading the model" : "Free model memory now")
      }
    }
  }

  private func modelProgress(_ message: String) -> some View {
    HStack {
      ProgressView()
      Text(message)
        .font(.caption)
        .foregroundStyle(palette.secondaryText)
    }
  }

  private func downloadModel() {
    Task {
      do {
        try await ModelDownloader.shared.download(
          precision: DictationSettings.encoderPrecision) { _, _ in }
        guard settings.dictationEnabled else { return }
        try await ParakeetTranscriber.shared.prepare(precision: DictationSettings.encoderPrecision)
        try await ParakeetTranscriber.shared.warmUp()
      } catch {
        operationError = error.localizedDescription
      }
    }
  }

  private func load() {
    Task {
      guard settings.dictationEnabled else { return }
      do {
        try await ParakeetTranscriber.shared.prepare(precision: DictationSettings.encoderPrecision)
        try await ParakeetTranscriber.shared.warmUp()
      } catch {
        operationError = error.localizedDescription
      }
    }
  }
}
