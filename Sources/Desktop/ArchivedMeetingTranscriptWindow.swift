import AppKit
import Core
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ArchivedMeetingTranscriptWindow: NSObject, NSWindowDelegate {
  private static let filenameDate: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HHmmss"
    return formatter
  }()

  private var window: NSWindow?
  private var displayedEntryID: UUID?

  func show(data: Data, entry: MeetingTranscriptArchive.Entry, title: String, relativeTo parent: NSWindow?) {
    let window: NSWindow
    if let existingWindow = self.window {
      window = existingWindow
      dismissSheet(on: window)
    } else {
      window = makeWindow()
      self.window = window
      position(window, relativeTo: parent)
    }

    let host = NSHostingView(rootView: ArchivedMeetingTranscriptView(
      text: String(decoding: data, as: UTF8.self),
      onDownload: { [weak self, weak window] in
        guard let window, window.isVisible, self?.displayedEntryID == entry.id else { return }
        try await Self.exportTranscript(data, startedAt: entry.startedAt, from: window)
      },
      onClose: { [weak window] in window?.performClose(nil) }))
    host.sizingOptions = []
    displayedEntryID = entry.id
    window.title = title
    window.contentView = host
    NSApp.activate()
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
  }

  func close(ifShowing entryID: UUID) {
    guard let window, displayedEntryID == entryID else { return }
    dismissSheet(on: window)
    window.close()
  }

  private func dismissSheet(on window: NSWindow) {
    if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
  }

  private static func exportTranscript(_ data: Data, startedAt: Date, from window: NSWindow) async throws {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.plainText]
    panel.canCreateDirectories = true
    panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    panel.nameFieldStringValue = "Meeting Transcript \(filenameDate.string(from: startedAt)).txt"
    let response = await panel.beginSheetModal(for: window)
    guard response == .OK, let destination = panel.url else { return }
    try await Task.detached(priority: .userInitiated) {
      try data.write(to: destination, options: .atomic)
    }.value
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

@MainActor
private struct ArchivedMeetingTranscriptView: View {
  private enum Page: Hashable {
    case transcript, summary
  }

  private enum SummaryState {
    case idle
    case generating(UUID, String)
    case ready(MeetingSummary)
    case unavailable(String)
  }

  let text: String
  let onDownload: () async throws -> Void
  let onClose: () -> Void

  @State private var isDownloading = false
  @State private var downloadError: String?
  @State private var page: Page = .transcript
  @State private var summaryState: SummaryState = .idle
  @State private var sources: [MeetingSummarySource] = []
  @State private var transcriptJump: ArchivedTranscriptJump?
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @ScaledMetric(relativeTo: .caption) private var timestampGlyphWidth = MeetingTranscriptStyle.timestampGlyphWidth

  private var generationID: UUID? {
    if case .generating(let id, _) = summaryState { return id }
    return nil
  }

  private var showsSummaryTabs: Bool {
    if case .idle = summaryState { return false }
    return true
  }

