import AppKit
import SwiftUI

@MainActor
final class MeetingTranscriptWindow {
  private var panel: NSPanel?

  func show(meeting: MeetingTranscription) {
    let panel = panel ?? makePanel(meeting: meeting)
    centerOnMenuScreen(panel)
    NSApp.activate()
    panel.makeKeyAndOrderFront(nil)
    panel.orderFrontRegardless()
  }

  private func makePanel(meeting: MeetingTranscription) -> NSPanel {
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 448, height: 268),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    panel.title = "Meeting Transcript"
    panel.titlebarAppearsTransparent = true
    panel.backgroundColor = .clear
    panel.isOpaque = false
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
    self.panel = panel
    return panel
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

private final class MeetingTranscriptHostingView: NSHostingView<MeetingTranscriptView> {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
