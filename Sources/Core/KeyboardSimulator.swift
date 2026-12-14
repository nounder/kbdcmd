import ApplicationServices
import Foundation

struct KeyboardSimulator {
  @discardableResult
  static func simulateKeyPress(keyCode: CGKeyCode, flags: CGEventFlags, to processID: pid_t? = nil) -> Bool {
    guard let source = CGEventSource(stateID: .hidSystemState),
      let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
      let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
    else { return false }

    func post(_ event: CGEvent) {
      if let processID {
        event.postToPid(processID)
      } else {
        event.post(tap: .cghidEventTap)
      }
    }

    keyDown.flags = flags
    keyUp.flags = flags
    post(keyDown)
    usleep(400)
    post(keyUp)
    return true
  }
}
