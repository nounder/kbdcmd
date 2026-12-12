import AppKit
import Carbon
import Foundation

public enum TextInserter {
  private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
  private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
  private static let dictationTranscriptType = NSPasteboard.PasteboardType("org.libred.kbdcmd.dictation-transcript")

  enum InsertionError: LocalizedError {
    case secureField
    case secureInput
    case protectedClipboard

    var errorDescription: String? {
      switch self {
      case .secureField: return "Kbdcmd doesn’t insert dictation into secure text fields."
      case .secureInput: return "Secure keyboard input is active. Finish entering sensitive text and try again."
      case .protectedClipboard: return "The clipboard contains a protected item. Choose Copy transcript to replace it."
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
    _ = try? insert(text, into: Target.capture(), mode: mode)
  }

  @MainActor
  static func insert(
    _ text: String, into target: Target?, mode: DictationSettings.InsertMode, replacing trigger: String? = nil
  ) throws -> Bool {
    switch mode {
    case .paste:
      return try paste(text, into: target, replacing: trigger)
    case .type:
      return try insertDirectly(text, into: target, replacing: trigger)
    }
  }

  static func insertDirectly(
    _ text: String, into target: Target?, secureInputEnabled: () -> Bool = IsSecureEventInputEnabled,
    replacing trigger: String? = nil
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
    if let trigger {
      guard selectTrigger(trigger, in: target), target.isStillFocused() else { return false }
      try requireNonSecureInput(secureInputEnabled())
    }
    return AXUIElementSetAttributeValue(element, attribute, text as CFString) == .success
  }

  // AX writes can overtake posted backspaces. Select only the verified trigger
  // so the direct insertion replaces it in a single edit.
  private static func selectTrigger(_ trigger: String, in target: Target) -> Bool {
    let element = target.element
    guard let caret = element.get(Ax.selectedTextRangeAttr) else { return false }
    let range = triggerRange(trigger, before: caret) { range in
      var value: CFTypeRef?
      guard let parameter = Ax.selectedTextRangeAttr.setter(range),
        AXUIElementCopyParameterizedAttributeValue(
          element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &value) == .success
      else { return nil }
      return value as? String
    }
    guard let range, target.isStillFocused(),
      element.get(Ax.selectedTextRangeAttr) == caret,
      element.set(Ax.selectedTextRangeAttr, range)
    else { return false }
    return element.get(Ax.selectedTextRangeAttr) == range
  }

  static func triggerRange(
    _ trigger: String, before caret: NSRange, read: (NSRange) -> String?
  ) -> NSRange? {
    let length = trigger.utf16.count
    guard length > 0, caret.length == 0, caret.location != NSNotFound, caret.location >= length else { return nil }
    let range = NSRange(location: caret.location - length, length: length)
    return read(range)?.lowercased() == trigger ? range : nil
  }

  static func hasProtectedClipboardContents(_ items: [NSPasteboardItem]) -> Bool {
    items.contains { item in
      item.types.contains(concealedType)
        || (item.types.contains(transientType) && !item.types.contains(dictationTranscriptType))
    }
  }

  struct PasteDestination {
    let isFocused: () -> Bool
    let isNonSecure: () throws -> Bool
    let sendPaste: () throws -> Void
    var deleteBackward: (() -> Bool)?
  }

  @MainActor
  static func paste(
    _ text: String, into target: Target?, using pasteboard: NSPasteboard = .general,
    secureInputEnabled: () -> Bool = IsSecureEventInputEnabled, replacing trigger: String? = nil
  ) throws -> Bool {
    let destination = target.flatMap { target -> PasteDestination? in
      guard target.processID == frontmostProcessID,
        let pasteKey = Keystroke.Key.char("v").keyCode
      else { return nil }
      return PasteDestination(
        isFocused: { target.isStillFocused() },
        isNonSecure: { try isNonSecureField(target.element) },
        sendPaste: { try KeyEmitter.emit(Keystroke(.code(pasteKey), .cmd), to: target.processID) },
        deleteBackward: {
          KeyboardSimulator.simulateKeyPress(keyCode: CGKeyCode(Key.Named.delete.rawValue), flags: [], to: target.processID)
        })
    }
    return try paste(
      text, to: destination, using: pasteboard, secureInputEnabled: secureInputEnabled, replacing: trigger)
  }

  @MainActor
  static func paste(
    _ text: String, to destination: PasteDestination?, using pasteboard: NSPasteboard,
    secureInputEnabled: () -> Bool, replacing trigger: String? = nil
  ) throws -> Bool {
    guard !text.isEmpty else { return true }
    try requireNonSecureInput(secureInputEnabled())
    guard let destination, trigger == nil || destination.deleteBackward != nil else { return false }

    let originalChangeCount = pasteboard.changeCount
    let items = pasteboard.pasteboardItems ?? []
    guard !hasProtectedClipboardContents(items) else { throw InsertionError.protectedClipboard }
    guard destination.isFocused(), try destination.isNonSecure() else { return false }
    guard pasteboard.changeCount == originalChangeCount else { return false }
    try requireNonSecureInput(secureInputEnabled())

    let item = NSPasteboardItem()
    item.setString(text, forType: .string)
    item.setString("", forType: transientType)
    item.setString("", forType: dictationTranscriptType)
    let changeCount = pasteboard.clearContents()
    guard pasteboard.writeObjects([item]) else { return false }
    // Queue backspaces and Command-V to the same process, only once the paste is ready.
    if let trigger, let deleteBackward = destination.deleteBackward {
      for _ in trigger {
        guard destination.isFocused(), pasteboard.changeCount == changeCount else { return false }
        try requireNonSecureInput(secureInputEnabled())
        guard deleteBackward() else { return false }
      }
    }
    guard destination.isFocused(), pasteboard.changeCount == changeCount else { return false }
    try requireNonSecureInput(secureInputEnabled())
    do {
      try destination.sendPaste()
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
    // A provider can report an absent subrole on a normal field.
    if status == .attributeUnsupported || status == .noValue { return subrole == nil }
    guard status == .success, let subrole else { return false }
    if subrole == kAXSecureTextFieldSubrole { throw InsertionError.secureField }
    return true
  }

  private static func requireNonSecureInput(_ enabled: Bool) throws {
    if enabled { throw InsertionError.secureInput }
  }
}
