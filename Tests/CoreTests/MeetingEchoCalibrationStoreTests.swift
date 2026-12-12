import Foundation
import Testing

@testable import Core

struct MeetingEchoCalibrationStoreTests {
  @MainActor
  @Test func legacyDelaysAndRouteStrategiesPersistIndependently() throws {
    struct LegacyEntry: Encodable {
      let route: MeetingEchoRoute
      let delaySamples: Int
    }

    let suiteName = "MeetingEchoCalibrationStoreTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let studio = MeetingEchoRoute(microphoneUID: "studio-mic", outputUID: "studio-speaker", outputDataSource: 1)
    let headphones = MeetingEchoRoute(microphoneUID: "studio-mic", outputUID: "headphones", outputDataSource: nil)
    let untested = MeetingEchoRoute(microphoneUID: "studio-mic", outputUID: "studio-speaker", outputDataSource: 2)
    defaults.set(try JSONEncoder().encode([LegacyEntry(route: studio, delaySamples: 1_021)]),
      forKey: "meetingTranscript.echoCalibrations")

    let store = MeetingEchoCalibrationStore(defaults: defaults)
    #expect(store.delays == [studio: 1_021])
    #expect(store.strategies.isEmpty)
    #expect(store.save(strategy: .neural, for: studio))
    #expect(store.delays == [studio: 1_021])
    #expect(store.save(delaySamples: 1_035, for: studio))
    #expect(store.save(strategy: .classic, for: headphones))

    let reopened = MeetingEchoCalibrationStore(defaults: defaults)
    #expect(reopened.delays == [studio: 1_035])
    #expect(reopened.strategies == [studio: .neural, headphones: .classic])
    #expect(reopened.strategies[untested] == nil)

    #expect(!reopened.save(for: studio))
    #expect(reopened.strategies == [studio: .neural, headphones: .classic])

    #expect(reopened.save(strategy: .classic, for: studio))
    #expect(reopened.save(strategy: .neural, for: headphones))
    #expect(reopened.delays == [studio: 1_035])
    #expect(reopened.strategies == [studio: .classic, headphones: .neural])
  }

  @MainActor
  @Test func storesOnlyAValidDelayForTheExactInputAndOutputRoute() throws {
    let suiteName = "MeetingEchoCalibrationStoreTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let studio = MeetingEchoRoute(microphoneUID: "studio-mic", outputUID: "studio-speaker", outputDataSource: 1)
    let otherMicrophone = MeetingEchoRoute(microphoneUID: "usb-mic", outputUID: "studio-speaker", outputDataSource: 1)
    let otherOutput = MeetingEchoRoute(microphoneUID: "studio-mic", outputUID: "headset", outputDataSource: nil)
    let otherDataSource = MeetingEchoRoute(microphoneUID: "studio-mic", outputUID: "studio-speaker", outputDataSource: 2)
    let store = MeetingEchoCalibrationStore(defaults: defaults)

    #expect(store.delays.isEmpty)
    #expect(store.save(delaySamples: 1_021, for: studio))
    #expect(store.save(delaySamples: 3_120, for: otherOutput))
    #expect(!store.save(delaySamples: .max, for: studio))
    let loaded = MeetingEchoCalibrationStore(defaults: defaults).delays
    #expect(loaded[studio] == 1_021)
    #expect(loaded[otherOutput] == 3_120)
    #expect(loaded[otherMicrophone] == nil)
    #expect(loaded[otherDataSource] == nil)

    #expect(store.save(delaySamples: 1_035, for: studio))
    #expect(store.delays == [studio: 1_035, otherOutput: 3_120])
  }
}
