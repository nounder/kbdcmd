import ApplicationServices
import Cocoa

public final class Snippets {
  struct Destination {
    let bundleIdentifier: String?
    let isFocused: () -> Bool
    let post: (CGEvent) -> Void

    static func forTarget(_ target: TextInserter.Target?) -> Self? {
      guard let target else { return nil }
      return Self(
        bundleIdentifier: NSRunningApplication(processIdentifier: target.processID)?.bundleIdentifier,
        isFocused: target.isStillFocused,
        post: { $0.postToPid(target.processID) })
    }
  }

  static func registerDates(
    in bindings: Keybindings, now: @escaping () -> Date = Date.init,
    destination: @escaping (TextInserter.Target?) -> Destination? = Destination.forTarget
  ) {
    for (trigger, format) in [("tdf", "yyyy-MM-dd"), ("tds", "yyMMdd")] {
      bindings.register(trigger.map { KeyPress(key: .character($0)) }, feature: .dateSnippets) { sequence in
        guard let target = destination(sequence.first?.snippetTarget) else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        // Avoid bursts of separate digit events in Telegram's macOS composer. Other
        // apps may ignore a Unicode payload, so retain their physical key events.
        expandSnippet(for: sequence, insert: formatter.string(from: now()), into: target,
          asSingleEdit: target.bundleIdentifier == "ru.keepcoder.Telegram")
      }
    }
  }

  private static let backspaceKeyCode: CGKeyCode = UInt16(Key.Named.delete.rawValue)
  private static let nonCharacterModifierMask: UInt64 = {
    CGEventFlags.maskControlLeft.rawValue | CGEventFlags.maskControlRight.rawValue
      | CGEventFlags.maskOptionLeft.rawValue | CGEventFlags.maskOptionRight.rawValue
      | CGEventFlags.maskCmdLeft.rawValue | CGEventFlags.maskCmdRight.rawValue
  }()

  private static func typedCharacterCount(in sequence: [KeyPress]) -> Int {
    var count = 0
    for press in sequence {
      switch press.key {
      case .character:
        let hasNonCharMods = (press.flags.rawValue & nonCharacterModifierMask) != 0
        if !hasNonCharMods {
          count += 1
        }
      case .named:
        break
      }
    }
    return count
  }

  public static func expandSnippet(for sequence: [KeyPress], insert text: String) {
    guard let target = Destination.forTarget(TextInserter.Target.capture()) else { return }
    expandSnippet(for: sequence, insert: text, into: target)
  }

  private static func expandSnippet(
    for sequence: [KeyPress], insert text: String, into target: Destination, asSingleEdit: Bool = false
  ) {
    for _ in 0..<typedCharacterCount(in: sequence) {
      guard target.isFocused() else { return }
      KeyboardSimulator.simulateKeyPress(keyCode: backspaceKeyCode, flags: [], post: target.post)
    }
    if asSingleEdit {
      guard target.isFocused() else { return }
      KeyboardSimulator.simulateKeyPress(keyCode: 0, flags: [], text: text, post: target.post)
      return
    }
    for ch in text {
      guard target.isFocused() else { return }
      if let keyCode = KeyListener.stringToKeyCode(char: String(ch)) {
        KeyboardSimulator.simulateKeyPress(keyCode: keyCode, flags: [], post: target.post)
      }
    }
  }
}
