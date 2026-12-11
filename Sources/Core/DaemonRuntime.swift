import Foundation

public enum DaemonRuntime {
  private static var running = false

  @discardableResult
  public static func start(openMeetingTranscript: (@MainActor () -> Void)? = nil) -> Bool {
    if running { return true }
    guard KeyListener.shared.startListening() else { return false }
    KeyListener.shared.openMeetingTranscript = openMeetingTranscript
    running = true
    registerDefaultKeybindings(in: .shared)
    if DictationSettings.enabled {
      DictationController.shared.activate()
    }
    return true
  }

  public static func stop() {
    guard running else { return }
    running = false
    KeyListener.shared.stopListening()
    DictationController.shared.deactivate()
    OverlayManager.shared.hideActive()
  }

  static func registerDefaultKeybindings(in kb: Keybindings) {
    kb.register([KeyPress(key: .character("`"), flags: .maskCmdRight)], feature: .appSwitching) { _ in
      if let appPath = WindowManager.main.getFrontmostAppPath() {
        KeybindingAssignmentOverlay.shared.show(for: appPath)
      }
    }

    kb.register(
      [KeyPress(key: .character("`"), flags: [.maskCmdRight, .maskShiftLeft, .maskShiftRight])],
      feature: .appSwitching
    ) { _ in
      if let windowId = WindowManager.main.getFrontmostWindow() {
        let windowTitle = WindowManager.main.getWindowTitle(windowId: windowId) ?? "Window"
        KeybindingAssignmentOverlay.shared.show(forWindow: windowId, windowTitle: windowTitle)
      }
    }

    kb.register([KeyPress(key: .character("/"), flags: .maskCmdRight)], feature: .clickHints) { _ in
      OverlayManager.shared.showHintOverlay()
    }

    kb.register([KeyPress(key: .character("J"), flags: .maskAlphaShift)]) { _ in
      Scrolling.shared.smoothScroll(-120)
    }

    kb.register([KeyPress(key: .character("K"), flags: .maskAlphaShift)]) { _ in
      Scrolling.shared.smoothScroll(120)
    }

    Snippets.registerDates(in: kb)

    kb.register([KeyPress(key: .named(.upArrow), flags: .maskAlphaShift)]) { _ in
      WindowManager.main.moveFrontmostWindow(direction: .up)
    }
    kb.register([KeyPress(key: .named(.downArrow), flags: .maskAlphaShift)]) { _ in
      WindowManager.main.moveFrontmostWindow(direction: .down)
    }
    kb.register([KeyPress(key: .named(.leftArrow), flags: .maskAlphaShift)]) { _ in
      WindowManager.main.moveFrontmostWindow(direction: .left)
    }
    kb.register([KeyPress(key: .named(.rightArrow), flags: .maskAlphaShift)]) { _ in
      WindowManager.main.moveFrontmostWindow(direction: .right)
    }

    kb.register(
      [KeyPress(key: .named(.rightArrow), flags: [.maskAlphaShift, .maskShiftLeft, .maskShiftRight])]
    ) { _ in
      WindowManager.main.resizeFrontmostWindow(direction: .right)
    }
    kb.register(
      [KeyPress(key: .named(.leftArrow), flags: [.maskAlphaShift, .maskShiftLeft, .maskShiftRight])]
    ) { _ in
      WindowManager.main.resizeFrontmostWindow(direction: .left)
    }
    kb.register(
      [KeyPress(key: .named(.downArrow), flags: [.maskAlphaShift, .maskShiftLeft, .maskShiftRight])]
    ) { _ in
      WindowManager.main.resizeFrontmostWindow(direction: .down)
    }
    kb.register(
      [KeyPress(key: .named(.upArrow), flags: [.maskAlphaShift, .maskShiftLeft, .maskShiftRight])]
    ) { _ in
      WindowManager.main.resizeFrontmostWindow(direction: .up)
    }
  }
}
