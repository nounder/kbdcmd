import AppKit
import Core
import ServiceManagement
import SwiftUI

extension ModelLifecycleState {
  var displayLabel: String {
    switch self {
    case .notDownloaded: return "Not downloaded"
    case .preparingDownload: return "Preparing download"
    case .downloading(0): return "Downloading"
    case .downloading(let percent): return "Downloading \(percent)%"
    case .verifyingDownload: return "Verifying download"
    case .notLoaded: return "Unloaded"
    case .checkingFiles: return "Checking model files"
    case .loading: return "Preparing model"
    case .loaded: return "Loaded"
    case .deleting: return "Deleting files"
    }
  }
}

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
      guard (try? await Task.sleep(for: .milliseconds(200))) != nil else { return }
      try? await ParakeetTranscriber.shared.setHotwords(phrases, boost: boost)
    }
  }
}

struct SettingsView: View {
  private static let documentWidth: CGFloat = 640

  private enum ManagedModel: Equatable {
    case dictation
    case meeting(MeetingOptionalModel)

    var title: String {
      switch self {
      case .dictation: return "NVIDIA Parakeet TDT v3"
      case .meeting(let model): return model.displayName
      }
    }

    var detail: String {
      switch self {
      case .dictation: return "Offline dictation in 25 languages."
      case .meeting(.neuralEcho): return "Reduces playback echo picked up by the microphone."
      case .meeting(.speakerDiarization): return "Numbers voices heard through the selected app."
      }
    }

    func downloadSizeBytes(precision: ParakeetEncoderPrecision) -> Int {
      switch self {
      case .dictation: return ModelDownloader.downloadSizeBytes(precision: precision)
      case .meeting(let model): return model.downloadSizeBytes
      }
    }
  }

  private enum ModelOperation {
    case download, load, unload, delete
  }

  private let meeting: MeetingTranscription
  private let archiveListRequest: UUID
  @Binding private var destination: WorkspaceDestination
  @Binding private var section: SettingsSection
  @State private var scrollPosition: ScrollPosition
  @State private var sectionOffsets: [SettingsSection: CGFloat] = [:]
  @State private var scrollOffset: CGFloat = 0
  @State private var archivedTranscript: ArchivedMeetingTranscript?
  @State private var archiveNavigation = UUID()
  @State private var visitedDestinations: Set<WorkspaceDestination> = []
  @State private var hoveredDestination: WorkspaceDestination?
  @FocusState private var focusedDestination: WorkspaceDestination?
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @ObservedObject private var settings = SettingsStore.shared
  @ObservedObject private var modelStatus = DictationModelStatus.shared
  @ObservedObject private var meetingModelStatus = MeetingModelStatus.shared
  @AppStorage(DictationSettings.encoderPrecisionKey) private var encoderPrecision = ParakeetEncoderPrecision.int8
  @AppStorage(MeetingTranscriptPreferences.neuralEchoKey) private var neuralEcho = false
  @AppStorage(MeetingTranscriptPreferences.speakerLabelsKey) private var speakerLabels = false
  @StateObject private var loginItem = LoginItemSettings()
  @StateObject private var shortcutRecorder = TranscribeShortcutRecorder()
  @State private var meetingPhase: MeetingTranscription.Phase
  @State private var showStartupSwitchConfirmation = false
  @State private var modelToDelete: ManagedModel?
  @State private var meetingUnloadDelays = Dictionary(uniqueKeysWithValues: MeetingOptionalModel.allCases.map {
    ($0, MeetingModelSettings.unloadDelay(for: $0))
  })
  @State private var modelOperationError: String?

  private var palette: DesktopWindowPalette { DesktopWindowPalette(colorScheme: colorScheme) }
  private var meetingOptionsLocked: Bool { meetingPhase != .idle }
  private var documentTopPadding: CGFloat { meetingOptionsLocked ? 0 : 6 }

  init(
    meeting: MeetingTranscription,
    destination: Binding<WorkspaceDestination>,
    section: Binding<SettingsSection>,
    archiveListRequest: UUID
  ) {
    self.meeting = meeting
    self.archiveListRequest = archiveListRequest
    _destination = destination
    _section = section
    _scrollPosition = State(initialValue: ScrollPosition(id: section.wrappedValue, anchor: .top))
    _meetingPhase = State(initialValue: meeting.phase)
  }

