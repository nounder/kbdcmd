import ApplicationServices
import Cocoa
import Foundation

struct KeyboardSimulator {
  static func simulateKeyPress(keyCode: CGKeyCode, flags: CGEventFlags, to processID: pid_t? = nil) {
    simulateKeyPress(keyCode: keyCode, flags: flags) { event in
      if let processID {
        event.postToPid(processID)
      } else {
        event.post(tap: .cghidEventTap)
      }
    }
  }

  static func simulateKeyPress(
    keyCode: CGKeyCode, flags: CGEventFlags, text: String? = nil, post: (CGEvent) -> Void
  ) {
    guard let source = CGEventSource(stateID: text == nil ? .hidSystemState : .privateState) else { return }

    guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
      let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
    else { return }

    keyDown.flags = flags
    keyUp.flags = flags
    if let text {
      Array(text.utf16).withUnsafeBufferPointer { buffer in
        keyDown.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
        keyUp.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
      }
    }

    post(keyDown)
    usleep(400)  // Small delay to ensure the event is processed
    post(keyUp)
  }
}
