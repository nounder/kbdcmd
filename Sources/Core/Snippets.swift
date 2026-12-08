import ApplicationServices
import Cocoa

public final class Snippets {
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
    expandSnippet(for: sequence, insert: text, into: TextInserter.Target.capture())
  }

  static func expandSnippet(for sequence: [KeyPress], insert text: String, into target: TextInserter.Target?) {
    guard let target else { return }
    for _ in 0..<typedCharacterCount(in: sequence) {
      guard target.isStillFocused() else { return }
      KeyboardSimulator.simulateKeyPress(keyCode: backspaceKeyCode, flags: [], to: target.processID)
    }
    for ch in text {
      guard target.isStillFocused() else { return }
      if let keyCode = KeyListener.stringToKeyCode(char: String(ch)) {
        KeyboardSimulator.simulateKeyPress(keyCode: keyCode, flags: [], to: target.processID)
      }
    }
  }
}
