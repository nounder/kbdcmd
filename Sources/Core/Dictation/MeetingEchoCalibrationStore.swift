import Foundation

@MainActor
public struct MeetingEchoCalibrationStore {
  private static let key = "meetingTranscript.echoCalibrations"
  private static let maximumRoutes = 32

  private struct Entry: Codable {
    let route: MeetingEchoRoute
    let delaySamples: Int
  }

  private let defaults: UserDefaults

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  public var delays: [MeetingEchoRoute: Int] {
    Dictionary(entries.map { ($0.route, $0.delaySamples) }, uniquingKeysWith: { first, _ in first })
  }

  @discardableResult
  public func save(delaySamples: Int, for route: MeetingEchoRoute) -> Bool {
    guard MeetingEchoSuppressor.supportsPreferredDelay(delaySamples) else { return false }
    let updated = [Entry(route: route, delaySamples: delaySamples)] + entries.filter { $0.route != route }
    guard let data = try? JSONEncoder().encode(Array(updated.prefix(Self.maximumRoutes))) else { return false }
    defaults.set(data, forKey: Self.key)
    return true
  }

  private var entries: [Entry] {
    guard let data = defaults.data(forKey: Self.key),
      let decoded = try? JSONDecoder().decode([Entry].self, from: data)
    else { return [] }
    return decoded.prefix(Self.maximumRoutes).filter { MeetingEchoSuppressor.supportsPreferredDelay($0.delaySamples) }
  }
}