  var body: some View {
    VStack(spacing: 0) {
      windowNavigation
      if meetingOptionsLocked {
        captureStrip
      }
      detail
    }
    .font(.body)
    .controlSize(.regular)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .ignoresSafeArea(.container, edges: .top)
    .background { DesktopWindowSurface().ignoresSafeArea() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      if destination == .settings { refreshSettingsStatus() }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
      shortcutRecorder.stop()
    }
    .onReceive(meeting.$phase.removeDuplicates()) { phase in
      meetingPhase = phase
    }
    .onChange(of: settings.dictationEnabled) { _, enabled in
      if !enabled { shortcutRecorder.stop() }
    }
    .onChange(of: encoderPrecision) { modelStatus.refresh() }
    .onChange(of: section) { _, selected in
      if selected != .dictation { shortcutRecorder.stop() }
    }
    .onChange(of: archiveListRequest) {
      showArchiveList()
    }
    .onChange(of: destination, initial: true) { previous, current in
      visitedDestinations.insert(current)
      if previous == .archive && current != .archive { archiveNavigation = UUID() }
      if current == .settings {
        refreshSettingsStatus()
        updateVisibleSection()
      } else {
        shortcutRecorder.stop()
      }
    }
    .onDisappear {
      archiveNavigation = UUID()
      shortcutRecorder.stop()
    }
    .alert("Model operation failed", isPresented: Binding(
      get: { modelOperationError != nil },
      set: { if !$0 { modelOperationError = nil } }
    )) {
      Button("OK") { modelOperationError = nil }
    } message: {
      Text(modelOperationError ?? "")
    }
  }

  private func refreshSettingsStatus() {
    loginItem.refresh()
    modelStatus.refresh()
    meetingModelStatus.refresh()
  }

