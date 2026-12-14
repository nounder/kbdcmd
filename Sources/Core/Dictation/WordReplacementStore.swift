import Combine
import Foundation

/// Settings and recording starts run on the main thread. Build the indexes on
/// edits so the shortcut callback only needs to copy the current snapshot.
public final class WordReplacementStore: ObservableObject {
  private struct InvalidRule: LocalizedError {
    let errorDescription: String?
  }

  public static let shared = WordReplacementStore(defaults: .standard)
  private static let key = "speech.wordReplacements"
  private let defaults: UserDefaults

  @Published public private(set) var rules: [WordReplacement] = []
  public private(set) var liveTranscribe = WordReplacements.empty
  private(set) var dictation = WordReplacements.empty

  init(defaults: UserDefaults) {
    self.defaults = defaults
    if let data = defaults.data(forKey: Self.key),
      let saved = try? JSONDecoder().decode([WordReplacement].self, from: data)
    {
      update(saved)
    }
  }

  public func validationMessage(for draft: WordReplacement) -> String? {
    let rule = draft.normalized
    guard !rule.variants.isEmpty, !rule.replacement.isEmpty else { return "Enter an original and a replacement." }
    guard !rule.replacement.contains(where: \.isNewline) else { return "Keep the replacement on one line." }
    guard rule.dictation || rule.liveTranscribe else { return "Choose Dictation, Live Transcribe, or both." }
    for variant in rule.variants {
      if rule.dictation, let existing = dictation.rule(for: variant), existing.id != rule.id {
        return "“\(variant)” already maps to “\(existing.replacement)” in Dictation."
      }
      if rule.liveTranscribe, let existing = liveTranscribe.rule(for: variant), existing.id != rule.id {
        return "“\(variant)” already maps to “\(existing.replacement)” in Live Transcribe."
      }
    }
    return nil
  }

  public func save(_ draft: WordReplacement) throws {
    if let message = validationMessage(for: draft) { throw InvalidRule(errorDescription: message) }
    let rule = draft.normalized
    var updated = rules
    if let index = updated.firstIndex(where: { $0.id == rule.id }) {
      updated[index] = rule
    } else {
      updated.insert(rule, at: 0)
    }
    try persist(updated)
  }

  public func delete(_ rule: WordReplacement) throws {
    try persist(rules.filter { $0.id != rule.id })
  }

  private func persist(_ rules: [WordReplacement]) throws {
    defaults.set(try JSONEncoder().encode(rules), forKey: Self.key)
    update(rules)
  }

  private func update(_ rules: [WordReplacement]) {
    dictation = WordReplacements(rules, for: .dictation)
    liveTranscribe = WordReplacements(rules, for: .liveTranscribe)
    self.rules = rules
  }
}