  var body: some View {
    let palette = DesktopWindowPalette(colorScheme: colorScheme)
    let requestID = generationID
    VStack(spacing: 0) {
      if showsSummaryTabs {
        Picker("Archive view", selection: $page) {
          Text("Transcript").tag(Page.transcript)
          Text("Summary").tag(Page.summary)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .padding(.horizontal, MeetingTranscriptStyle.horizontalPadding)
        .padding(.top, 8)
      }

      ZStack {
        ArchivedTranscriptTextView(text: text, colorScheme: colorScheme, timestampGlyphWidth: timestampGlyphWidth,
          jump: transcriptJump)
          .opacity(page == .transcript ? 1 : 0)
          .allowsHitTesting(page == .transcript)
          .accessibilityHidden(page != .transcript)
        if page == .summary {
          summaryContent
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)

      HStack(spacing: 8) {
        if page == .transcript {
          Button("Copy Transcript") { copy(text) }
        } else if case .ready(let summary) = summaryState {
          Button("Copy Summary") { copy(ArchivedMeetingSummaryView.plainText(summary, sources: sources)) }
        }
        Spacer()
        summaryAction
        if page == .transcript {
          Button("Download…", action: download)
            .disabled(isDownloading)
            .accessibilityLabel("Download Transcript")
            .help("Save a plain-text copy of this transcript")
        }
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
    .alert("Couldn’t download the transcript", isPresented: Binding(
      get: { downloadError != nil }, set: { if !$0 { downloadError = nil } }
    )) {
      Button("OK") { downloadError = nil }
    } message: {
      Text(downloadError ?? "")
    }
    .task(id: requestID) {
      if let requestID {
        await generateSummary(id: requestID)
      }
    }
  }

  @ViewBuilder
  private var summaryAction: some View {
    switch summaryState {
    case .idle:
      Menu("Summarize") {
        Button("Apple Intelligence", action: startSummary)
      }
      .fixedSize()
    case .generating:
      if page == .summary {
        Button("Cancel") {
          page = .transcript
          summaryState = .idle
        }
      }
    case .ready:
      if page == .summary { Button("Summarize Again", action: startSummary) }
    case .unavailable:
      if page == .summary { Button("Try Again", action: startSummary) }
    }
  }

  @ViewBuilder
  private var summaryContent: some View {
    switch summaryState {
    case .idle:
      EmptyView()
    case .generating(_, let message):
      ProgressView(message)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    case .ready(let summary):
      ArchivedMeetingSummaryView(summary: summary, sources: sources) { source in
        transcriptJump = ArchivedTranscriptJump(range: source.range)
        page = .transcript
      }
    case .unavailable(let reason):
      ContentUnavailableView {
        Label("Summary unavailable", systemImage: "doc.text")
      } description: {
        Text(reason)
      }
    }
  }

  private func startSummary() {
    page = .summary
    if let reason = AppleMeetingSummarizer.unavailableReason {
      summaryState = .unavailable(reason)
      return
    }
    if sources.isEmpty { sources = MeetingSummarySource.parse(text) }
    summaryState = .generating(UUID(), "Preparing transcript…")
  }

  private func generateSummary(id: UUID) async {
    do {
      try Task.checkCancellation()
      let summary = try await AppleMeetingSummarizer.summarize(sources: sources) { message in
        await updateProgress(message, id: id)
      }
      if !Task.isCancelled, generationID == id { summaryState = .ready(summary) }
    } catch is CancellationError {
      if generationID == id {
        page = .transcript
        summaryState = .idle
      }
    } catch {
      if !Task.isCancelled, generationID == id { summaryState = .unavailable(error.localizedDescription) }
    }
  }

  private func updateProgress(_ message: String, id: UUID) {
    if generationID == id { summaryState = .generating(id, message) }
  }

  private func download() {
    guard !isDownloading else { return }
    isDownloading = true
    Task {
      defer { isDownloading = false }
      do {
        try await onDownload()
      } catch {
        downloadError = error.localizedDescription
      }
    }
  }

  private func copy(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
  }
}

private struct ArchivedTranscriptJump {
  let id = UUID()
  let range: NSRange
}

private struct ArchivedTranscriptTextView: NSViewRepresentable {
  let text: String
  let colorScheme: ColorScheme
  let timestampGlyphWidth: CGFloat
  let jump: ArchivedTranscriptJump?

  final class Coordinator {
    var colorScheme: ColorScheme?
    var timestampGlyphWidth: CGFloat?
    var lastJump: UUID?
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
    if !hasSameText || coordinator.colorScheme != colorScheme
      || coordinator.timestampGlyphWidth != timestampGlyphWidth
    {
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

    if let jump, coordinator.lastJump != jump.id, NSMaxRange(jump.range) <= view.string.utf16.count {
      coordinator.lastJump = jump.id
      view.setSelectedRange(jump.range)
      view.scrollRangeToVisible(NSRange(location: jump.range.location, length: 0))
      view.window?.makeFirstResponder(view)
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