  private var windowNavigation: some View {
    HStack(spacing: 8) {
      ForEach(WorkspaceDestination.allCases, id: \.self) { destination in
        navigationButton(destination)
      }
    }
    .frame(maxWidth: .infinity)
    .frame(height: 30)
    .background(palette.insetFill)
    .overlay(alignment: .bottom) {
      Rectangle()
        .fill(palette.separator)
        .frame(height: 1 / displayScale)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    .onMoveCommand(perform: moveNavigationFocus)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Kbdcmd navigation")
  }

  private func navigationButton(_ target: WorkspaceDestination) -> some View {
    let isSelected = destination == target
    return Button {
      select(target)
    } label: {
      Text(target.title)
        .font(.body.weight(.medium))
        .foregroundStyle(isSelected ? Color.primary : palette.secondaryText)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background(
          hoveredDestination == target ? Color.primary.opacity(0.06) : Color.clear,
          in: RoundedRectangle(cornerRadius: 5))
        .overlay(alignment: .bottom) {
          if isSelected {
            Capsule()
              .fill(Color.accentColor)
              .frame(height: 2)
              .padding(.horizontal, 4)
              .allowsHitTesting(false)
              .accessibilityHidden(true)
          }
        }
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .focused($focusedDestination, equals: target)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .onHover { inside in
      if inside {
        hoveredDestination = target
      } else if hoveredDestination == target {
        hoveredDestination = nil
      }
    }
  }

  private func moveNavigationFocus(_ direction: MoveCommandDirection) {
    let destinations = WorkspaceDestination.allCases
    guard let focusedDestination, let index = destinations.firstIndex(of: focusedDestination) else { return }
    let nextIndex: Int
    switch direction {
    case .left: nextIndex = index - 1
    case .right: nextIndex = index + 1
    default: return
    }
    guard destinations.indices.contains(nextIndex) else { return }
    let destination = destinations[nextIndex]
    self.focusedDestination = destination
    select(destination)
  }

  private func select(_ target: WorkspaceDestination) {
    if target == .archive && destination == .archive { showArchiveList() }
    destination = target
  }

  private func hasVisited(_ target: WorkspaceDestination) -> Bool {
    destination == target || visitedDestinations.contains(target)
  }

  private var captureStrip: some View {
    MeetingCaptureControls(
      meeting: meeting,
      showLive: destination == .liveTranscript ? nil : { select(.liveTranscript) }
    )
    .overlay(alignment: .bottom) {
      Rectangle()
        .fill(palette.separator)
        .frame(height: 1 / displayScale)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
  }

  private var detail: some View {
    ZStack {
      if hasVisited(.settings) {
        settingsPage
          .padding(.top, documentTopPadding)
          .workspacePageVisible(destination == .settings)
      }
      if hasVisited(.archive) {
        archivePage
          .workspacePageVisible(destination == .archive)
      }
      if hasVisited(.liveTranscript) {
        MeetingTranscriptView(meeting: meeting)
          .workspacePageVisible(destination == .liveTranscript)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var settingsPage: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        ForEach(SettingsSection.allCases) { target in
          settingsSection(for: target)
            .padding(.top, 10)
            .onGeometryChange(for: CGFloat.self) { geometry in
              geometry.frame(in: .named("settingsDocument")).minY
            } action: { offset in
              sectionOffsets[target] = offset
              updateVisibleSection()
            }
            .id(target)
        }
      }
      .scrollTargetLayout()
      .coordinateSpace(name: "settingsDocument")
      .frame(maxWidth: Self.documentWidth)
      .padding(.horizontal, MeetingTranscriptStyle.horizontalPadding)
      .padding(.bottom, 20)
      .frame(maxWidth: .infinity)
    }
    .clipped()
    .scrollPosition($scrollPosition, anchor: .top)
    .onScrollGeometryChange(for: CGFloat.self) { geometry in
      geometry.contentOffset.y + geometry.contentInsets.top
    } action: { _, offset in
      scrollOffset = offset
      updateVisibleSection()
    }
    .onAppear {
      settings.refreshMicrophones()
    }
  }

  private var archivePage: some View {
    ZStack {
      archiveList
        .padding(.top, documentTopPadding)
        .workspacePageVisible(archivedTranscript == nil)
      if let archivedTranscript {
        ArchivedMeetingTranscriptView(
          transcript: archivedTranscript, isVisible: destination == .archive
        ) {
          showArchiveList()
        }
        .id(archivedTranscript.id)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var archiveList: some View {
    let navigation = archiveNavigation
    return ScrollView {
      MeetingTranscriptArchiveList(meeting: meeting) { transcript in
        guard destination == .archive, archiveNavigation == navigation else { return }
        archivedTranscript = transcript
      } onDelete: { id in
        if archivedTranscript?.entry.id == id { archivedTranscript = nil }
      }
      .frame(maxWidth: Self.documentWidth, alignment: .leading)
      .padding(.horizontal, MeetingTranscriptStyle.horizontalPadding)
      .padding(.vertical, 10)
      .frame(maxWidth: .infinity)
    }
  }

  private func showArchiveList() {
    archiveNavigation = UUID()
    archivedTranscript = nil
  }

  private func updateVisibleSection() {
    guard destination == .settings else { return }
    guard let visible = SettingsSection.allCases.last(where: { destination in
      guard let offset = sectionOffsets[destination] else { return false }
      return offset <= scrollOffset + 1
    }), visible != section else { return }
    section = visible
  }

  private func settingsSection(for destination: SettingsSection) -> some View {
    VStack(alignment: .leading, spacing: 16) {
      WorkspaceDocumentStyle.sectionHeading(Text(destination.title))
      VStack(alignment: .leading, spacing: 20) {
        switch destination {
        case .general: generalSettings
        case .shortcuts: shortcutSettings
        case .dictation: dictationSettings
        case .meetingTranscript: meetingTranscriptSettings
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var generalSettings: some View {
    settingsGroup("Startup") {
      launchAtLoginRow
      if let error = loginItem.errorMessage {
        Text(error)
          .font(.caption)
          .foregroundStyle(.red)
          .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
          .padding(.bottom, 8)
      }
    }
  }

  @ViewBuilder
  private var shortcutSettings: some View {
    settingsGroup("Keyboard") {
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
  }

  @ViewBuilder
  private var dictationSettings: some View {
    settingsGroup("Recording") {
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
    }

    settingsGroup("Text insertion") {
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
      toggleRow("Format numbers, dates, and times", detail: "For example, “ten thirty a m” becomes “10:30 AM”.", isOn: $settings.inverseTextNormalization)
        .disabled(!settings.dictationEnabled)
    }

    settingsGroup("Speech model") {
      modelRow(.dictation)
      rowDivider
      modelUnloadRow(
        "Unload model", selection: $settings.modelUnloadDelay,
        enabled: settings.dictationEnabled && canSetModelUnloadDelay)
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
      .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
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
      .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
      .padding(.vertical, 10)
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
      WorkspaceDocumentStyle.groupHeading(Text(title))
      VStack(spacing: 0, content: content)
        .background(palette.insetFill, in: RoundedRectangle(cornerRadius: 12))
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var rowDivider: some View {
    Rectangle()
      .fill(palette.separator)
      .frame(height: 1 / displayScale)
      .padding(.leading, WorkspaceDocumentStyle.cardContentInset)
  }

  private func settingRow<Control: View>(
    _ title: String, detail: String? = nil, @ViewBuilder control: () -> Control
  ) -> some View {
    HStack(spacing: 10) {
      rowLabel(title, detail: detail)
        .frame(maxWidth: .infinity, alignment: .leading)
      HStack(spacing: 8, content: control)
    }
    .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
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

  private var canSetModelUnloadDelay: Bool {
    let state = modelStatus.state
    return state != .notDownloaded && !state.isDownloading && state != .deleting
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

  @ViewBuilder
  private var meetingTranscriptSettings: some View {
    settingsGroup("Echo cleanup") {
      toggleRow("Neural echo on untested setups",
        detail: "Test echo setup saves the preferred filter for a calibrated microphone and speaker.", isOn: $neuralEcho)
        .disabled(meetingOptionsLocked)
        .help(meetingOptionsLocked
          ? "Stop the transcript to change this setting"
          : "Applies to the next transcript that includes the microphone")
      rowDivider
      modelRow(.meeting(.neuralEcho))
      rowDivider
      meetingModelUnloadRow(.neuralEcho)
    }

    settingsGroup("Speaker labels") {
      toggleRow("Label speakers", isOn: $speakerLabels)
        .disabled(meetingOptionsLocked)
        .help(meetingOptionsLocked ? "Stop the transcript to change this setting" : "Applies to the next transcript")
      rowDivider
      modelRow(.meeting(.speakerDiarization))
      rowDivider
      meetingModelUnloadRow(.speakerDiarization)
    }

    settingsGroup("Processing") {
      MeetingModelPerformanceSettings(meeting: meeting, workload: .init(
        precision: encoderPrecision, options: meetingBenchmarkOptions))
    }
  }

  private var meetingBenchmarkOptions: MeetingProcessingOptions {
    var options: MeetingProcessingOptions = []
    if neuralEcho { options.insert(.neuralEcho) }
    if speakerLabels { options.insert(.speakerLabels) }
    return options
  }

  private func modelRow(_ model: ManagedModel) -> some View {
    let state: ModelLifecycleState
    let inUse: Bool
    let files: ModelFileAvailability
    switch model {
    case .dictation:
      state = modelStatus.state
      inUse = modelStatus.isInUse
      files = modelStatus.fileAvailability(for: encoderPrecision)
    case .meeting(let optionalModel):
      state = meetingModelStatus.state(for: optionalModel)
      inUse = meetingModelStatus.isInUse(optionalModel)
      files = meetingModelStatus.fileAvailability(for: optionalModel)
    }
    let hasModelFiles = files != .missing
    let downloadBytes = model.downloadSizeBytes(precision: encoderPrecision)
    let size = ByteCountFormatter.string(fromByteCount: Int64(downloadBytes), countStyle: .file)
    return VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 10) {
        Text(model.title)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        HStack(spacing: 8) {
          modelStatusControls(model, state: state, inUse: inUse, hasModelFiles: hasModelFiles)
          if hasModelFiles || state == .loaded {
            Button("Delete files…", role: .destructive) { modelToDelete = model }
              .disabled(state.isBusy || inUse)
              .accessibilityLabel("Delete \(model.title) files")
              .help("Remove the downloaded files to free disk space")
          }
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
      }
      modelStatusLabel("\(model.detail) \(size) download.")
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
    .padding(.vertical, 8)
    .confirmationDialog("Delete \(model.title)?", isPresented: Binding(
      get: { modelToDelete == model },
      set: { if !$0 && modelToDelete == model { modelToDelete = nil } }
    )) {
      Button("Delete Model", role: .destructive) {
        runModelOperation(.delete, for: model)
      }
    } message: {
      Text("The model will need to be downloaded again before it can be used.")
    }
  }

  @ViewBuilder
  private func modelStatusControls(
    _ model: ManagedModel, state: ModelLifecycleState, inUse: Bool, hasModelFiles: Bool
  ) -> some View {
    switch state {
    case .notDownloaded:
      modelStatusLabel(hasModelFiles ? "Download incomplete" : state.displayLabel)
      Button("Download") { runModelOperation(.download, for: model) }
        .disabled(inUse)
        .accessibilityLabel("Download \(model.title)")
    case .notLoaded:
      modelStatusLabel(state.displayLabel)
      Button("Load") { runModelOperation(.load, for: model) }
        .disabled(inUse || (model == .dictation && !settings.dictationEnabled))
        .accessibilityLabel("Load \(model.title)")
    case .loaded:
      HStack(spacing: 6) {
        Circle().fill(.green).frame(width: 8, height: 8)
          .accessibilityHidden(true)
        modelStatusLabel(inUse ? "Loaded · In use" : state.displayLabel)
      }
      Button("Unload") { runModelOperation(.unload, for: model) }
        .disabled(inUse)
        .accessibilityLabel("Unload \(model.title)")
        .help(inUse ? "Finish transcription before unloading this model" : "Free model memory now")
    case .preparingDownload, .downloading, .verifyingDownload, .checkingFiles, .loading, .deleting:
      modelProgress(state.displayLabel)
    }
  }

  private func meetingModelUnloadRow(_ model: MeetingOptionalModel) -> some View {
    modelUnloadRow("Unload \(model.displayName)", selection: Binding(
      get: { meetingUnloadDelays[model] ?? MeetingModelSettings.unloadDelay(for: model) },
      set: { delay in
        meetingUnloadDelays[model] = delay
        MeetingModelSettings.setUnloadDelay(delay, for: model)
        Task { await ParakeetTranscriber.shared.updateMeetingModelUnloadDelay(model) }
      }
    ))
  }

  private func modelUnloadRow(
    _ title: String, selection: Binding<DictationSettings.ModelUnloadDelay>, enabled: Bool = true
  ) -> some View {
    let detail: String
    switch selection.wrappedValue {
    case .never: detail = "Keep the model in memory for the next recording."
    case .immediately: detail = "Free model memory as soon as it’s idle."
    default: detail = "Free model memory after this much idle time. The files stay on disk."
    }
    return settingRow(title, detail: detail) {
      Picker(title, selection: selection) {
        ForEach(DictationSettings.ModelUnloadDelay.allCases) { delay in
          Text(delay.label).tag(delay)
        }
      }
      .labelsHidden()
      .pickerStyle(.menu)
      .frame(width: 150, alignment: .trailing)
      .disabled(!enabled)
    }
  }

  private func runModelOperation(_ operation: ModelOperation, for model: ManagedModel) {
    Task {
      let transcriber = ParakeetTranscriber.shared
      let precision = DictationSettings.encoderPrecision
      do {
        switch (model, operation) {
        case (.dictation, .download):
          try await ModelDownloader.shared.download(precision: precision)
          fallthrough
        case (.dictation, .load):
          guard settings.dictationEnabled else { return }
          try await transcriber.prepare(precision: precision)
          try await transcriber.warmUp()
        case (.dictation, .unload):
          await transcriber.unloadIfIdle()
        case (.dictation, .delete):
          try await ModelDownloader.shared.deleteModels()
        case (.meeting(let optionalModel), .download):
          let enabled = optionalModel == .neuralEcho ? neuralEcho : speakerLabels
          if enabled {
            try await transcriber.loadMeetingModel(optionalModel)
          } else {
            try await transcriber.downloadMeetingModel(optionalModel)
          }
        case (.meeting(let optionalModel), .load):
          try await transcriber.loadMeetingModel(optionalModel)
        case (.meeting(let optionalModel), .unload):
          await transcriber.unloadMeetingModel(optionalModel)
        case (.meeting(let optionalModel), .delete):
          try await transcriber.deleteMeetingModel(optionalModel)
        }
      } catch {
        modelOperationError = "\(model.title)\n\(error.localizedDescription)"
      }
    }
  }

  private func modelProgress(_ message: String) -> some View {
    HStack {
      ProgressView()
      modelStatusLabel(message)
    }
  }

  private func modelStatusLabel(_ label: String) -> some View {
    Text(label)
      .font(.caption)
      .foregroundStyle(palette.secondaryText)
  }
}

private extension View {
  func workspacePageVisible(_ visible: Bool) -> some View {
    opacity(visible ? 1 : 0)
      .allowsHitTesting(visible)
      .accessibilityHidden(!visible)
      .disabled(!visible)
  }
}
