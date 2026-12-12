import AppKit
import Core
import SwiftUI

struct MeetingEchoTestView: View {
  @ObservedObject var test: MeetingEchoTest
  let application: NSRunningApplication
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dismiss) private var dismiss
  @ViewState private var microphoneError: String?

  private var appName: String { application.localizedName ?? "the selected app" }
  private var palette: DesktopWindowPalette { DesktopWindowPalette(colorScheme: colorScheme) }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 5) {
        Text("Test echo setup")
          .font(.title2.weight(.semibold))
          .accessibilityAddTraits(.isHeader)
        Text(test.microphoneName.map { "\(appName) + \($0)" } ?? appName)
          .foregroundStyle(palette.secondaryText)
      }

      if let result = test.result {
        MeetingEchoTestResults(result: result, appName: appName)
      } else {
        instructions
      }

      if let error = microphoneError ?? test.error {
        Label(error, systemImage: "exclamationmark.triangle")
          .font(.caption)
          .foregroundStyle(palette.secondaryText)
          .fixedSize(horizontal: false, vertical: true)
      }

      actions
    }
    .font(.body)
    .controlSize(.regular)
    .padding(18)
    .frame(width: 420)
    .background { DesktopWindowSurface().ignoresSafeArea() }
    .interactiveDismissDisabled(test.isRunning)
  }

  @ViewBuilder
  private var instructions: some View {
    switch test.phase {
    case .idle:
      VStack(alignment: .leading, spacing: 8) {
        Text("Play speech in \(appName), then start the test. You’ll read two short prompts and pause playback for the second.")
        Text("Kbdcmd saves a filter choice for this microphone and speaker when the test finds a clear result. Test audio is discarded.")
          .foregroundStyle(palette.secondaryText)
      }
      .fixedSize(horizontal: false, vertical: true)
    case .preparing:
      progressMessage("Opening audio capture…")
    case .capturing(let stage, let remaining):
      VStack(alignment: .leading, spacing: 6) {
        let guidance = stageGuidance(stage)
        Text(guidance.title).fontWeight(.semibold)
        Text(guidance.detail).foregroundStyle(palette.secondaryText)
        if let prompt = stage.prompt {
          Text(prompt).font(.title3.weight(.semibold))
        }
        ProgressView(value: Double(stage.duration - remaining), total: Double(stage.duration)) {
          Text("\(remaining) s remaining").monospacedDigit()
        }
        .accessibilityLabel(guidance.title)
      }
    case .analyzing:
      progressMessage("Comparing echo filters…")
    case .cancelling:
      progressMessage("Closing audio capture…")
    }
  }

  private func stageGuidance(_ stage: MeetingEchoTest.Stage) -> (title: String, detail: String) {
    switch stage {
    case .quiet:
      return ("Stay quiet", "Keep speech playing in \(appName).")
    case .speaking:
      return ("Speak over playback", "Keep \(appName) playing. Read the prompt and pause briefly before “Thanks.”")
    case .tail:
      return ("Pause playback, then speak", "Pause \(appName) now and read the prompt as soon as playback stops.")
    }
  }

  private func progressMessage(_ message: String) -> some View {
    HStack(spacing: 8) {
      ProgressView().controlSize(.small)
      Text(message).foregroundStyle(palette.secondaryText)
    }
  }

  private var actions: some View {
    HStack(spacing: 8) {
      if let result = test.result {
        Button("Copy Results") {
          let summary = MeetingEchoTestResults(result: result, appName: appName)
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(summary.plainText(microphoneName: test.microphoneName), forType: .string)
        }
      }
      Spacer()
      if test.isRunning {
        Button("Cancel", action: test.cancel)
          .keyboardShortcut(.cancelAction)
          .disabled(test.phase == .cancelling)
      } else {
        Button("Close") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(test.result == nil ? "Start Test" : "Test Again", action: start)
          .buttonStyle(.borderedProminent)
          .keyboardShortcut(.defaultAction)
      }
    }
  }

  private func start() {
    microphoneError = nil
    do {
      test.start(application: application, microphoneUID: try MicrophoneDevices.selectedUID())
    } catch {
      test.clear()
      microphoneError = error.localizedDescription
    }
  }
}

private struct MeetingEchoTestResults: View {
  let result: MeetingEchoTest.Result
  let appName: String
  @Environment(\.colorScheme) private var colorScheme

  private var palette: DesktopWindowPalette { DesktopWindowPalette(colorScheme: colorScheme) }

  private struct Measurement: Identifiable {
    let label: String
    let value: String
    var id: String { label }
  }

  private var headline: String {
    let quiet = result.quiet
    if quiet.speaker.packetCount == 0 { return "No speaker audio received" }
    if !quiet.speaker.hasSignal { return "Speaker audio was too quiet" }
    if quiet.microphone.packetCount == 0 { return "No microphone audio received in the quiet phase" }
    if quiet.echo != nil { return "Playback detected in the microphone" }
    if !result.speakingMicrophone.hasSignal { return "Microphone signal was too quiet" }
    return "No consistent echo detected"
  }

