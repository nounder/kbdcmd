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

    let seqTdf = [
      KeyPress(key: .character("t")),
      KeyPress(key: .character("d")),
      KeyPress(key: .character("f")),
    ]
    kb.register(seqTdf, feature: .dateSnippets) { seq in
      let df = DateFormatter()
      df.dateFormat = "yyyy-MM-dd"
      Snippets.expandSnippet(for: seq, insert: df.string(from: Date()), into: seq.first?.snippetTarget)
    }

    let seqTds = [
      KeyPress(key: .character("t")),
      KeyPress(key: .character("d")),
      KeyPress(key: .character("s")),
    ]
    kb.register(seqTds, feature: .dateSnippets) { seq in
      let df = DateFormatter()
      df.dateFormat = "yyMMdd"
      Snippets.expandSnippet(for: seq, insert: df.string(from: Date()), into: seq.first?.snippetTarget)
    }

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
