import AppKit
import Core
import SwiftUI

@MainActor
final class ArchivedMeetingTranscriptWindow: NSObject, NSWindowDelegate {
  private var window: NSWindow?
  private var displayedEntryID: UUID?

  func show(text: String, entryID: UUID, title: String, relativeTo parent: NSWindow?) {
    let window: NSWindow
    if let existingWindow = self.window {
      window = existingWindow
    } else {
      window = makeWindow()
      self.window = window
      position(window, relativeTo: parent)
    }

    let host = NSHostingView(rootView: ArchivedMeetingTranscriptView(text: text) { [weak window] in
      window?.performClose(nil)
    })
    host.sizingOptions = []
    displayedEntryID = entryID
    window.title = title
    window.contentView = host
    NSApp.activate()
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
  }

  func close(ifShowing entryID: UUID) {
    guard displayedEntryID == entryID else { return }
    window?.close()
  }

  private func makeWindow() -> NSWindow {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 448, height: 326),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    DesktopWindowChrome.apply(to: window)
    window.contentMinSize = NSSize(width: 396, height: 220)
    window.isReleasedWhenClosed = false
    window.delegate = self
    return window
  }

  private func position(_ window: NSWindow, relativeTo parent: NSWindow?) {
    guard let parent, let visibleFrame = (parent.screen ?? NSScreen.main)?.visibleFrame else {
      window.center()
      return
    }
    let size = window.frame.size
    let x = parent.frame.midX + 24 - size.width / 2
    let y = parent.frame.midY - 24 - size.height / 2
    window.setFrameOrigin(NSPoint(
      x: max(visibleFrame.minX, min(x, visibleFrame.maxX - size.width)),
      y: max(visibleFrame.minY, min(y, visibleFrame.maxY - size.height))))
  }

  func windowWillClose(_ notification: Notification) {
    guard let closedWindow = notification.object as? NSWindow, closedWindow === window else { return }
    displayedEntryID = nil
    closedWindow.contentView = nil
  }
}

private struct ArchivedMeetingTranscriptView: View {
  let text: String
  let onClose: () -> Void

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @ScaledMetric(relativeTo: .caption) private var timestampGlyphWidth = MeetingTranscriptStyle.timestampGlyphWidth