  private var guidance: String? {
    let quiet = result.quiet
    if !quiet.speaker.hasSignal { return "Play speech in \(appName) throughout the test." }
    if quiet.microphone.packetCount == 0 || !result.speakingMicrophone.hasSignal {
      return "Check the selected microphone and speak when prompted."
    }
    if let echo = quiet.echo, echo.delayMilliseconds < 0 {
      return "The microphone timestamp leads the matching playback timestamp."
    }
    return nil
  }

  private var calibrationTitle: String {
    if case .saved = result.calibration { return "Calibration saved" }
    return "No new calibration saved"
  }

  private var calibrationDetail: String {
    switch result.calibration {
    case .saved:
      return "Kbdcmd will check this delay again when you record with this microphone and speaker."
    case .unverifiedRoute:
      return "Keep playback on one identifiable speaker throughout the test, then try again."
    case .unableToSave:
      return "The calibration passed. Saving it failed."
    case .declined(.incompleteAudio):
      return "Some playback or microphone audio was missing. Keep playback running until the pause prompt and try again."
    case .declined(.insufficientPlayback):
      return "Play continuous speech in \(appName) throughout the test to verify the delay."
    case .declined(.noImprovement):
      return "The additional echo reduction was too small to save a calibration."
    case .declined(.insufficientSpeech):
      return "The test needed clearer local speech. Speak over playback when prompted."
    case .declined(.speechReduced):
      return "The calibrated filter reduced some microphone audio independent of playback."
    case .declined(.cancelled):
      return "The calibration test was interrupted."
    }
  }

  private var filterResult: (title: String, detail: String) {
    if let winner = result.assessment.selectedStrategy {
      let filter = winner == .neural ? "Neural cleanup" : "Standard cleanup"
      let basis: String
      if result.assessment.selectedByTranscript, let scores = result.assessment.transcript {
        basis = scores.standard.falseYouWords != scores.neural.falseYouWords
          ? "Preserved both prompts and produced fewer false You words."
          : "Preserved more of the prompted speech with the same false You count."
      } else if case .preferred(_, let improvement) = result.assessment.acoustic {
        basis = "Reduced measured echo by \(decimal(improvement)) dB and passed the speech check."
      } else {
        basis = "Passed the speech check."
      }
      if result.filterSaved {
        return ("\(filter) saved", "\(basis) Kbdcmd will use it automatically on this setup.")
      }
      let detail = result.routeVerified ? "Kbdcmd could not save the choice."
        : "Keep audio on the same speaker throughout the test to save the choice."
      return ("\(filter) performed better", "\(basis) \(detail)")
    }
    switch result.assessment.acoustic {
    case .preferred:
      return ("Filter comparison inconclusive", "Read both prompts again so the test can check that each reply is retained.")
    case .declined(.modelNotInstalled):
      return ("Filter comparison unavailable", "Download LocalVQE in Settings to compare filters.")
    case .declined(.modelUnavailable):
      return ("Filter comparison unavailable", "LocalVQE could not finish this test. Check the model in Settings.")
    case .declined(.unsupportedAudio):
      return ("Filter comparison unavailable", "LocalVQE could not process the captured playback and microphone audio.")
    case .declined(.incompleteAudio):
      return ("Audio was interrupted", "Some audio was missing during the test. Keep playback running until prompted to pause, then try again.")
    case .declined(.insufficientPlayback):
      return ("Filter comparison inconclusive", "The test needed a consistent playback echo in the microphone.")
    case .declined(.noImprovement):
      return ("Filter comparison inconclusive", "The measured difference was too small or uneven to choose a filter.")
    case .declined(.insufficientSpeech):
      return ("Filter comparison inconclusive", "Speak over playback when prompted so the test can check that your voice is retained.")
    case .declined(.speechReduced):
      return ("Filter comparison inconclusive", "The filter that reduced more echo also reduced some of your speech.")
    case .declined(.cancelled):
      return ("Filter comparison interrupted", "Start a new test to compare the filters.")
    }
  }

  private var wordMeasurements: [(label: String, standard: String, neural: String)] {
    guard let scores = result.assessment.transcript else { return [] }
    return [
      ("False You words", "\(scores.standard.falseYouWords)", "\(scores.neural.falseYouWords)"),
      ("Words over playback", "\(scores.standard.overlapWords) of \(scores.overlapTotalWords)",
        "\(scores.neural.overlapWords) of \(scores.overlapTotalWords)"),
      ("Words after playback", "\(scores.standard.tailWords) of \(scores.tailTotalWords)",
        "\(scores.neural.tailWords) of \(scores.tailTotalWords)"),
    ]
  }

