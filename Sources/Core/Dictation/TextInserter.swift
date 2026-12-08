import AppKit
import Carbon
import Foundation

public enum TextInserter {
  private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
  private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
  @MainActor private static var transcriptChangeCount: Int?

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

  struct Target {
    let processID: pid_t
    let window: AXUIElement
    let element: AXUIElement

    static func capture() -> Self? {
      guard let processID = frontmostProcessID else { return nil }
      let app = AXUIElementCreateApplication(processID)
      // Capture runs on the keyboard event's run loop.
      guard AXUIElementSetMessagingTimeout(app, 0.02) == .success,
        let window = app.get(Ax.focusedWindowAttr),
        let element = app.get(Ax.focusedUIElementAttr),
        let confirmedWindow = app.get(Ax.focusedWindowAttr), CFEqual(window, confirmedWindow),
        AXUIElementSetMessagingTimeout(element, 0.02) == .success,
        processID == frontmostProcessID
      else { return nil }
      return Self(processID: processID, window: window, element: element)
    }

    func isStillFocused() -> Bool {
      guard processID == frontmostProcessID else { return false }
      let app = AXUIElementCreateApplication(processID)
      guard AXUIElementSetMessagingTimeout(app, 0.02) == .success,
        let focusedWindow = app.get(Ax.focusedWindowAttr), CFEqual(window, focusedWindow),
        let focusedElement = app.get(Ax.focusedUIElementAttr), CFEqual(element, focusedElement)
      else { return false }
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
    let target = Target.capture()
    switch mode {
    case .paste:
      _ = try? paste(text, into: target)
    case .type:
      _ = try? insertDirectly(text, into: target)
    }
  }

  static func insertDirectly(
    _ text: String, into target: Target?, secureInputEnabled: () -> Bool = IsSecureEventInputEnabled
  ) throws -> Bool {
    guard !text.isEmpty else { return true }
    try requireNonSecureInput(secureInputEnabled())
    guard let target, target.isStillFocused() else { return false }
    let element = target.element
    guard try isNonSecureField(element) else { return false }
    guard element.get(Ax.enabledAttr) != false else { return false }

    let attribute = kAXSelectedTextAttribute as CFString
    var settable = DarwinBoolean(false)
    guard AXUIElementIsAttributeSettable(element, attribute, &settable) == .success,
      settable.boolValue, target.isStillFocused()
    else { return false }
    try requireNonSecureInput(secureInputEnabled())
    return AXUIElementSetAttributeValue(element, attribute, text as CFString) == .success
  }

  static func hasProtectedClipboardContents(_ items: [NSPasteboardItem]) -> Bool {
    items.contains { $0.types.contains(concealedType) || $0.types.contains(transientType) }
  }

  @MainActor
  static func paste(
    _ text: String, into target: Target?, using pasteboard: NSPasteboard = .general,
    secureInputEnabled: () -> Bool = IsSecureEventInputEnabled
  ) throws -> Bool {
    guard !text.isEmpty else { return true }
    try requireNonSecureInput(secureInputEnabled())
    guard let target, target.processID == frontmostProcessID else { return false }

    let originalChangeCount = pasteboard.changeCount
    let items = pasteboard.pasteboardItems ?? []
    let isGeneralPasteboard = pasteboard.name == NSPasteboard.Name.general
    let isOurTranscript = isGeneralPasteboard && transcriptChangeCount == originalChangeCount
    guard isOurTranscript || !hasProtectedClipboardContents(items) else { return false }
    guard target.isStillFocused() else { return false }
    guard try isNonSecureField(target.element) else { return false }
    guard pasteboard.changeCount == originalChangeCount else { return false }
    try requireNonSecureInput(secureInputEnabled())

    let item = NSPasteboardItem()
    item.setString(text, forType: .string)
    item.setString("", forType: transientType)
    let changeCount = pasteboard.clearContents()
    guard pasteboard.writeObjects([item]) else { return false }
    if isGeneralPasteboard { transcriptChangeCount = changeCount }

    guard target.isStillFocused(), pasteboard.changeCount == changeCount else { return false }
    try requireNonSecureInput(secureInputEnabled())
    do {
      try KeyEmitter.emit(Keystroke(.char("v"), .cmd), to: target.processID)
    } catch {
      return false
    }
    return true
  }

  private static func isNonSecureField(_ element: AXUIElement) throws -> Bool {
    var value: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value)
    return try isNonSecureField(subrole: value as? String, status: status)
  }

  static func isNonSecureField(subrole: String?, status: AXError) throws -> Bool {
    if status == .attributeUnsupported { return true }
    guard status == .success, let subrole else { return false }
    if subrole == kAXSecureTextFieldSubrole { throw InsertionError.secureField }
    return true
  }

  private static func requireNonSecureInput(_ enabled: Bool) throws {
    if enabled { throw InsertionError.secureInput }
  }
}
