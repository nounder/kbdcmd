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
    _ text: String, into target: Target?, mode: DictationSettings.InsertMode,
    using pasteboard: NSPasteboard? = nil, secureInputEnabled: () -> Bool = IsSecureEventInputEnabled,
    formatting: DictationFormatting? = nil, replacing trigger: String? = nil
  ) throws -> Bool {
    let destination = target.flatMap { target -> Destination? in
      guard target.processID == frontmostProcessID else { return nil }
      let element = target.element
      var destination = Destination(
        isFocused: { target.isStillFocused() },
        isNonSecure: { try isNonSecureField(element) },
        selectedRange: { element.get(Ax.selectedTextRangeAttr) },
        characterCount: { element.get(Ax.numberOfCharactersAttr) },
        read: { readText(in: element, range: $0) })
      switch mode {
      case .paste:
        guard let pasteKey = Keystroke.Key.char("v").keyCode else { return nil }
        destination.sendPaste = { try KeyEmitter.emit(Keystroke(.code(pasteKey), .cmd), to: target.processID) }
        destination.deleteBackward = {
          KeyboardSimulator.simulateKeyPress(keyCode: CGKeyCode(Key.Named.delete.rawValue), flags: [], to: target.processID)
        }
      case .type:
        let attribute = kAXSelectedTextAttribute as CFString
        destination.canReplaceSelection = {
          var settable = DarwinBoolean(false)
          return element.get(Ax.enabledAttr) != false
            && AXUIElementIsAttributeSettable(element, attribute, &settable) == .success && settable.boolValue
        }
        destination.selectTrigger = { selectTrigger($0, in: target) }
        destination.replaceSelection = { AXUIElementSetAttributeValue(element, attribute, $0 as CFString) == .success }
      }
      return destination
    }
    return try insert(text, to: destination, mode: mode, using: pasteboard, secureInputEnabled: secureInputEnabled,
      formatting: formatting, replacing: trigger)
  }

  private static func readText(in element: AXUIElement, range: NSRange) -> String? {
    var value: CFTypeRef?
    guard let parameter = Ax.selectedTextRangeAttr.setter(range),
      AXUIElementCopyParameterizedAttributeValue(
        element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &value) == .success
    else { return nil }
    return value as? String
  }

  // AX writes can overtake posted backspaces. Select only the verified trigger
  // so the direct insertion replaces it in a single edit.
  private static func selectTrigger(_ trigger: String, in target: Target) -> Bool {
    let element = target.element
    guard let caret = element.get(Ax.selectedTextRangeAttr) else { return false }
    let range = triggerRange(trigger, before: caret) { readText(in: element, range: $0) }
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

  struct Destination {
    let isFocused: () -> Bool
    let isNonSecure: () throws -> Bool
    var sendPaste: (() throws -> Void)?
    var deleteBackward: (() -> Bool)?
    var canReplaceSelection: () -> Bool = { true }
    var selectTrigger: ((String) -> Bool)?
    var replaceSelection: ((String) -> Bool)?
    var selectedRange: () -> NSRange? = { nil }
    var characterCount: () -> Int? = { nil }
    var read: (NSRange) -> String? = { _ in nil }
  }

  @MainActor
  static func insert(
    _ text: String, to destination: Destination?, mode: DictationSettings.InsertMode, using pasteboard: NSPasteboard?,
    secureInputEnabled: () -> Bool, formatting: DictationFormatting? = nil, replacing trigger: String? = nil
  ) throws -> Bool {
    guard !text.isEmpty else { return true }
    try requireNonSecureInput(secureInputEnabled())
    guard let destination else { return false }
    let clipboard: NSPasteboard? = mode == .paste ? (pasteboard ?? .general) : nil
    let originalChangeCount = clipboard?.changeCount
    if let clipboard, hasProtectedClipboardContents(clipboard.pasteboardItems ?? []) {
      throw InsertionError.protectedClipboard
    }
    guard destination.isFocused(), try destination.isNonSecure() else { return false }

    // Only dictate into the original selection. Date snippets always replace
    // their verified trigger literally, without reading surrounding text.
    let prepared = trigger == nil ? formatting?.prepare(text) : nil
    var payload = prepared?.text ?? text
    if let dictation = prepared?.formatting, dictation.smartSpacing || dictation.smartCapitalization {
      let range = destination.selectedRange()
      payload = dictation.format(payload, at: range, in: destination)
      try requireNonSecureInput(secureInputEnabled())
      guard destination.isFocused(), try destination.isNonSecure(), destination.selectedRange() == range else { return false }
    }
    switch mode {
    case .type:
      guard let replace = destination.replaceSelection, destination.canReplaceSelection(),
        destination.isFocused() else { return false }
      try requireNonSecureInput(secureInputEnabled())
      if let trigger {
        guard destination.selectTrigger?(trigger) == true, destination.isFocused() else { return false }
        try requireNonSecureInput(secureInputEnabled())
      }
      return replace(payload)
    case .paste:
      guard let clipboard, destination.isFocused(), clipboard.changeCount == originalChangeCount else { return false }
      return try paste(payload, to: destination, using: clipboard,
        secureInputEnabled: secureInputEnabled, replacing: trigger)
    }
  }

  private static func paste(
    _ text: String, to destination: Destination, using pasteboard: NSPasteboard,
    secureInputEnabled: () -> Bool, replacing trigger: String?
  ) throws -> Bool {
    guard let sendPaste = destination.sendPaste, trigger == nil || destination.deleteBackward != nil else { return false }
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
      try sendPaste()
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
