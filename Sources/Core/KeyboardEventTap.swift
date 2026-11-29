import ApplicationServices
import Carbon
import Cocoa
import os

enum EmergencyQuitShortcut {
  static func matches(keyCode: Int64, flags: CGEventFlags, slashIsDown: Bool) -> Bool {
    guard flags.contains(.maskCmdRight) else { return false }
    return (keyCode == kVK_ANSI_Q && slashIsDown)
      || (keyCode == kVK_Escape && flags.contains(.maskAlternate))
  }

  static var slashIsDown: Bool { isDown(kVK_ANSI_Slash) }

  static var isHeld: Bool {
    guard isDown(kVK_RightCommand) else { return false }
    let option = CGEventSource.flagsState(.hidSystemState).contains(.maskAlternate)
    return (slashIsDown && isDown(kVK_ANSI_Q)) || (option && isDown(kVK_Escape))
  }

  private static func isDown(_ key: Int) -> Bool {
    CGEventSource.keyState(.hidSystemState, key: CGKeyCode(key))
  }
}

/// Owns the tap and can release it even if the main run loop is blocked.
final class KeyboardEventTap {
  private let port: CFMachPort
  private let source: CFRunLoopSource
  private let active = OSAllocatedUnfairLock(initialState: true)
  private let watchdog: DispatchSourceTimer
  private var nextPermissionCheck = DispatchTime.now()

  init?(port: CFMachPort) {
    guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else { return nil }
    self.port = port
    self.source = source
    watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue(
      label: "org.libred.kbdcmd.keyboard-watchdog", qos: .userInitiated))
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    watchdog.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
    watchdog.setEventHandler { [weak self] in self?.checkInputSafety() }
    watchdog.activate()
  }

  deinit { stop() }

  var isActive: Bool { active.withLock { $0 } }

  func resumeAfterTimeout() {
    guard AXIsProcessTrusted() else {
      requestShutdown()
      return
    }
    active.withLock { isActive in
      if isActive { CGEvent.tapEnable(tap: port, enable: true) }
    }
  }

  @discardableResult
  func stop() -> Bool {
    let didStop = active.withLock { isActive in
      guard isActive else { return false }
      isActive = false
      CGEvent.tapEnable(tap: port, enable: false)
      return true
    }
    guard didStop else { return false }
    watchdog.cancel()
    CFRunLoopSourceInvalidate(source)
    CFMachPortInvalidate(port)
    return true
  }

  func requestShutdown() {
    guard stop() else { return }
    // Give AppKit time to restore audio and finish normal shutdown. If the main
    // thread is stuck, exit successfully so launchd does not restart the CLI daemon.
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .seconds(2)) {
      _exit(EXIT_SUCCESS)
    }
    DispatchQueue.main.async {
      DaemonRuntime.stop()
      if let app = NSApp {
        app.terminate(nil)
      } else {
        exit(EXIT_SUCCESS)
      }
    }
  }

  private func checkInputSafety() {
    if EmergencyQuitShortcut.isHeld {
      requestShutdown()
      return
    }
    let now = DispatchTime.now()
    guard now >= nextPermissionCheck else { return }
    nextPermissionCheck = now + .milliseconds(500)
    if !AXIsProcessTrusted() { requestShutdown() }
  }
}
