import AppKit
import SwiftUI

final class DictationOverlayModel: ObservableObject {
  enum Phase: Equatable {
    case listening
    case transcribing
    case error(String)
    case insertionFailed(String)
  }

  @Published var phase: Phase = .listening
  @Published private(set) var waveform = AudioWaveformHistory()
  @Published var committedText: String = ""
  @Published var volatileText: String = ""
  // Changes per session so the view can drop layout state carried over from the
  // previous one.
  @Published var sessionID: Int = 0

  func pushLevel(_ level: Float) {
    waveform.pushLevel(level)
  }

  func resetLevels() {
    waveform = AudioWaveformHistory()
  }
}

// Main-thread confined; every method must be called on the main queue.
final class DictationOverlayController: @unchecked Sendable {
  static let shared = DictationOverlayController()

  let model = DictationOverlayModel()
  private var panel: NSPanel?
  private var pendingTranscript: String?

  private init() {}

  func show(phase: DictationOverlayModel.Phase = .listening) {
    pendingTranscript = nil
    model.phase = phase
    model.committedText = ""
    model.volatileText = ""
    model.sessionID &+= 1
    model.resetLevels()

    present()
  }

  func hide() {
    pendingTranscript = nil
    panel?.orderOut(nil)
  }

  func showTranscribing() {
    // Release can beat the hold timer. In that case there is no listening panel
    // to update, and the model may still contain the previous session's text.
    if panel?.isVisible == true, model.phase == .listening {
      model.phase = .transcribing
    } else {
      show(phase: .transcribing)
    }
  }

  func showErrorAndHide(_ message: String) {
    pendingTranscript = nil
    model.phase = .error(message)
    present()
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
      if case .error = self?.model.phase {
        self?.hide()
      }
    }
  }

  func showInsertionFailure(
    transcript: String, message: String = "Couldn’t confirm insertion. Check the field or copy the transcript."
  ) {
    // Manual copy keeps the paragraphs even when there's no reliable cursor context.
    pendingTranscript = DictationFormatting.current.addingParagraphs(to: transcript)
    model.committedText = ""
    model.volatileText = ""
    model.phase = .insertionFailed(message)
    present(interactive: true)
  }

  private func copyPendingTranscript() {
    guard let pendingTranscript else { return }
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    guard pasteboard.setString(pendingTranscript, forType: .string) else {
      model.phase = .insertionFailed("Couldn’t copy the transcript. Try again.")
      return
    }
    hide()
  }

  private func present(interactive: Bool = false) {
    if panel == nil {
      panel = makePanel()
    }
    panel?.ignoresMouseEvents = !interactive
    reposition()
    panel?.orderFrontRegardless()
  }

  private func makePanel() -> NSPanel {
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 480, height: 170),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.contentView = DictationOverlayHostingView(rootView: DictationOverlayView(
      model: model,
      onCopy: { [weak self] in self?.copyPendingTranscript() },
      onDismiss: { [weak self] in self?.hide() }
    ))
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = false
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    panel.ignoresMouseEvents = true
    panel.isFloatingPanel = true
    panel.hidesOnDeactivate = false
    panel.becomesKeyOnlyIfNeeded = true
    return panel
  }

  private func reposition() {
    guard let panel else { return }
    let screen = screenWithMouse() ?? NSScreen.main
    guard let screen else { return }
    let frame = screen.visibleFrame
    let size = panel.frame.size
    panel.setFrameOrigin(
      NSPoint(x: frame.midX - size.width / 2, y: frame.minY + 60))
  }

  private func screenWithMouse() -> NSScreen? {
    let mouseLocation = NSEvent.mouseLocation
    return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
  }
}

private final class DictationOverlayHostingView: NSHostingView<DictationOverlayView> {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct DictationOverlayView: View {
  @ObservedObject var model: DictationOverlayModel
  let onCopy: () -> Void
  let onDismiss: () -> Void
  @ViewState private var textHeight: CGFloat = 0
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack {
      Spacer()
      content
        .frame(width: capsuleWidth, height: capsuleHeight)
        .fixedSize(horizontal: false, vertical: true)
        .dictationOverlaySurface()
      Spacer(minLength: 8)
    }
    .frame(maxWidth: .infinity)
    .animation(.easeInOut(duration: 0.15), value: model.phase)
  }

  static let capsuleWidth: CGFloat = 210

  private static let verticalPadding: CGFloat = 9
  private static let transcriptBottomPadding: CGFloat = 5
  private static let footerPadding: CGFloat = 6

  private var capsuleWidth: CGFloat {
    if case .insertionFailed = model.phase { return 330 }
    return Self.capsuleWidth
  }

  private var capsuleHeight: CGFloat? {
    if case .insertionFailed = model.phase { return nil }
    return transcriptHeight + Self.transcriptBottomPadding + WaveformBars.height + 2 * Self.footerPadding
  }

  private var isTranscribing: Bool { model.phase == .transcribing }

