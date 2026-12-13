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

  @Published var smartSpacing = DictationSettings.smartSpacing {
    didSet { DictationSettings.smartSpacing = smartSpacing }
  }

  @Published var smartCapitalization = DictationSettings.smartCapitalization {
    didSet { DictationSettings.smartCapitalization = smartCapitalization }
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

enum ModelOperation {
  case download, load, unload, delete
}

struct SettingsView: View {
  private static let documentWidth: CGFloat = 640

  private enum ManagedModel: Equatable {
    case speech(SpeechModel)
    case meeting(MeetingOptionalModel)

    var title: String {
      switch self {
      case .speech(let model): return model.displayName
      case .meeting(let model): return model.displayName
      }
    }
  }

  private let meeting: MeetingTranscription
  private let archiveListRequest: UUID
  @Binding private var destination: WorkspaceDestination
  @Binding private var section: SettingsSection
  @ViewState private var scrollPosition: ScrollPosition
  @ViewState private var sectionOffsets: [SettingsSection: CGFloat] = [:]
  @ViewState private var scrollOffset: CGFloat = 0
  @ViewState private var archivedTranscript: ArchivedMeetingTranscript?
  @ViewState private var archiveNavigation = UUID()
  @ViewState private var visitedDestinations: Set<WorkspaceDestination> = []
  @ViewState private var hoveredDestination: WorkspaceDestination?
  @FocusState private var focusedDestination: WorkspaceDestination?
  @FocusState private var hotwordsFocused: Bool
  @Environment(\.colorScheme) private var colorScheme
  @ObservedObject private var settings = SettingsStore.shared
  @ObservedObject private var modelStatus = DictationModelStatus.shared
  @ObservedObject private var ultraStatus = DictationModelStatus.forModel(.parakeetUltra)
  @ObservedObject private var nanoStatus = DictationModelStatus.forModel(.cohereNano)
  @ObservedObject private var appleStatus = DictationModelStatus.forModel(.apple)
  @AppStorage(SpeechUse.dictation.modelKey) private var dictationModel = SpeechModel.parakeetV3
  @AppStorage(SpeechUse.liveTranscribe.modelKey) private var liveModel = SpeechModel.parakeetV3
  @AppStorage(SpeechUse.dictation.languageKey) private var dictationLanguage = ""
  @AppStorage(SpeechUse.liveTranscribe.languageKey) private var liveLanguage = ""
  @ViewState private var appleLanguages: AppleSpeechLanguages?
  @ViewState private var installingLanguage: String?
  @ViewState private var echoTestIsRunning = false
  @ObservedObject private var meetingModelStatus = MeetingModelStatus.shared
  @AppStorage(DictationSettings.encoderPrecisionKey) private var encoderPrecision = ParakeetEncoderPrecision.int8
  @AppStorage(MeetingTranscriptPreferences.neuralEchoKey) private var neuralEcho = false
  @AppStorage(MeetingTranscriptPreferences.speakerLabelsKey) private var speakerLabels = false
  @StateObject private var loginItem = LoginItemSettings()
  @StateObject private var shortcutRecorder = TranscribeShortcutRecorder()
  @ViewState private var meetingPhase: MeetingTranscription.Phase
  @ViewState private var showStartupSwitchConfirmation = false
  @ViewState private var modelToDelete: ManagedModel?
  @ViewState private var meetingUnloadDelays = Dictionary(uniqueKeysWithValues: MeetingOptionalModel.allCases.map {
    ($0, MeetingModelSettings.unloadDelay(for: $0))
  })
  @ViewState private var modelOperationError: String?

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
    _scrollPosition = ViewState(initialValue: ScrollPosition(id: section.wrappedValue, anchor: .top))
    _meetingPhase = ViewState(initialValue: meeting.phase)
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
    .onChange(of: encoderPrecision) { refreshSpeechModels() }
    .onReceive(meeting.echoTest.$phase) { echoTestIsRunning = $0 != .idle }
    .onChange(of: dictationModel) { old, _ in prepareSpeechModel(.dictation, replacing: old) }
    .onChange(of: liveModel) { old, _ in prepareSpeechModel(.liveTranscribe, replacing: old) }
    .onChange(of: section) { _, selected in
      if selected != .dictation { shortcutRecorder.stop() }
    }
    .onChange(of: archiveListRequest) {
      showArchiveList()
    }
    .onChange(of: destination, initial: true) { previous, current in
      visitedDestinations.insert(current)
      if current == .liveTranscript, meetingPhase == .idle {
        prepareSpeechModel(.liveTranscribe)
      }
      if previous == .archive && current != .archive { archiveNavigation = UUID() }
      if current == .settings {
        refreshSettingsStatus()
        updateVisibleSection()
      } else {
        hotwordsFocused = false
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
    refreshSpeechModels()
    meetingModelStatus.refresh()
    // Let the row and its popover share one inventory before Options opens.
    if installingLanguage == nil, AppleSpeechLanguages.isAvailable {
      Task { appleLanguages = await AppleSpeechLanguages.current() }
    }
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
    .overlay(alignment: .bottom) { WorkspaceDivider() }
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
    .overlay(alignment: .bottom) { WorkspaceDivider() }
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
    VStack(alignment: .leading, spacing: destination == .speechModels ? 6 : 16) {
      WorkspaceDocumentStyle.sectionHeading(Text(destination.title))
      VStack(alignment: .leading, spacing: 20) {
        switch destination {
        case .general: generalSettings
        case .shortcuts: shortcutSettings
        case .speechModels: speechModelSettings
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
          .foregroundStyle(palette.destructiveText)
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
        detail: "Type tdf for YYYY-MM-DD or tds for YYMMDD. Choose the insertion method under Dictation.",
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

  private func speechStatus(_ model: SpeechModel) -> DictationModelStatus {
    switch model {
    case .parakeetV3: return modelStatus
    case .parakeetUltra: return ultraStatus
    case .cohereNano: return nanoStatus
    case .apple: return appleStatus
    }
  }

  private func refreshSpeechModels() {
    modelStatus.refresh()
    ultraStatus.refresh()
    nanoStatus.refresh()
  }

  private var speechModelSettings: some View {
    let dictationLocked = speechStatus(dictationModel).isDictating
    let liveLocked = meetingOptionsLocked || echoTestIsRunning
    let appleOptions = AppleSpeechOptions(
      languages: appleLanguages,
      dictation: dictationModel == .apple ? .init(language: $dictationLanguage, locked: dictationLocked) : nil,
      live: liveModel == .apple ? .init(language: $liveLanguage, locked: liveLocked) : nil,
      installing: installingLanguage, install: installLanguage)
    return VStack(alignment: .leading, spacing: 12) {
      Text(speechModelHint(appleNeedsSetup: appleOptions.needsSetup))
        .font(.subheadline)
        .foregroundStyle(palette.secondaryText)
        .padding(.leading, WorkspaceDocumentStyle.cardContentInset)

      VStack(spacing: 0) {
        Grid(horizontalSpacing: 12, verticalSpacing: 0) {
          SpeechModelRow.header(dictationLocked: dictationLocked, liveLocked: liveLocked)
            .foregroundStyle(palette.secondaryText)
          ForEach(SpeechModel.allCases) { model in
            rowDivider.gridCellUnsizedAxes(.horizontal)
            SpeechModelRow(
              model: model, status: speechStatus(model), precision: encoderPrecision,
              dictation: $dictationModel, live: $liveModel,
              dictationLocked: dictationLocked, liveLocked: liveLocked,
              appleOptions: appleOptions
            ) { operation in
              runModelOperation(operation, for: .speech(model))
            }
          }
        }
        rowDivider
        modelUnloadRow("Unload idle models", selection: $settings.modelUnloadDelay)
      }
      .background(palette.insetFill, in: RoundedRectangle(cornerRadius: 12))
    }
  }

  private func speechModelHint(appleNeedsSetup: Bool) -> String {
    if meetingOptionsLocked {
      return "Live Transcribe is using \(liveModel.displayName). Stop the meeting to change its model."
    }
    if echoTestIsRunning {
      return "Finish the echo test to change the Live Transcribe model."
    }
    if speechStatus(dictationModel).isDictating {
      return "Finish dictating to change the Dictation model."
    }
    if let reason = dictationModel.unavailableReason ?? liveModel.unavailableReason {
      return "\(reason) Choose another model."
    }
    let missing = [dictationModel, liveModel].contains {
      $0 != .apple && speechStatus($0).state == .notDownloaded
    }
    if missing {
      return "Download the selected model before recording, or choose an available model."
    }
    if appleNeedsSetup {
      return "Open Options for Apple Speech Analyzer to choose or download a language."
    }
    return "Choose one model per column. Both features can use the same model."
  }

  private func installLanguage(_ identifier: String) {
    installingLanguage = identifier
    Task {
      defer { installingLanguage = nil }
      do {
        try await AppleSpeechLanguages.install(identifier)
      } catch {
        modelOperationError = error.localizedDescription
      }
      appleLanguages = await AppleSpeechLanguages.current()
    }
  }

  private func prepareSpeechModel(_ use: SpeechUse, replacing previous: SpeechModel? = nil) {
    let selection = use.selection()
    let options = use == .liveTranscribe ? meetingBenchmarkOptions : nil
    Task {
      let transcriber = ParakeetTranscriber.shared
      if let previous, previous != dictationModel && previous != liveModel {
        await transcriber.unloadIfIdle(previous)
      }
      guard use.selection() == selection, use == .liveTranscribe || settings.dictationEnabled else { return }
      // Let the user choose an Apple language before preparing it.
      if previous != nil && selection.model == .apple { return }
      do {
        try await transcriber.preload(selection, meetingOptions: options)
        if selection.model != dictationModel && selection.model != liveModel {
          await transcriber.unloadIfIdle(selection.model)
        }
      } catch {
        // A preflight on tab entry is optional. Start reports setup errors.
        if previous != nil, use.selection() == selection { modelOperationError = error.localizedDescription }
      }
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
        .settingsMenu()
      }
      .disabled(!settings.dictationEnabled)
      rowDivider
      settingRow("Cancel shortcut", detail: "Discard a recording without inserting text.") {
        Picker("Cancel shortcut", selection: $settings.cancelShortcut) {
          ForEach(DictationSettings.CancelShortcut.allCases) { shortcut in
            Text(shortcut.label).tag(shortcut)
          }
        }
        .settingsMenu()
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
        .settingsMenu()
        Button {
          settings.refreshMicrophones()
        } label: {
          Image(systemName: "arrow.clockwise")
        }
        .accessibilityLabel("Refresh microphones")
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
        .settingsMenu()
      }
      .disabled(!settings.dictationEnabled && !settings.dateSnippetsEnabled)
      rowDivider
      toggleRow("Smart spacing", detail: "Add missing spaces between dictated text and the words around it.",
        isOn: $settings.smartSpacing)
        .disabled(!settings.dictationEnabled)
      rowDivider
      toggleRow("Smart capitalization", detail: "Adjust the first letter to fit the sentence at the cursor.",
        isOn: $settings.smartCapitalization)
        .disabled(!settings.dictationEnabled)
      rowDivider
      toggleRow("Format numbers, dates, and times", detail: "For example, “ten thirty a m” becomes “10:30 AM”.", isOn: $settings.inverseTextNormalization)
        .disabled(!settings.dictationEnabled)
    }

    settingsGroup("Custom vocabulary") {
      VStack(alignment: .leading, spacing: 8) {
        rowLabel(
          "Hotwords",
          detail: dictationModel.isParakeet || liveModel.isParakeet
            ? "Parakeet uses these words in dictation or live transcripts. Enter one word or phrase per line."
            : "Select a Parakeet model under Speech models to use custom vocabulary."
        )
        TextEditor(text: $settings.hotwordsText)
          .focused($hotwordsFocused)
          .accessibilityLabel("Hotwords")
          .scrollContentBackground(.hidden)
          .padding(8)
          .frame(height: 90)
          .modifier(WorkspaceFieldStyle(focused: $hotwordsFocused))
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
          .accessibilityLabel("Recognition strength")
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
    .disabled(!dictationModel.isParakeet && !liveModel.isParakeet)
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
        Image(systemName: "arrow.counterclockwise")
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
    WorkspaceDocumentStyle.rowDivider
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
    case .paste: return "Paste into the original field and leave the transcript or date on the clipboard."
    case .type: return "Insert transcripts and dates without changing the clipboard. Some fields don’t support direct insertion."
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
      meetingModelRow(.neuralEcho)
      rowDivider
      meetingModelUnloadRow(.neuralEcho)
    }

    settingsGroup("Speaker labels") {
      toggleRow("Label speakers", isOn: $speakerLabels)
        .disabled(meetingOptionsLocked)
        .help(meetingOptionsLocked ? "Stop the transcript to change this setting" : "Applies to the next transcript")
      rowDivider
      meetingModelRow(.speakerDiarization)
      rowDivider
      meetingModelUnloadRow(.speakerDiarization)
    }

    if liveModel.isParakeet {
      settingsGroup("Processing") {
        MeetingModelPerformanceSettings(meeting: meeting, workload: .init(
          precision: encoderPrecision, options: meetingBenchmarkOptions, model: liveModel),
          speechModelsBusy: SpeechModel.allCases.contains {
            speechStatus($0).isInUse || speechStatus($0).state.isBusy
          })
          .id(liveModel)
      }
    }
  }

  private var meetingBenchmarkOptions: MeetingProcessingOptions {
    var options: MeetingProcessingOptions = []
    if neuralEcho { options.insert(.neuralEcho) }
    if speakerLabels { options.insert(.speakerLabels) }
    return options
  }

  private func meetingModelRow(_ optionalModel: MeetingOptionalModel) -> some View {
    let model = ManagedModel.meeting(optionalModel)
    let state = meetingModelStatus.state(for: optionalModel)
    let inUse = meetingModelStatus.isInUse(optionalModel)
    let hasModelFiles = meetingModelStatus.fileAvailability(for: optionalModel) != .missing
    let detail = optionalModel == .neuralEcho
      ? "Reduces echo from your speakers." : "Numbers speakers in the selected app."
    let size = ByteCountFormatter.string(fromByteCount: Int64(optionalModel.downloadSizeBytes), countStyle: .file)
    return settingRow(model.title, detail: "\(detail) \(size) download.") {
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
        .disabled(inUse)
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
      .settingsMenu()
      .disabled(!enabled)
    }
  }

  private func runModelOperation(_ operation: ModelOperation, for model: ManagedModel) {
    Task {
      let transcriber = ParakeetTranscriber.shared
      let precision = DictationSettings.encoderPrecision
      do {
        switch (model, operation) {
        case (.speech(let model), .download), (.speech(let model), .load):
          let selection = SpeechSelection(model: model, precision: precision)
          if operation == .download { try await ModelDownloader.shared.download(selection) }
          try await transcriber.prepare(selection)
          try await transcriber.warmUp(selection)
        case (.speech(let model), .unload):
          await transcriber.unloadIfIdle(model)
        case (.speech(let model), .delete):
          try await ModelDownloader.shared.deleteModels(SpeechSelection(model: model, precision: precision))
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
    HStack(spacing: 6) {
      ProgressView().controlSize(.small)
      modelStatusLabel(message)
    }
  }

  private func modelStatusLabel(_ label: String) -> some View {
    Text(label)
      .font(.caption)
      .foregroundStyle(palette.secondaryText)
  }
}

extension View {
  func settingsMenu(width: CGFloat? = 150) -> some View {
    Group {
      #if compiler(>=6.2)
      if #available(macOS 26, *) {
        buttonSizing(.flexible)
      } else {
        self
      }
      #else
      self
      #endif
    }
    .labelsHidden()
    .pickerStyle(.menu)
    .frame(width: width, alignment: .trailing)
  }

  fileprivate func workspacePageVisible(_ visible: Bool) -> some View {
    opacity(visible ? 1 : 0)
      .allowsHitTesting(visible)
      .accessibilityHidden(!visible)
      .disabled(!visible)
  }
}
