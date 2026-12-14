import Foundation
import Testing

@testable import Core

struct ModelHardwareBenchmarkTests {
  @Test func choosesTheFastestMatchingPolicyWithinTheLoadBudget() {
    let standard = measurement(.standard, load: 1.0, inference: 0.5)
    let all = measurement(.all, load: 1.12, inference: 0.4)
    let cpuOnly = measurement(.cpuOnly, load: 0.9, inference: 0.35)
    #expect(ModelHardwareBenchmark.preferredPolicy(in: [standard, all, cpuOnly]) == .cpuOnly)
  }

  @Test func retainsStandardWhenCandidatesChangeTheOutputOrSlowDownLoading() {
    let standard = measurement(.standard, load: 1.0, inference: 0.5)
    let changed = measurement(.all, load: 0.8, inference: 0.3, outputMatched: false)
    let slowLoad = measurement(.cpuOnly, load: 1.35, inference: 0.25)
    #expect(ModelHardwareBenchmark.preferredPolicy(in: [standard, changed, slowLoad]) == .standard)
  }

  @Test func retainsStandardWhenTheInferenceGainIsTooSmall() {
    let short = measurement(.standard, load: 1.0, inference: 0.25)
    let smallAbsoluteGain = measurement(.all, load: 0.8, inference: 0.225)
    #expect(ModelHardwareBenchmark.preferredPolicy(in: [short, smallAbsoluteGain]) == .standard)

    let longer = measurement(.standard, load: 1.0, inference: 0.75)
    let smallRelativeGain = measurement(.cpuOnly, load: 0.8, inference: 0.7)
    #expect(ModelHardwareBenchmark.preferredPolicy(in: [longer, smallRelativeGain]) == .standard)
  }

  @Test func acceptsLargeLoadSavingsWithABoundedReplayPenalty() {
    let standard = measurement(.standard, load: 29.8, inference: 0.879)
    let fasterLoad = measurement(.cpuOnly, load: 2.31, inference: 0.967)
    #expect(ModelHardwareBenchmark.preferredPolicy(in: [standard, fasterLoad]) == .cpuOnly)

    let slowReplay = measurement(.cpuOnly, load: 2.31, inference: 1.1)
    #expect(ModelHardwareBenchmark.preferredPolicy(in: [standard, slowReplay]) == .standard)

    let modestLoadGain = measurement(.cpuOnly, load: 24.0, inference: 0.88)
    #expect(ModelHardwareBenchmark.preferredPolicy(in: [standard, modestLoadGain]) == .standard)

    let quickStandard = measurement(.standard, load: 1.0, inference: 0.5)
    let subsecondGain = measurement(.cpuOnly, load: 0.65, inference: 0.5)
    #expect(ModelHardwareBenchmark.preferredPolicy(in: [quickStandard, subsecondGain]) == .standard)
  }

  @Test func scopesTheWorkloadToPrecisionAndModelsActuallyUsed() {
    let echo = ModelHardwareBenchmark.Workload(precision: .int8, options: .neuralEcho)
    let labels = ModelHardwareBenchmark.Workload(precision: .int8, options: .speakerLabels)
    let alternatePrecision = ModelHardwareBenchmark.Workload(precision: .int4, options: .neuralEcho)
    let unusedFlag = MeetingProcessingOptions(rawValue: MeetingProcessingOptions.neuralEcho.rawValue | 0x80)

    #expect(echo.optionalModels == [.neuralEcho])
    #expect(labels.optionalModels == [.speakerDiarization])
    #expect(echo != labels)
    #expect(echo != alternatePrecision)
    #expect(echo == ModelHardwareBenchmark.Workload(precision: .int8, options: unusedFlag))
  }

  @Test func savesAndResetsHardwareProfilesForTheExactWorkload() throws {
    let suiteName = "ModelHardwareBenchmarkTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let echo = ModelHardwareBenchmark.Workload(precision: .int8, options: .neuralEcho)
    let labels = ModelHardwareBenchmark.Workload(precision: .int8, options: .speakerLabels)
    let int4 = ModelHardwareBenchmark.Workload(precision: .int4, options: .neuralEcho)
    let both = ModelHardwareBenchmark.Workload(precision: .int8, options: [.neuralEcho, .speakerLabels])
    let measurements = [measurement(.standard, load: 1.0, inference: 0.5),
      measurement(.cpuOnly, load: 1.1, inference: 0.38)]
    let testedEcho = ModelHardwareBenchmark.Result(workload: echo, measurements: measurements)
    let testedLabels = ModelHardwareBenchmark.Result(workload: labels, measurements: measurements)

    try ModelHardwareProfileStore.save(testedEcho, defaults: defaults)
    #expect(ModelHardwareProfileStore.result(for: echo, defaults: defaults) == testedEcho)
    #expect(ModelHardwareProfileStore.result(for: int4, defaults: defaults) == nil)
    #expect(ModelHardwareProfileStore.result(for: both, defaults: defaults) == nil)
    #expect(ModelHardwareProfileStore.result(for: labels, defaults: defaults) == nil)

    let ultra = ModelHardwareBenchmark.Workload(precision: .int4, options: .neuralEcho, model: .parakeetUltra)
    #expect(ultra.precision == .int8)
    #expect(ModelHardwareProfileStore.result(for: ultra, defaults: defaults) == nil)
    let testedUltra = ModelHardwareBenchmark.Result(workload: ultra, measurements: measurements)
    try ModelHardwareProfileStore.save(testedUltra, defaults: defaults)
    #expect(ModelHardwareProfileStore.result(for: ultra, defaults: defaults) == testedUltra)
    #expect(ModelHardwareProfileStore.result(for: echo, defaults: defaults) == testedEcho)
    try ModelHardwareProfileStore.save(testedLabels, defaults: defaults)
    ModelHardwareProfileStore.reset(echo, defaults: defaults)
    #expect(ModelHardwareProfileStore.result(for: echo, defaults: defaults) == nil)
    #expect(ModelHardwareProfileStore.result(for: labels, defaults: defaults) == testedLabels)
  }

  @Test func discardsAHardwareProfileFromADifferentMachine() throws {
    let suiteName = "ModelHardwareBenchmarkTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let workload = ModelHardwareBenchmark.Workload(precision: .int8, options: [])
    let result = ModelHardwareBenchmark.Result(workload: workload, measurements: [
      measurement(.standard, load: 1.0, inference: 0.5), measurement(.all, load: 1.1, inference: 0.38),
    ])
    let data = try JSONEncoder().encode(result)
    var stored = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    var fingerprint = try #require(stored["fingerprint"] as? [String: Any])
    fingerprint["hardware"] = "different-machine"
    stored["fingerprint"] = fingerprint
    let changed = try JSONSerialization.data(withJSONObject: stored)
    let stale = try JSONDecoder().decode(ModelHardwareBenchmark.Result.self, from: changed)

    try ModelHardwareProfileStore.save(stale, defaults: defaults)
    #expect(ModelHardwareProfileStore.result(for: workload, defaults: defaults) == nil)
  }

  private func measurement(
    _ policy: ModelHardwareBenchmark.Policy, load: TimeInterval, inference: TimeInterval,
    outputMatched: Bool = true
  ) -> ModelHardwareBenchmark.Measurement {
    ModelHardwareBenchmark.Measurement(policy: policy, loadSeconds: load, inferenceSeconds: inference,
      outputMatched: outputMatched, failure: nil)
  }
}
