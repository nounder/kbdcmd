import Foundation
import Testing

@testable import Core

struct WordReplacementTests {
  @Test func multilingualReplacementsRespectAccentsAndScriptsWithoutSpaces() {
    let rules = [
      WordReplacement(variants: ["Łódź"], replacement: "Łódź"),
      WordReplacement(variants: ["東京"], replacement: "Tokyo"),
      WordReplacement(variants: ["카페"], replacement: "café"),
      WordReplacement(variants: ["cafe"], replacement: "coffee"),
      WordReplacement(variants: ["می"], replacement: "May"),
    ]
    let snapshot = WordReplacements(rules, for: .dictation)
    let result = snapshot.applying(to: "ŁO\u{301}DZ\u{301}, Łódźka. 東京都のカフェ。카페에서. CAFE, café.")
    #expect(result.text == "Łódź, Łódźka. Tokyo都のカフェ。café에서. coffee, café.")
    #expect(snapshot.applying(to: "می\u{200C}خواهم می").text == "می\u{200C}خواهم May")
  }

  @Test func longestWholePhraseWinsOnceAndPreservesSurroundingText() {
    let rules = [
      WordReplacement(variants: ["git"], replacement: "GIT"),
      WordReplacement(variants: ["git hub"], replacement: "GitHub"),
      WordReplacement(variants: ["github"], replacement: "second pass"),
      WordReplacement(variants: ["C++"], replacement: "$1 + $2"),
    ]
    let snapshot = WordReplacements(rules, for: .dictation)
    let result = snapshot.applying(to: "👩🏽‍💻: Git\t HUB, git hubble, digit, git_2. C++? git\nhub.")
    #expect(result.text == "👩🏽‍💻: GitHub, GIT hubble, digit, git_2. $1 + $2? GIT\nhub.")
    let output = result.text as NSString
    #expect(result.replacementRanges.map { output.substring(with: $0) } == ["GitHub", "GIT", "$1 + $2", "GIT"])
  }

  @Test func deletingARuleRemovesItFromBothFeaturesAfterRelaunch() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = WordReplacementStore(defaults: defaults)
    let rule = WordReplacement(variants: ["ray cast, reycast"], replacement: "Raycast", liveTranscribe: true)
    try store.save(rule)
    try store.save(WordReplacement(variants: ["mac os"], replacement: "macOS", liveTranscribe: true))
    #expect(store.liveTranscribe.applying(to: "reycast").text == "Raycast")
    try store.delete(rule)
    let reopened = WordReplacementStore(defaults: defaults)
    for snapshot in [store.dictation, store.liveTranscribe, reopened.dictation, reopened.liveTranscribe] {
      #expect(snapshot.applying(to: "ray cast on mac os").text == "ray cast on macOS")
    }
  }

  @Test func invalidEditsExplainTheProblemAndLeaveTheSavedRuleIntact() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = WordReplacementStore(defaults: defaults)
    let original = WordReplacement(variants: ["ray cast"], replacement: "Raycast")
    try store.save(original)
    for (variants, replacement, enabled, message) in [
      ([" ,  "], "Raycast", true, "Enter an original and a replacement."),
      (["ray cast"], "   ", true, "Enter an original and a replacement."),
      (["ray cast"], "Ray\ncast", true, "Keep the replacement on one line."),
      (["ray cast"], "Raycast", false, "Choose Dictation, Live Transcribe, or both."),
    ] {
      let edit = WordReplacement(id: original.id, variants: variants, replacement: replacement, dictation: enabled)
      #expect(store.validationMessage(for: edit) == message)
      do {
        try store.save(edit)
        Issue.record("Saved an invalid edit")
      } catch {
        #expect(error.localizedDescription == message)
      }
    }
    #expect(store.rules == [original])
    #expect(WordReplacementStore(defaults: defaults).rules == [original])
  }

  @Test func aVariantCanMeanDifferentThingsInDictationAndInMeetings() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = WordReplacementStore(defaults: defaults)
    let rule = WordReplacement(variants: [" git  hub ", "Get Hub", "GIT HUB"], replacement: " GitHub ")
    try store.save(rule)
    #expect(store.rules.first?.variants == ["git hub", "Get Hub"])
    #expect(store.dictation.applying(to: "git hub").text == "GitHub")
    #expect(store.liveTranscribe.applying(to: "git hub").text == "git hub")

    var meetingRule = WordReplacement(variants: ["GET\tHUB"], replacement: "GetHub",
      dictation: false, liveTranscribe: true)
    try store.save(meetingRule)
    meetingRule.dictation = true
    #expect(store.validationMessage(for: meetingRule.normalized) == "“GET HUB” already maps to “GitHub” in Dictation.")
    #expect(throws: (any Error).self) { try store.save(meetingRule) }
    let reopened = WordReplacementStore(defaults: defaults)
    #expect(reopened.dictation.applying(to: "get hub").text == "GitHub")
    #expect(reopened.liveTranscribe.applying(to: "get hub").text == "GetHub")
  }
}
