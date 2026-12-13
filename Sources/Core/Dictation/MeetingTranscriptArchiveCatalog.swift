import Foundation

extension MeetingTranscriptArchive {
  /// Prepare the metadata used by the archive rows and search together, away from the UI.
  public func catalog(calendar: Calendar, locale: Locale, referenceDate: Date) throws -> Catalog {
    try Task.checkCancellation()
    return try Catalog(sortedEntries: entries(), calendar: calendar, locale: locale, referenceDate: referenceDate)
  }

  public struct Catalog: Sendable {
    public struct Row: Identifiable, Sendable {
      public let entry: Entry
      public let startTime: String
      public var id: UUID { entry.id }
    }

    public struct Day: Identifiable, Sendable {
      public let id: Date
      public let title: String
      public fileprivate(set) var rows: [Row]
      fileprivate let searchableDates: [String]
    }

    public struct Matches: Sendable {
      public fileprivate(set) var days: [Day] = []
      public fileprivate(set) var textCandidates: [Entry] = []
    }

    public let days: [Day]

    fileprivate init(sortedEntries: [Entry], calendar: Calendar, locale: Locale, referenceDate: Date) throws {
      let today = calendar.startOfDay(for: referenceDate)
      let yesterday = calendar.date(byAdding: .day, value: -1, to: today)
      let timeZone = calendar.timeZone
      func style(date: Date.FormatStyle.DateStyle, time: Date.FormatStyle.TimeStyle = .omitted) -> Date.FormatStyle {
        Date.FormatStyle(date: date, time: time, locale: locale, calendar: calendar, timeZone: timeZone)
      }
      let time = style(date: .omitted, time: .shortened)
      let longDate = style(date: .long)
      let shortDate = style(date: .abbreviated)
      let numericDate = style(date: .numeric)
      let isoDate = Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day().dateSeparator(.dash)

      var days: [Day] = []
      for entry in sortedEntries {
        try Task.checkCancellation()
        let date = calendar.startOfDay(for: entry.startedAt)
        if days.last?.id != date {
          let fullDate = date.formatted(longDate)
          let title = if date == today { String(localized: "Today", locale: locale) }
            else if date == yesterday { String(localized: "Yesterday", locale: locale) }
            else { fullDate }
          var aliases = [fullDate, date.formatted(shortDate), date.formatted(numericDate), date.formatted(isoDate)]
          if title != fullDate { aliases.append(title) }
          days.append(Day(id: date, title: title, rows: [], searchableDates: aliases))
        }
        days[days.count - 1].rows.append(Row(entry: entry, startTime: entry.startedAt.formatted(time)))
      }
      self.days = days
    }

    public func metadataMatches(for query: String) async throws -> Matches {
      let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !query.isEmpty else { return Matches(days: days) }
      let includeText = query.count >= MeetingTranscriptArchive.minimumTextQueryLength
      var matches = Matches()
      for day in days {
        try Task.checkCancellation()
        if day.searchableDates.contains(where: { $0.localizedStandardContains(query) }) {
          matches.days.append(day)
          continue
        }
        var matchedDay = day
        matchedDay.rows = []
        for row in day.rows {
          try Task.checkCancellation()
          if row.entry.title?.localizedStandardContains(query) == true
            || row.entry.applicationName.localizedStandardContains(query)
            || row.startTime.localizedStandardContains(query)
          {
            matchedDay.rows.append(row)
          } else if includeText {
            matches.textCandidates.append(row.entry)
          }
        }
        if !matchedDay.rows.isEmpty { matches.days.append(matchedDay) }
      }
      return matches
    }

    /// Keep date and time order when adding matches found in the transcript bodies.
    public func days(including textMatches: Set<UUID>, alongside metadata: Matches) async throws -> [Day] {
      guard !textMatches.isEmpty else { return metadata.days }
      var ids = textMatches
      for day in metadata.days { ids.formUnion(day.rows.lazy.map(\.id)) }
      return try days.compactMap { day in
        try Task.checkCancellation()
        var matchedDay = day
        matchedDay.rows = day.rows.filter { ids.contains($0.id) }
        return matchedDay.rows.isEmpty ? nil : matchedDay
      }
    }
  }
}
