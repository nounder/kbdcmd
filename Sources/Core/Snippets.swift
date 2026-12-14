import ApplicationServices
import Foundation

public final class Snippets {
  static func registerDates(
    in bindings: Keybindings, now: @escaping () -> Date = Date.init,
    insert: @escaping @MainActor (String, TextInserter.Target?, String) throws -> Bool = { text, target, trigger in
      try TextInserter.insert(text, into: target, mode: DictationSettings.insertMode, replacing: trigger)
    }
  ) {
    for (trigger, format) in [("tdf", "yyyy-MM-dd"), ("tds", "yyMMdd")] {
      bindings.register(trigger.map { KeyPress(key: .character($0)) }, feature: .dateSnippets) { sequence in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        // KeyListener dispatches matched actions on the main queue.
        MainActor.assumeIsolated {
          _ = try? insert(formatter.string(from: now()), sequence.first?.snippetTarget, trigger)
        }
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
    guard let target = TextInserter.Target.capture() else { return }
    for _ in 0..<typedCharacterCount(in: sequence) {
      guard target.isStillFocused(),
        KeyboardSimulator.simulateKeyPress(keyCode: backspaceKeyCode, flags: [], to: target.processID)
      else { return }
    }
    for ch in text {
      guard target.isStillFocused() else { return }
      if let keyCode = KeyListener.stringToKeyCode(char: String(ch)) {
        KeyboardSimulator.simulateKeyPress(keyCode: keyCode, flags: [], to: target.processID)
      }
    }
  }
}
