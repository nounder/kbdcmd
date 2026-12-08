/// Matches the watch command's anchored glob syntax without regex backtracking.
public enum WatchGlob {
  /// Returns nil when the deadline or comparison budget is exhausted.
  public static func matches(
    _ value: String, pattern: String, deadline: ContinuousClock.Instant? = nil
  ) -> Bool? {
    let value = value.unicodeScalars
    let pattern = pattern.unicodeScalars
    var input = value.startIndex
    var token = pattern.startIndex
    var star: (rest: String.Index, consumed: String.Index)?
    var remaining = 100_000

    while true {
      guard remaining > 0 else { return nil }
      if let deadline, ContinuousClock.now >= deadline { return nil }
      remaining -= 1

      if token == pattern.endIndex {
        if input == value.endIndex { return true }
        // The previous regex's end anchor also matched before a final line break.
        if isLineBreak(value[input]) {
          let next = value.index(after: input)
          if next == value.endIndex
            || (value[input] == "\r" && value[next] == "\n" && value.index(after: next) == value.endIndex)
          {
            return true
          }
        }
      }

      if token < pattern.endIndex, pattern[token] == "*" {
        pattern.formIndex(after: &token)
        star = (token, input)
      } else if input < value.endIndex, token < pattern.endIndex,
        pattern[token] == value[input] || (pattern[token] == "?" && !isLineBreak(value[input]))
      {
        pattern.formIndex(after: &token)
        value.formIndex(after: &input)
      } else if var retry = star, retry.consumed < value.endIndex, !isLineBreak(value[retry.consumed]) {
        value.formIndex(after: &retry.consumed)
        star = retry
        input = retry.consumed
        token = retry.rest
      } else {
        return false
      }
    }
  }

  private static func isLineBreak(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x0A...0x0D, 0x85, 0x2028, 0x2029: return true
    default: return false
    }
  }
}