  var body: some View {
    let palette = DesktopWindowPalette(colorScheme: colorScheme)
    VStack(spacing: 0) {
      ArchivedTranscriptTextView(text: text, colorScheme: colorScheme, timestampGlyphWidth: timestampGlyphWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      HStack(spacing: 8) {
        Button("Copy Transcript", action: copy)
        Spacer()
        Button("Close", action: onClose)
          .keyboardShortcut(.cancelAction)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
      .background(palette.insetFill)
      .overlay(alignment: .top) {
        Rectangle()
          .fill(palette.separator)
          .frame(height: 1 / displayScale)
      }
    }
    .font(.callout)
    .controlSize(.small)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background { DesktopWindowSurface().ignoresSafeArea() }
  }

  private func copy() {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}

private struct ArchivedTranscriptTextView: NSViewRepresentable {
  let text: String
  let colorScheme: ColorScheme
  let timestampGlyphWidth: CGFloat

  final class Coordinator {
    var colorScheme: ColorScheme?
    var timestampGlyphWidth: CGFloat?
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSTextView.scrollableTextView()
    scroll.drawsBackground = false
    scroll.hasHorizontalScroller = false
    scroll.autohidesScrollers = true
    if let view = scroll.documentView as? NSTextView {
      view.drawsBackground = false
      view.isEditable = false
      view.isSelectable = true
      view.isRichText = false
      view.textContainerInset = NSSize(
        width: MeetingTranscriptStyle.horizontalPadding, height: MeetingTranscriptStyle.verticalPadding)
      view.textContainer?.lineFragmentPadding = 0
      view.setAccessibilityLabel("Transcript")
    }
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    guard let view = scroll.documentView as? NSTextView else { return }
    let hasSameText = view.string == text
    let coordinator = context.coordinator
    guard !hasSameText || coordinator.colorScheme != colorScheme
      || coordinator.timestampGlyphWidth != timestampGlyphWidth
    else { return }

    coordinator.colorScheme = colorScheme
    coordinator.timestampGlyphWidth = timestampGlyphWidth
    let selectedRanges = view.selectedRanges
    let scrollOrigin = scroll.contentView.bounds.origin
    view.textStorage?.setAttributedString(ArchivedTranscriptFormatting.styledText(
      text, colorScheme: colorScheme, timestampGlyphWidth: timestampGlyphWidth))
    if hasSameText {
      view.selectedRanges = selectedRanges
      scroll.contentView.scroll(to: scrollOrigin)
      scroll.reflectScrolledClipView(scroll.contentView)
    }
  }
}

private enum ArchivedTranscriptFormatting {
  private static let turnPattern = try? NSRegularExpression(
    pattern: #"(?:(?<=\n\n)|\A)((?:[0-9]{1,12}:)?[0-5][0-9]:[0-5][0-9]) (You:|Speaker(?: [0-9]+)?:) [^\v]+(?=\n\n|\n?\z)"#)

  static func styledText(_ text: String, colorScheme: ColorScheme, timestampGlyphWidth: CGFloat) -> NSAttributedString {
    let bodyFont = NSFont.preferredFont(forTextStyle: .callout, options: [:])
    let styled = NSMutableAttributedString(string: text, attributes: [.font: bodyFont, .foregroundColor: NSColor.labelColor])
    let turns = turnPattern?.matches(in: text, range: NSRange(location: 0, length: styled.length)) ?? []
    guard let longestTimestamp = turns.map({ $0.range(at: 1).length }).max() else { return styled }

    let document = text as NSString
    let speakerIndent = MeetingTranscriptStyle.timestampWidth(for: longestTimestamp, glyphWidth: timestampGlyphWidth)
      + MeetingTranscriptStyle.timestampSpacing
    let speechLayout = NSMutableParagraphStyle()
    speechLayout.headIndent = speakerIndent
    let gapLayout = NSMutableParagraphStyle()
    gapLayout.minimumLineHeight = MeetingTranscriptStyle.rowSpacing
    gapLayout.maximumLineHeight = MeetingTranscriptStyle.rowSpacing

    let captionFont = NSFont.preferredFont(forTextStyle: .caption1, options: [:])
    let timestampFont = NSFont.monospacedDigitSystemFont(ofSize: captionFont.pointSize, weight: .regular)
    let speakerFont = NSFont.boldSystemFont(ofSize: bodyFont.pointSize)
    let timestampColor = NSColor(DesktopWindowPalette(colorScheme: colorScheme).secondaryText)
    let speakerColor = NSColor(MeetingAudioSource.call.tint(in: colorScheme))
    let microphoneColor = NSColor(MeetingAudioSource.microphone.tint(in: colorScheme))
    let spaceWidth = (" " as NSString).size(withAttributes: [.font: bodyFont]).width

    for turn in turns {
      let timestamp = turn.range(at: 1)
      let speaker = turn.range(at: 2)
      let paragraph = document.paragraphRange(for: timestamp)
      styled.addAttribute(.paragraphStyle, value: speechLayout, range: paragraph)
      styled.addAttributes([.font: timestampFont, .foregroundColor: timestampColor], range: timestamp)
      let labelColor = document.substring(with: speaker) == "You:" ? microphoneColor : speakerColor
      styled.addAttributes([.font: speakerFont, .foregroundColor: labelColor], range: speaker)

      // Widen the existing space to align the speaker with the wrapped lines.
      let timestampWidth = (document.substring(with: timestamp) as NSString)
        .size(withAttributes: [.font: timestampFont]).width
      let separator = NSRange(location: NSMaxRange(timestamp), length: 1)
      styled.addAttribute(.kern, value: max(0, speakerIndent - timestampWidth - spaceWidth), range: separator)

      let next = NSMaxRange(paragraph)
      if next < document.length, document.character(at: next) == 10 {
        // The small font keeps font leading out of the blank paragraph's fixed height.
        styled.addAttributes([.paragraphStyle: gapLayout, .font: NSFont.systemFont(ofSize: 1)],
          range: NSRange(location: next, length: 1))
      }
    }
    return styled
  }
}
