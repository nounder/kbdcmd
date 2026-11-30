import AppKit
import Foundation

public enum TextInserter {
  private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
  private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

  enum DirectInsertionResult: Equatable {
    case inserted
    case unsupported
    case failed

    init(writeStatus: AXError) {
      switch writeStatus {
      case .success: self = .inserted
      case .attributeUnsupported, .notImplemented: self = .unsupported
      // A messaging error can arrive after the app has already inserted text.
      default: self = .failed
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
  public static func insert(
    _ text: String, mode: DictationSettings.InsertMode = DictationSettings.insertMode
  ) {
    guard !text.isEmpty else { return }
    let target = mode == .paste ? nil : focusedElement()
    let pasteTarget = mode == .paste ? PasteTarget.capture(for: frontmostProcessID) : nil
    let directResult = insertDirectly(text, into: target)
    _ = completeInsertion(text, mode: mode, directResult: directResult, target: target, pasteTarget: pasteTarget)
  }

  static func focusedElement() -> AXUIElement? {
    AXUIElementCreateSystemWide().get(Ax.focusedUIElementAttr)
  }

  static func insertDirectly(_ text: String, into target: AXUIElement?) -> DirectInsertionResult {
    guard !text.isEmpty, let target, isFocused(target),
      target.get(Ax.subroleAttr) != kAXSecureTextFieldSubrole,
      target.get(Ax.enabledAttr) != false
    else { return .failed }

    let attribute = kAXSelectedTextAttribute as CFString
    var settable = DarwinBoolean(false)
    switch AXUIElementIsAttributeSettable(target, attribute, &settable) {
    case .success where settable.boolValue:
      guard isFocused(target) else { return .failed }
      return DirectInsertionResult(writeStatus: AXUIElementSetAttributeValue(target, attribute, text as CFString))
    case .success, .attributeUnsupported, .notImplemented, .noValue:
      return .unsupported
    default:
      return .failed
    }
  }

  static func completeInsertion(
    _ text: String, mode: DictationSettings.InsertMode,
    directResult: DirectInsertionResult, target: AXUIElement?, pasteTarget: PasteTarget? = nil
  ) -> Bool {
    guard !text.isEmpty else { return true }
    if mode == .paste {
      guard let pasteTarget else { return false }
      return paste(text, into: pasteTarget)
    }
    if directResult == .inserted { return true }
    guard mode == .automatic, directResult == .unsupported, let target else { return false }

    guard let role = target.get(Ax.roleAttr),
      [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role),
      target.get(Ax.subroleAttr) != kAXSecureTextFieldSubrole,
      target.get(Ax.enabledAttr) != false
    else { return false }
    var processID: pid_t = 0
    guard AXUIElementGetPid(target, &processID) == .success, processID > 0 else { return false }
    return paste(text, into: PasteTarget(processID: processID, window: nil, element: target))
  }

  private static func isFocused(_ target: AXUIElement) -> Bool {
    guard let focused = focusedElement() else { return false }
    return CFEqual(target, focused)
  }

  static func hasProtectedClipboardContents(_ items: [NSPasteboardItem]) -> Bool {
    items.contains { $0.types.contains(concealedType) || $0.types.contains(transientType) }
  }

  static func paste(
    _ text: String, into target: PasteTarget, using pasteboard: NSPasteboard = .general
  ) -> Bool {
    let originalChangeCount = pasteboard.changeCount
    let items = pasteboard.pasteboardItems ?? []
    guard !hasProtectedClipboardContents(items), target.processID == frontmostProcessID else { return false }
    let saved = snapshot(items)
    guard target.isStillFocused(), pasteboard.changeCount == originalChangeCount else { return false }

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
