import AppKit
import Core
import SwiftUI
import UniformTypeIdentifiers

struct ArchivedMeetingTranscript: Identifiable {
  let id = UUID()
  let entry: MeetingTranscriptArchive.Entry
  let data: Data
  let text: String

  init(entry: MeetingTranscriptArchive.Entry, data: Data) {
    self.entry = entry
    self.data = data
    text = String(decoding: data, as: UTF8.self)
  }
}

@MainActor
struct ArchivedMeetingTranscriptView: View {
  private static let filenameDate: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HHmmss"
    return formatter
  }()

  private enum Page: Int {
    case transcript, summary
  }

  private enum SummaryState {
    case idle
    case generating(UUID, String)
    case ready(MeetingSummaryResult)
    case declined
    case unavailable(String)
  }

  let transcript: ArchivedMeetingTranscript
  var isVisible = true
  let onBack: () -> Void

  @State private var isExporting = false
  @State private var downloadError: String?
  @State private var page: Page = .transcript
  @State private var summaryState: SummaryState = .idle
  @State private var sources: [MeetingSummarySource] = []
  @State private var transcriptJump: ArchivedTranscriptJump?
  @State private var isBackHovered = false
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @ScaledMetric(relativeTo: .body) private var toolbarHeight = MeetingTranscriptStyle.toolbarContentHeight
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
    let requestID = isVisible ? generationID : nil
    let unavailableReason = AppleMeetingSummarizer.unavailableReason
    VStack(spacing: 0) {
      header(palette: palette, unavailableReason: unavailableReason)

      ZStack {
        ArchivedTranscriptTextView(text: transcript.text, colorScheme: colorScheme,
          timestampGlyphWidth: timestampGlyphWidth, jump: transcriptJump)
          .opacity(page == .transcript ? 1 : 0)
          .allowsHitTesting(page == .transcript)
          .accessibilityHidden(page != .transcript)
          .disabled(page != .transcript)
        if showsSummaryTabs {
          summaryContent
            .opacity(page == .summary ? 1 : 0)
            .allowsHitTesting(page == .summary)
            .accessibilityHidden(page != .summary)
            .disabled(page != .summary)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .fileExporter(isPresented: $isExporting, document: ArchiveTranscriptExport(data: transcript.data),
      contentType: .plainText,
      defaultFilename: "Meeting Transcript \(Self.filenameDate.string(from: transcript.entry.startedAt)).txt"
    ) { result in
      if case .failure(let error) = result { downloadError = error.localizedDescription }
    }
    .fileDialogDefaultDirectory(FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first)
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
    .onChange(of: isVisible) { _, visible in
      if !visible, generationID != nil { cancelSummary() }
    }
    .onDisappear {
      if generationID != nil { cancelSummary() }
    }
  }

  private func header(palette: DesktopWindowPalette, unavailableReason: String?) -> some View {
    archiveToolbar(palette: palette, unavailableReason: unavailableReason)
      .padding(.horizontal, MeetingTranscriptStyle.horizontalPadding)
      .padding(.vertical, MeetingTranscriptStyle.recordingStripVerticalPadding)
      .overlay(alignment: .bottom) {
        Rectangle()
          .fill(palette.separator)
          .frame(height: 1 / displayScale)
          .accessibilityHidden(true)
      }
  }

  private func archiveToolbar(palette: DesktopWindowPalette, unavailableReason: String?) -> some View {
    GeometryReader { geometry in
      // The trailing side must fit both transcript actions and progress when the transcript is visible.
      let compact = showsSummaryTabs && geometry.size.width < 980
      let spacing: CGFloat = compact ? 6 : 12
      let segmentWidth: CGFloat = compact ? 72 : 88
      let sideWidth = max(0, geometry.size.width / 2 - segmentWidth - spacing)
      HStack(spacing: spacing) {
        HStack(spacing: 8) {
          backButton
            .fixedSize(horizontal: true, vertical: false)
          archiveIdentity(palette: palette)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(width: showsSummaryTabs ? sideWidth : nil, alignment: .leading)
        if showsSummaryTabs {
          PagePicker(selection: $page, segmentWidth: segmentWidth)
            .frame(width: 2 * segmentWidth)
        }
        headerActions(unavailableReason: unavailableReason, compact: compact)
          .frame(width: showsSummaryTabs ? sideWidth : nil, alignment: .trailing)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(height: toolbarHeight)
  }

  private func archiveIdentity(palette: DesktopWindowPalette) -> some View {
    let entry = transcript.entry
    let description = "\(entry.applicationName) · \(entry.archiveDetails)"
    return ViewThatFits(in: .horizontal) {
      archiveTitle(details: entry.archiveDetails, palette: palette)
        .fixedSize(horizontal: true, vertical: false)
      archiveTitle(details: entry.displayDate, palette: palette)
        .fixedSize(horizontal: true, vertical: false)
      archiveTitle(details: entry.startedAt.formatted(date: .numeric, time: .shortened), palette: palette)
    }
    .help(description)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(description)
    .accessibilityAddTraits(.isHeader)
  }

  private func archiveTitle(details: String, palette: DesktopWindowPalette) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(transcript.entry.applicationName)
        .fontWeight(.semibold)
        .lineLimit(1)
      Text(details)
        .font(.caption)
        .foregroundStyle(palette.secondaryText)
        .lineLimit(1)
        .layoutPriority(1)
    }
  }

  private var backButton: some View {
    Button {
      if generationID != nil { cancelSummary() }
      onBack()
    } label: {
      Label("Back", systemImage: "chevron.left")
        .foregroundStyle(isBackHovered ? Color.primary : Color.secondary)
        .frame(height: toolbarHeight)
        .background {
          RoundedRectangle(cornerRadius: 6)
            .fill(isBackHovered ? Color.primary.opacity(0.06) : Color.clear)
            .padding(.horizontal, -4)
        }
        .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .onHover { isBackHovered = $0 }
    .keyboardShortcut(.cancelAction)
    .accessibilityLabel("Back to \(WorkspaceDestination.archive.title)")
    .help("Back to \(WorkspaceDestination.archive.title)")
  }

  private func headerActions(unavailableReason: String?, compact: Bool) -> some View {
    HStack(spacing: compact ? 6 : 8) {
      if page == .transcript {
        Button(compact ? "Copy" : "Copy Transcript") { copy(transcript.text) }
          .fixedSize(horizontal: true, vertical: false)
          .accessibilityLabel("Copy Transcript")
          .help("Copy Transcript")
        Button("Download") { isExporting = true }
          .fixedSize(horizontal: true, vertical: false)
          .disabled(isExporting)
          .accessibilityLabel("Download Transcript")
          .help("Save a plain-text copy of this transcript")
      } else if case .ready(let summary) = summaryState {
        Button(compact ? "Copy" : "Copy Summary") {
          copy(ArchivedMeetingSummaryView.plainText(summary, sources: sources))
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Copy Summary")
        .help("Copy Summary")
      }
      if case .generating(_, let message) = summaryState {
        summaryProgress(message, compact: compact)
      } else {
        summaryAction(unavailableReason: unavailableReason)
          .fixedSize(horizontal: true, vertical: false)
      }
    }
  }

  private func summaryProgress(_ message: String, compact: Bool) -> some View {
    HStack(spacing: compact ? 6 : 8) {
      ViewThatFits(in: .horizontal) {
        summaryProgressLabel(Text(message), compact: compact)
        summaryProgressLabel(Text("Summarizing…"), compact: compact)
        ProgressView().controlSize(.small)
      }
      .accessibilityElement(children: .combine)
      .accessibilityLabel(message)
      .help(message)
      Button("Cancel", action: cancelSummary)
        .fixedSize(horizontal: true, vertical: false)
    }
  }

  private func summaryProgressLabel(_ label: Text, compact: Bool) -> some View {
    HStack(spacing: compact ? 4 : 6) {
      ProgressView().controlSize(.small)
      label
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .fixedSize(horizontal: true, vertical: false)
  }

  private struct PagePicker: NSViewRepresentable {
    @Binding var selection: Page
    let segmentWidth: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeNSView(context: Context) -> NSSegmentedControl {
      let picker = NSSegmentedControl(
        labels: [String(localized: "Transcript"), String(localized: "Summary")],
        trackingMode: .selectOne, target: context.coordinator, action: #selector(Coordinator.selectPage(_:)))
      picker.controlSize = .regular
      picker.font = .preferredFont(forTextStyle: .body, options: [:])
      for segment in 0..<picker.segmentCount {
        picker.setWidth(segmentWidth, forSegment: segment)
      }
      picker.setAccessibilityLabel(String(localized: "Transcript view"))
      return picker
    }

    func updateNSView(_ picker: NSSegmentedControl, context: Context) {
      context.coordinator.selection = $selection
      picker.selectedSegment = selection.rawValue
      picker.isEnabled = context.environment.isEnabled
      for segment in 0..<picker.segmentCount where picker.width(forSegment: segment) != segmentWidth {
        picker.setWidth(segmentWidth, forSegment: segment)
      }
    }

    func sizeThatFits(
      _ proposal: ProposedViewSize, nsView picker: NSSegmentedControl, context: Context
    ) -> CGSize? {
      CGSize(width: segmentWidth * CGFloat(picker.segmentCount), height: picker.intrinsicContentSize.height)
    }

    final class Coordinator {
      var selection: Binding<Page>

      init(selection: Binding<Page>) {
        self.selection = selection
      }

      @MainActor @objc func selectPage(_ picker: NSSegmentedControl) {
        if let page = Page(rawValue: picker.selectedSegment) { selection.wrappedValue = page }
      }
    }
  }

  @ViewBuilder
  private func summaryAction(unavailableReason: String?) -> some View {
    switch summaryState {
    case .idle:
      summaryButton("Summarize", unavailableReason: unavailableReason)
    case .generating:
      EmptyView()
    case .ready(let result):
      if page == .summary, result.skippedPartCount == 0, result.sections.count == 1 {
        summaryButton("Summarize Again", unavailableReason: unavailableReason)
      }
    case .declined:
      if page == .summary { Button("View Transcript") { page = .transcript } }
    case .unavailable:
      if page == .summary { summaryButton("Try Again", unavailableReason: unavailableReason) }
    }
  }

  private func summaryButton(_ title: LocalizedStringKey, unavailableReason: String?) -> some View {
    Button(title, action: startSummary)
      .disabled(unavailableReason != nil)
      .help(unavailableReason ?? "Summarize with Apple Intelligence")
  }

  @ViewBuilder
  private var summaryContent: some View {
    switch summaryState {
    case .idle, .generating:
      EmptyView()
    case .ready(let summary):
      ArchivedMeetingSummaryView(summary: summary, sources: sources) { source in
        transcriptJump = ArchivedTranscriptJump(range: source.range)
        page = .transcript
      }
    case .declined:
      unavailableSummary(SummaryError.declined.localizedDescription)
    case .unavailable(let reason):
      unavailableSummary(reason)
    }
  }

  private func unavailableSummary(_ reason: String) -> some View {
    ContentUnavailableView {
      Label("Summary unavailable", systemImage: "doc.text")
    } description: {
      Text(reason)
    }
  }

  private func startSummary() {
    guard isVisible, generationID == nil, AppleMeetingSummarizer.unavailableReason == nil else { return }
    page = .summary
    summaryState = .generating(UUID(), "Preparing transcript…")
  }

  private func generateSummary(id: UUID) async {
    do {
      try Task.checkCancellation()
      guard generationID == id else { return }
      if sources.isEmpty { sources = MeetingSummarySource.parse(transcript.text) }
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
    } catch SummaryError.declined {
      if !Task.isCancelled, generationID == id { summaryState = .declined }
    } catch {
      if !Task.isCancelled, generationID == id { summaryState = .unavailable(error.localizedDescription) }
    }
  }

  private func updateProgress(_ message: String, id: UUID) {
    if generationID == id { summaryState = .generating(id, message) }
  }

  private func cancelSummary() {
    page = .transcript
    summaryState = .idle
  }

  private func copy(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
  }
}

private struct ArchiveTranscriptExport: FileDocument {
  static let readableContentTypes: [UTType] = [.plainText]
  let data: Data

  init(data: Data) { self.data = data }

  init(configuration: ReadConfiguration) throws {
    guard let data = configuration.file.regularFileContents else {
      throw CocoaError(.fileReadCorruptFile)
    }
    self.data = data
  }

  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: data)
  }
}

private struct ArchivedTranscriptJump {
  let id = UUID()
  let range: NSRange
}

private final class ArchivedTextScrollView: NSScrollView {
  private var documentWidth: CGFloat?

  func invalidateDocumentLayout() {
    documentWidth = nil
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let width = contentSize.width
    guard width > 0, width != documentWidth, let textView = documentView as? NSTextView,
      let container = textView.textContainer, let manager = textView.layoutManager
    else { return }

    // Measure the whole read-only document at this width so its scrollable
    // height doesn't change as new paragraphs come into view.
    documentWidth = width
    container.containerSize = NSSize(
      width: max(1, width - 2 * textView.textContainerInset.width), height: .greatestFiniteMagnitude)
    manager.ensureLayout(for: container)
    let textHeight = max(manager.usedRect(for: container).maxY, manager.extraLineFragmentRect.maxY)
    let height = ceil(textHeight + 2 * textView.textContainerInset.height)
    textView.setFrameSize(NSSize(width: width, height: height))
  }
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

  func makeNSView(context: Context) -> ArchivedTextScrollView {
    let scroll = ArchivedTextScrollView()
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true

    let view = NSTextView(usingTextLayoutManager: false)
    view.layoutManager?.backgroundLayoutEnabled = false
    view.drawsBackground = false
    view.isEditable = false
    view.isSelectable = true
    view.isRichText = false
    view.isHorizontallyResizable = false
    view.isVerticallyResizable = false
    view.textContainerInset = NSSize(
      width: MeetingTranscriptStyle.horizontalPadding, height: MeetingTranscriptStyle.verticalPadding)
    view.textContainer?.widthTracksTextView = false
    view.textContainer?.heightTracksTextView = false
    view.textContainer?.lineFragmentPadding = 0
    view.setAccessibilityLabel("Transcript")
    scroll.documentView = view
    return scroll
  }

  func updateNSView(_ scroll: ArchivedTextScrollView, context: Context) {
    guard let view = scroll.documentView as? NSTextView else { return }
    let isEnabled = context.environment.isEnabled
    if view.isSelectable != isEnabled {
      if !isEnabled, let window = view.window, window.firstResponder === view {
        window.makeFirstResponder(nil)
      }
      view.isSelectable = isEnabled
    }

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
      scroll.invalidateDocumentLayout()
      if hasSameText {
        view.selectedRanges = selectedRanges
        scroll.contentView.scroll(to: scrollOrigin)
        scroll.reflectScrolledClipView(scroll.contentView)
      }
    }

    if isEnabled, let jump, coordinator.lastJump != jump.id, NSMaxRange(jump.range) <= view.string.utf16.count {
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
    let bodyFont = NSFont.preferredFont(forTextStyle: .body, options: [:])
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
