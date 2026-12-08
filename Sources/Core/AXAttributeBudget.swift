import Foundation

/// Bounds provider data retained by one accessibility inspection.
public struct AXAttributeBudget {
  private var valuesRemaining: Int
  private var payloadRemaining: Int
  public private(set) var isIncomplete = false

  public init(maxValues: Int = 100_000, maxPayload: Int = 4 * 1_024 * 1_024) {
    valuesRemaining = max(0, maxValues)
    payloadRemaining = max(0, maxPayload)
  }

  public mutating func markIncomplete() {
    isIncomplete = true
  }

  public mutating func takeValue() -> Bool {
    guard valuesRemaining > 0 else {
      markIncomplete()
      return false
    }
    valuesRemaining -= 1
    return true
  }

  mutating func takePayload(_ count: Int, limit: Int) -> Int {
    let allowed = min(count, limit, payloadRemaining)
    payloadRemaining -= allowed
    if allowed < count { markIncomplete() }
    return allowed
  }

  public mutating func text(_ text: NSString) -> String? {
    let length = takePayload(text.length, limit: 4_096)
    if length == text.length { return text as String }
    guard length > 0 else { return nil }

    // Avoid leaving a dangling high surrogate at the truncation boundary.
    let last = text.character(at: length - 1)
    let end = (0xD800...0xDBFF).contains(last) ? length - 1 : length
    return text.substring(to: end) + "…"
  }

  public mutating func names(_ names: NSArray) -> [String] {
    let limit = 256
    if names.count > limit { markIncomplete() }
    var result: [String] = []
    for index in 0..<min(names.count, limit) {
      guard takeValue() else { break }
      if let name = names.object(at: index) as? NSString, let name = nameIfFits(name) {
        result.append(name)
      }
    }
    return result
  }

  mutating func nameIfFits(_ name: NSString) -> String? {
    guard takePayload(name.length, limit: 256) == name.length else { return nil }
    return name as String
  }
}
