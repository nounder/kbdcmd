import Core
import SwiftUI

struct ArchivedMeetingSummaryView: View {
  private struct Section: Identifiable {
    let title: String
    let items: [MeetingSummary.Item]
    var id: String { title }
  }

  let summary: MeetingSummary
  let sources: [MeetingSummarySource]
  let showSource: (MeetingSummarySource) -> Void

  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let palette = DesktopWindowPalette(colorScheme: colorScheme)
    let sourceByID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        Text("Generated with Apple Intelligence")
          .font(.caption)
          .foregroundStyle(palette.secondaryText)
        ForEach(Self.sections(in: summary)) { section in
          VStack(alignment: .leading, spacing: 8) {
            Text(section.title)
              .font(.headline)
              .accessibilityAddTraits(.isHeader)
            ForEach(section.items.indices, id: \.self) { index in
              itemView(section.items[index], sourceByID: sourceByID, secondaryText: palette.secondaryText)
            }
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, MeetingTranscriptStyle.horizontalPadding)
      .padding(.vertical, MeetingTranscriptStyle.verticalPadding)
    }
  }

  private func itemView(
    _ item: MeetingSummary.Item, sourceByID: [Int: MeetingSummarySource], secondaryText: Color
  ) -> some View {
    let details = Self.details(for: item)
    return VStack(alignment: .leading, spacing: 3) {
      Text(item.text).textSelection(.enabled)
      if !details.isEmpty {
        Text(details.joined(separator: " · "))
          .font(.caption)
          .foregroundStyle(secondaryText)
      }
      HStack(spacing: 8) {
        ForEach(item.sourceIDs.compactMap { sourceByID[$0] }, id: \.id) { source in
          Button(Self.sourceLabel(for: source)) { showSource(source) }
            .buttonStyle(.link)
            .font(.caption.monospacedDigit())
            .accessibilityLabel("Go to transcript turn \(source.id)")
            .help("Show this turn in the transcript")
        }
      }
    }
  }

  static func plainText(_ summary: MeetingSummary, sources: [MeetingSummarySource]) -> String {
    let sourceByID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
    return sections(in: summary).map { section in
      let items = section.items.map { item in
        let citations = item.sourceIDs.compactMap { sourceByID[$0] }.map { "[\(sourceLabel(for: $0))]" }
        let fields = [item.text] + details(for: item) + citations
        return "• \(fields.joined(separator: " · "))"
      }
      return ([section.title] + items).joined(separator: "\n")
    }.joined(separator: "\n\n")
  }

  private static func details(for item: MeetingSummary.Item) -> [String] {
    [item.owner.map { "Owner \($0)" }, item.deadline.map { "Due \($0)" }].compactMap { $0 }
  }

  private static func sourceLabel(for source: MeetingSummarySource) -> String {
    source.timestamp ?? "Turn \(source.id)"
  }

  private static func sections(in summary: MeetingSummary) -> [Section] {
    [
      Section(title: "Highlights", items: summary.highlights),
      Section(title: "Decisions", items: summary.decisions),
      Section(title: "Action items", items: summary.actionItems),
      Section(title: "Open questions", items: summary.openQuestions),
    ].filter { !$0.items.isEmpty }
  }
}
