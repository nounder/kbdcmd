import Foundation
import Testing

@testable import Core

struct MeetingEchoCalibrationStoreTests {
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
