import Foundation

@MainActor
public struct MeetingEchoCalibrationStore {
  private static let key = "meetingTranscript.echoCalibrations"
  private static let maximumRoutes = 32

  private struct Entry: Codable {
    let route: MeetingEchoRoute
    let delaySamples: Int?
    let strategy: String?
  }

  private let defaults: UserDefaults

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  public var delays: [MeetingEchoRoute: Int] {
    Dictionary(entries.compactMap { entry in entry.delaySamples.map { (entry.route, $0) } },
      uniquingKeysWith: { first, _ in first })
  }

  public var strategies: [MeetingEchoRoute: MeetingEchoCalibration.Strategy] {
    Dictionary(entries.compactMap { entry in
      entry.strategy.flatMap(MeetingEchoCalibration.Strategy.init(rawValue:)).map { (entry.route, $0) }
    }, uniquingKeysWith: { first, _ in first })
  }

  @discardableResult
  public func save(
    delaySamples: Int? = nil, strategy: MeetingEchoCalibration.Strategy? = nil, for route: MeetingEchoRoute
  ) -> Bool {
    guard delaySamples != nil || strategy != nil,
      delaySamples.map(MeetingEchoSuppressor.supportsPreferredDelay) ?? true
    else { return false }
    let existing = entries
    let previous = existing.first { $0.route == route }
    let updated = [Entry(route: route, delaySamples: delaySamples ?? previous?.delaySamples,
      strategy: strategy?.rawValue ?? previous?.strategy)] + existing.filter { $0.route != route }
    guard let data = try? JSONEncoder().encode(Array(updated.prefix(Self.maximumRoutes))) else { return false }
    defaults.set(data, forKey: Self.key)
    return true
  }

  private var entries: [Entry] {
    guard let data = defaults.data(forKey: Self.key),
      let decoded = try? JSONDecoder().decode([Entry].self, from: data)
    else { return [] }
    return decoded.prefix(Self.maximumRoutes).filter {
      $0.delaySamples.map(MeetingEchoSuppressor.supportsPreferredDelay) ?? true
    }
  }
}
