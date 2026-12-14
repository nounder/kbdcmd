import AppKit
import SwiftUI

enum WorkspaceDestination: CaseIterable, Hashable {
  case liveTranscript
  case settings
  case archive

  var title: String {
    switch self {
    case .liveTranscript: "Live Transcribe"
    case .settings: "Settings"
    case .archive: "Transcripts"
    }
  }

  var menuTitle: String { title + "…" }
}

enum SettingsSection: String, CaseIterable, Identifiable {
  case general
  case shortcuts
  case speechModels
  case dictation
  case meetingTranscript

  var id: String { rawValue }

  var title: String {
    switch self {
    case .general: "General"
    case .shortcuts: "Shortcuts"
    case .speechModels: "Speech models"
    case .dictation: "Dictation"
    case .meetingTranscript: "Live Transcription"
    }
  }
}

@MainActor
final class WorkspaceWindow: NSObject, ObservableObject, NSWindowDelegate {
  private static let minimumContentSize = NSSize(width: 740, height: 470)

  @Published var destination: WorkspaceDestination = .settings
  @Published var settingsSection: SettingsSection = .general
  @Published private(set) var archiveListRequest = UUID()

  private let meeting: MeetingTranscription
  private var window: NSWindow?
  private var keyboardMonitor: Any?

  init(meeting: MeetingTranscription) {
    self.meeting = meeting
  }

  deinit {
    if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor) }
  }

  func showLiveTranscript() {
    destination = .liveTranscript
    showWindow()
  }

  func showSettings() {
    destination = .settings
    showWindow()
  }

  func showArchive() {
    destination = .archive
    archiveListRequest = UUID()
    showWindow()
  }

  func windowWillClose(_ notification: Notification) {
    guard let closingWindow = notification.object as? NSWindow, closingWindow === window else { return }
    meeting.echoTest.cancel()
    closingWindow.contentView = nil
  }

  private func showWindow() {
    let window = window ?? makeWindow()
    let needsContent = window.contentView == nil
    if needsContent {
      let host = NSHostingView(rootView: WorkspaceContent(workspace: self, meeting: meeting))
      host.sizingOptions = []
      window.contentView = host
      // AppKit takes the resize limits from the content view when it uses Auto Layout.
      NSLayoutConstraint.activate([
        host.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumContentSize.width),
        host.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumContentSize.height),
      ])
      window.layoutIfNeeded()
    }
    NSApp.activate()
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    // AppKit automatically picks Hotwords as the first editable control.
    if needsContent && destination == .settings && window.firstResponder is NSTextView {
      window.makeFirstResponder(nil)
    }
  }

  private func makeWindow() -> NSWindow {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 880, height: 600),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    window.title = "Kbdcmd"
    DesktopWindowChrome.apply(to: window)
    window.titlebarSeparatorStyle = .none
    window.titleVisibility = .hidden
    window.collectionBehavior.insert(.moveToActiveSpace)
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.contentView = nil
    window.center()
    window.setFrameAutosaveName("Kbdcmd Workspace")
    self.window = window
    keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
      guard let self, let window, window.isKeyWindow, event.window === window,
        let action = self.command(for: event)
      else { return event }
      if !event.isARepeat { action() }
      return nil
    }
    return window
  }

  private func command(for event: NSEvent) -> (() -> Void)? {
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
    guard modifiers == .command, window?.attachedSheet == nil else { return nil }
    let key = event.charactersIgnoringModifiers?.lowercased()
    if key == "," { return { self.showSettings() } }
    guard destination == .liveTranscript else { return nil }
    switch key {
    case "s": return meeting.startOrStop
    case "c":
      if let editor = window?.firstResponder as? NSTextView, editor.isEditable { return nil }
      return meeting.copy
    case "t":
      guard meeting.phase == .idle else { return nil }
      return { self.meeting.showsTimestamps.toggle() }
    case "p": return meeting.pause
    case "r": return meeting.resume
    default: return nil
    }
  }
}

private struct WorkspaceContent: View {
  @ObservedObject var workspace: WorkspaceWindow
  let meeting: MeetingTranscription

  var body: some View {
    SettingsView(meeting: meeting, destination: $workspace.destination,
      section: $workspace.settingsSection, archiveListRequest: workspace.archiveListRequest)
  }
}