  @ViewBuilder
  private var content: some View {
    switch model.phase {
    case .listening, .transcribing:
      VStack(alignment: .leading, spacing: 0) {
        transcriptText
          .padding(.horizontal, 12)
          .padding(.bottom, Self.transcriptBottomPadding)
        footer {
          HStack(spacing: 6) {
            recordingStatus
            WaveformBars(
              levels: isTranscribing ? [] : model.waveform.levels, frozen: isTranscribing,
              tint: WaveformBars.microphoneTint(in: colorScheme))
          }
        }
      }
    case .error(let message):
      centered {
        Circle().fill(.red).frame(width: 10, height: 10)
        Text(message)
          .font(.caption)
          .foregroundStyle(.primary)
          .lineLimit(2)
      }
    case .insertionFailed(let message):
      VStack(alignment: .leading, spacing: 0) {
        VStack(alignment: .leading, spacing: 4) {
          Text("Transcript ready")
            .font(.callout.weight(.semibold))
          Text(message)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        footer {
          HStack(spacing: 6) {
            Spacer()
            Button("Dismiss", action: onDismiss)
            Button("Copy transcript", action: onCopy)
              .buttonStyle(.borderedProminent)
          }
          .controlSize(.small)
        }
      }
    }
  }

  private func footer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    content()
      .padding(.horizontal, 12)
      .padding(.vertical, Self.footerPadding)
      .background(Color.primary.opacity(0.045))
      .overlay(alignment: .top) { Divider() }
  }

  private func centered<Content: View>(@ViewBuilder _ items: () -> Content) -> some View {
    HStack(spacing: 8, content: items)
      .padding(.horizontal, 16)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var recordingStatus: some View {
    HStack(spacing: 5) {
      Circle()
        .fill(isTranscribing ? Color.orange : Color.accentColor)
        .frame(width: 6, height: 6)
        .opacity(isTranscribing && !reduceMotion ? 0.65 : 1)
        .animation(
          isTranscribing && !reduceMotion ? .easeInOut(duration: 0.5).repeatForever(autoreverses: true) : nil,
          value: isTranscribing
        )
        .accessibilityHidden(true)
      Text(isTranscribing ? "Transcribing…" : "Listening")
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
    .frame(width: 84, alignment: .leading)
  }

  private static let transcriptLines: CGFloat = 3

  // Measured from the actual font; a hardcoded guess desynchronises the
  // overflow test from where the text really wraps.
  private static let transcriptLineHeight: CGFloat = {
    let font = NSFont.preferredFont(forTextStyle: .callout)
    return NSLayoutManager().defaultLineHeight(for: font).rounded(.up)
  }()

  // The transcript runs to the capsule's top edge so overflowing text fades
  // against the border instead of stopping short at a padded inset.
  private var transcriptHeight: CGFloat {
    Self.transcriptLineHeight * Self.transcriptLines + Self.verticalPadding
  }

  // Bottom-anchored rather than scrolled: the text is offset by however much it
  // overflows, so the newest line is in view on the same layout pass that grows
  // it. A ScrollViewProxy would scroll against the previous frame's geometry and
  // lag a line behind.
  private var transcriptText: some View {
    let visibleTextHeight = Self.transcriptLineHeight * Self.transcriptLines

    // fixedSize lets the text lay out every line at its natural height; without
    // it the enclosing frame constrains it and Text truncates with an ellipsis
    // instead of overflowing, so there is nothing to scroll.
    return transcriptContent
      .font(.callout)
      .multilineTextAlignment(.leading)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .topLeading)
      .background(
        GeometryReader { geo in
          Color.clear.preference(key: TranscriptHeightKey.self, value: geo.size.height)
        }
      )
      .offset(y: -max(0, textHeight - visibleTextHeight))
      .animation(.easeOut(duration: 0.12), value: textHeight)
      .frame(height: visibleTextHeight, alignment: .topLeading)
      .clipped()
      .padding(.top, Self.verticalPadding)
      .frame(height: transcriptHeight, alignment: .bottom)
      .mask(transcriptFade)
      .onPreferenceChange(TranscriptHeightKey.self) { textHeight = $0 }
      .onChange(of: model.sessionID) { textHeight = 0 }
  }

  private var transcriptContent: Text {
    let text = [model.committedText, model.volatileText]
      .filter { !$0.isEmpty }
      .joined(separator: " ")
    if text.isEmpty {
      return Text(isTranscribing ? "" : "Speak to dictate.").foregroundStyle(.secondary)
    }
    return Text(text).foregroundStyle(.primary)
  }

  // Only fade once text is actually scrolled out of view; a first line with
  // nothing above it must stay at full opacity. Compares against the text box
  // rather than transcriptHeight, which includes the top padding.
  private var isOverflowing: Bool {
    textHeight > Self.transcriptLineHeight * Self.transcriptLines + 1
  }

  @ViewBuilder
  private var transcriptFade: some View {
    if isOverflowing {
      LinearGradient(
        stops: [
          .init(color: .clear, location: 0),
          .init(color: .black.opacity(0.5), location: 0.28),
          .init(color: .black, location: 0.62),
        ],
        startPoint: .top,
        endPoint: .bottom
      )
    } else {
      Color.black
    }
  }
}

private struct TranscriptHeightKey: PreferenceKey {
  static let defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    value = max(value, nextValue())
  }
}
