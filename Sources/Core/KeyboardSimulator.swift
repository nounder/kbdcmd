import ApplicationServices
import Cocoa
import Foundation

struct KeyboardSimulator {
  static func simulateKeyPress(keyCode: CGKeyCode, flags: CGEventFlags, to processID: pid_t? = nil) {
    guard let source = CGEventSource(stateID: .hidSystemState) else { return }

    guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
      let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
    else { return }

    keyDown.flags = flags
    keyUp.flags = flags

    if let processID {
      keyDown.postToPid(processID)
    } else {
      keyDown.post(tap: .cghidEventTap)
    }
    usleep(400)  // Small delay to ensure the event is processed
    if let processID {
      keyUp.postToPid(processID)
    } else {
      keyUp.post(tap: .cghidEventTap)
    }
  }
}
