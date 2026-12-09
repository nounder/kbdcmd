import AppKit
import SwiftUI

@MainActor
final class MeetingTranscriptWindow {
  private var panel: NSPanel?
  private var keyboardMonitor: Any?
  private var closeObserver: NSObjectProtocol?

  deinit {
    if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor) }
    if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
  }

  func show(meeting: MeetingTranscription) {
    let panel = panel ?? makePanel(meeting: meeting)
    centerOnMenuScreen(panel)
    NSApp.activate()
    panel.makeKeyAndOrderFront(nil)
    panel.orderFrontRegardless()
  }

  private func makePanel(meeting: MeetingTranscription) -> NSPanel {
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 448, height: 326),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    panel.title = "Meeting Transcript"
    DesktopWindowChrome.apply(to: panel)
    panel.isFloatingPanel = true
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    let host = MeetingTranscriptHostingView(rootView: MeetingTranscriptView(meeting: meeting))
    // Let AppKit keep the user's window size as the transcript grows.
    host.sizingOptions = []
    panel.contentView = host
    panel.contentMinSize = NSSize(width: 396, height: 220)
    let toggle = NSHostingView(rootView: MeetingTimestampToggle(meeting: meeting))
    toggle.frame.size = toggle.fittingSize
    let accessory = NSTitlebarAccessoryViewController()
    accessory.view = toggle
    accessory.layoutAttribute = .right
    panel.addTitlebarAccessoryViewController(accessory)
    closeObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: panel, queue: .main
    ) { [weak meeting] _ in
      Task { @MainActor in meeting?.echoTest.cancel() }
    }
    keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak panel, weak meeting] event in
      guard let panel, let meeting, panel.isKeyWindow, event.window === panel,
        let action = Self.command(for: event, meeting: meeting)
      else { return event }
      if !event.isARepeat { action() }
      return nil
    }
    self.panel = panel
    return panel
  }

  private static func command(for event: NSEvent, meeting: MeetingTranscription) -> (() -> Void)? {
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
    guard modifiers == .command else { return nil }
    switch event.charactersIgnoringModifiers?.lowercased() {
    case "s": return meeting.startOrStop
    case "c": return meeting.copy
    case "t": return { meeting.showsTimestamps.toggle() }
    case "p": return meeting.pause
    case "r": return meeting.resume  // Reserve Command-R here so it can't restart Kbdcmd.
    default: return nil
    }
  }

  private func centerOnMenuScreen(_ panel: NSPanel) {
    let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
      ?? panel.screen ?? NSScreen.main
    guard let frame = screen?.visibleFrame else { return }
    let width = min(panel.frame.width, frame.width)
    let height = min(panel.frame.height, frame.height)
    panel.setFrame(
      NSRect(x: frame.midX - width / 2, y: frame.midY - height / 2, width: width, height: height),
      display: true)
  }
}

private struct MeetingTimestampToggle: View {
  @ObservedObject var meeting: MeetingTranscription

  var body: some View {
    Toggle("Timestamps", isOn: $meeting.showsTimestamps)
      .toggleStyle(.switch)
      .controlSize(.small)
      .font(.caption)
      .fixedSize()
      .padding(.trailing, 10)
      .help("Show elapsed time beside each turn and include it when copying the transcript.")
  }
}

private final class MeetingTranscriptHostingView: NSHostingView<MeetingTranscriptView> {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