  private var measurements: [Measurement] {
    var rows: [Measurement] = []
    if let echo = result.quiet.echo {
      rows.append(Measurement(label: "Estimated echo delay", value: "\(decimal(echo.delayMilliseconds)) ms"))
      let correlation = echo.correlation.formatted(.number.precision(.fractionLength(2)))
      rows.append(Measurement(label: "Waveform correlation", value: "\(correlation) · \(echo.matchedWindows) windows"))
      rows.append(Measurement(label: "Estimated echo gain", value: "\(decimal(echo.estimatedGainDB)) dB"))
      if let spread = echo.delaySpreadMilliseconds {
        rows.append(Measurement(label: "Delay spread", value: "\(decimal(spread)) ms"))
      }
      if let drift = echo.delayDriftMillisecondsPerSecond {
        rows.append(Measurement(label: "Estimated delay drift", value: "\(decimal(drift)) ms/s"))
      }
    }
    if let reduction = result.quiet.microphoneReductionDB {
      rows.append(Measurement(label: "Mic level change after cleanup", value: "\(decimal(-reduction)) dB"))
    }
    switch result.calibration {
    case .saved(let improvement), .unverifiedRoute(let improvement):
      rows.append(Measurement(label: "Additional echo reduction", value: "\(decimal(improvement)) dB"))
    case .declined, .unableToSave:
      break
    }
    return rows
  }

  private var tracks: [Measurement] {
    [
      Measurement(label: "Speaker audio", value: describe(result.quiet.speaker)),
      Measurement(label: "Mic while quiet", value: describe(result.quiet.microphone)),
      Measurement(label: "Mic while speaking", value: describe(result.speakingMicrophone)),
      Measurement(label: "Mic after playback", value: describe(result.tailMicrophone)),
    ]
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      VStack(alignment: .leading, spacing: 4) {
        Text(headline).fontWeight(.semibold)
        if let guidance { Text(guidance).foregroundStyle(palette.secondaryText) }
      }
      VStack(alignment: .leading, spacing: 4) {
        Text(filterResult.title).fontWeight(.semibold)
        Text(filterResult.detail).foregroundStyle(palette.secondaryText)
      }
      .fixedSize(horizontal: false, vertical: true)
      if !wordMeasurements.isEmpty {
        Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 5) {
          GridRow {
            Color.clear.frame(height: 1)
            Text("Standard").fontWeight(.semibold)
            Text("Neural").fontWeight(.semibold)
          }
          ForEach(wordMeasurements, id: \.label) { row in
            GridRow {
              Text(row.label).frame(maxWidth: .infinity, alignment: .leading).gridColumnAlignment(.leading)
              Text(row.standard).monospacedDigit()
              Text(row.neural).monospacedDigit()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(row.label), standard \(row.standard), neural \(row.neural)")
          }
        }
        .font(.caption)
      }
      DisclosureGroup("Audio diagnostics") {
        VStack(alignment: .leading, spacing: 9) {
          rows(measurements + tracks)
          Text(calibrationTitle).fontWeight(.semibold)
          Text(calibrationDetail).foregroundStyle(palette.secondaryText)
        }
        .padding(.top, 8)
      }
      .fixedSize(horizontal: false, vertical: true)
    }
    .textSelection(.enabled)
  }

  func plainText(microphoneName: String?) -> String {
    var lines = ["Test echo setup", appName]
    if let microphoneName { lines.append(microphoneName) }
    lines.append(headline)
    lines += [filterResult.title, filterResult.detail]
    if !wordMeasurements.isEmpty {
      lines.append("Transcript comparison\tStandard\tNeural")
      lines += wordMeasurements.map { "\($0.label)\t\($0.standard)\t\($0.neural)" }
    }
    lines += (measurements + tracks).map { "\($0.label)\t\($0.value)" }
    lines += [calibrationTitle, calibrationDetail]
    return lines.joined(separator: "\n")
  }

  private func rows(_ values: [Measurement]) -> some View {
    VStack(spacing: 5) {
      ForEach(values) { row in
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          Text(row.label).fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 0)
          Text(row.value)
            .monospacedDigit()
            .foregroundStyle(palette.secondaryText)
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
      }
    }
    .font(.caption)
  }

  private func describe(_ level: MeetingEchoDiagnostics.TrackLevel) -> String {
    if level.packetCount == 0 { return "No audio received" }
    let rms = level.rmsDBFS.map { "\(decimal($0)) dBFS RMS" } ?? "Silent"
    var details = [rms]
    if let gap = level.gapMilliseconds {
      details.append(gap > 0 ? "\(decimal(gap)) ms gaps" : "No gaps")
    }
    details.append(level.clippedSamples > 0 ? "\(level.clippedSamples) clipped" : "No clipping")
    return details.joined(separator: " · ")
  }

  private func decimal(_ value: Double) -> String {
    let rounded = (value * 10).rounded() / 10
    return (rounded == 0 ? 0 : rounded).formatted(.number.precision(.fractionLength(1)))
  }
}
