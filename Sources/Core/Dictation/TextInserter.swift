import AppKit
import Carbon
import Foundation

public enum TextInserter {
  private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
  private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

  enum InsertionError: LocalizedError {
    case secureField
    case secureInput

    var errorDescription: String? {
      switch self {
      case .secureField: return "Kbdcmd doesn’t insert dictation into secure text fields."
      case .secureInput: return "Secure keyboard input is active. Finish entering sensitive text and try again."
      }
    }
  }

  struct PasteTarget {
    let processID: pid_t
    let window: AXUIElement?
    let element: AXUIElement?

    static func capture(for processID: pid_t?) -> Self? {
      guard let processID, processID == frontmostProcessID else { return nil }
      let app = AXUIElementCreateApplication(processID)
      let window = app.get(Ax.focusedWindowAttr)
      let element = focusedElement()
      guard processID == frontmostProcessID else { return nil }
      return Self(processID: processID, window: window, element: element)
    }

    func isStillFocused() -> Bool {
      guard processID == frontmostProcessID else { return false }
      if let window {
        let app = AXUIElementCreateApplication(processID)
        guard let focusedWindow = app.get(Ax.focusedWindowAttr), CFEqual(window, focusedWindow) else {
          return false
        }
      }
      if let element, !isFocused(element) { return false }
      return processID == frontmostProcessID
    }
  }

  static var frontmostProcessID: pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

  // Clipboard paste must run on the main thread for layout-dependent key emission.
  @MainActor
  public static func insert(
    _ text: String, mode: DictationSettings.InsertMode = DictationSettings.insertMode
  ) {
    guard !text.isEmpty else { return }
    switch mode {
    case .paste:
      _ = try? paste(text, into: PasteTarget.capture(for: frontmostProcessID))
    case .type:
      _ = try? insertDirectly(text, into: focusedElement())
    }
  }

  static func focusedElement() -> AXUIElement? {
    AXUIElementCreateSystemWide().get(Ax.focusedUIElementAttr)
  }

  static func insertDirectly(_ text: String, into target: AXUIElement?) throws -> Bool {
    guard !text.isEmpty else { return true }
    guard let target, isFocused(target) else { return false }
    try requireNonSecureField(target.get(Ax.subroleAttr))
    guard target.get(Ax.enabledAttr) != false else { return false }

    let attribute = kAXSelectedTextAttribute as CFString
    var settable = DarwinBoolean(false)
    guard AXUIElementIsAttributeSettable(target, attribute, &settable) == .success,
      settable.boolValue, isFocused(target)
    else { return false }
    return AXUIElementSetAttributeValue(target, attribute, text as CFString) == .success
  }

  private static func isFocused(_ target: AXUIElement) -> Bool {
    guard let focused = focusedElement() else { return false }
    return CFEqual(target, focused)
  }

  static func hasProtectedClipboardContents(_ items: [NSPasteboardItem]) -> Bool {
    items.contains { $0.types.contains(concealedType) || $0.types.contains(transientType) }
  }

  @MainActor
  static func paste(
    _ text: String, into target: PasteTarget?, using pasteboard: NSPasteboard = .general,
    secureInputEnabled: () -> Bool = IsSecureEventInputEnabled
  ) throws -> Bool {
    guard !text.isEmpty else { return true }
    try requireNonSecureInput(secureInputEnabled())
    guard let target, target.processID == frontmostProcessID else { return false }
    let focusedTarget = PasteTarget(
      processID: target.processID, window: target.window, element: target.element ?? focusedElement())
    try requireNonSecureField(focusedTarget.element?.get(Ax.subroleAttr))

    let originalChangeCount = pasteboard.changeCount
    let items = pasteboard.pasteboardItems ?? []
    guard !hasProtectedClipboardContents(items) else { return false }
    let saved = snapshot(items)
    guard focusedTarget.isStillFocused(), pasteboard.changeCount == originalChangeCount else { return false }
    try requireNonSecureInput(secureInputEnabled())

    let clearedChangeCount = pasteboard.clearContents()
    let item = NSPasteboardItem()
    item.setString(text, forType: .string)
    item.setString("", forType: transientType)
    guard pasteboard.writeObjects([item]) else {
      restore(saved, to: pasteboard, ifChangeCountIs: clearedChangeCount)
      return false
    }
    let ourChangeCount = pasteboard.changeCount

    do {
      try KeyEmitter.emit(Keystroke(.char("v"), .cmd), to: target.processID)
    } catch {
      restore(saved, to: pasteboard, ifChangeCountIs: ourChangeCount)
      return false
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
      restore(saved, to: pasteboard, ifChangeCountIs: ourChangeCount)
    }
    return true
  }

  static func requireNonSecureField(_ subrole: String?) throws {
    if subrole == kAXSecureTextFieldSubrole { throw InsertionError.secureField }
  }

  private static func requireNonSecureInput(_ enabled: Bool) throws {
    if enabled { throw InsertionError.secureInput }
  }

  private static func snapshot(_ items: [NSPasteboardItem]) -> [[NSPasteboard.PasteboardType: Data]] {
    items.map { item in
      var entry: [NSPasteboard.PasteboardType: Data] = [:]
      for type in item.types {
        if let data = item.data(forType: type) {
          entry[type] = data
        }
      }
      return entry
    }
  }

  private static func restore(
    _ saved: [[NSPasteboard.PasteboardType: Data]],
    to pasteboard: NSPasteboard,
    ifChangeCountIs expected: Int
  ) {
    guard pasteboard.changeCount == expected else { return }
    pasteboard.clearContents()
    guard !saved.isEmpty else { return }
    let items = saved.map { entry -> NSPasteboardItem in
      let item = NSPasteboardItem()
      for (type, data) in entry {
        item.setData(data, forType: type)
      }
      return item
    }
    pasteboard.writeObjects(items)
  }
}
