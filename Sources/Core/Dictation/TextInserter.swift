import AppKit
import Foundation

public enum TextInserter {
  private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

  // Clipboard paste must run on the main thread for layout-dependent key emission.
  public static func insert(
    _ text: String, mode: DictationSettings.InsertMode = DictationSettings.insertMode
  ) {
    guard !text.isEmpty else { return }
    switch mode {
    case .paste:
      paste(text)
    case .type:
      _ = insertDirectly(text, into: focusedElement())
    }
  }

  static func focusedElement() -> AXUIElement? {
    AXUIElementCreateSystemWide().get(Ax.focusedUIElementAttr)
  }

  static func insertDirectly(_ text: String, into target: AXUIElement?) -> Bool {
    guard let target, target.get(Ax.subroleAttr) != kAXSecureTextFieldSubrole else { return false }

    var settable = DarwinBoolean(false)
    guard AXUIElementIsAttributeSettable(target, Ax.selectedTextAttr.key as CFString, &settable) == .success,
      settable.boolValue, let focused = focusedElement(), CFEqual(target, focused)
    else { return false }

    return target.set(Ax.selectedTextAttr, text)
  }

  private static func paste(_ text: String) {
    let pasteboard = NSPasteboard.general
    let saved = snapshot(pasteboard)

    pasteboard.clearContents()
    let item = NSPasteboardItem()
    item.setString(text, forType: .string)
    item.setString("", forType: transientType)
    pasteboard.writeObjects([item])
    let ourChangeCount = pasteboard.changeCount

    try? KeyEmitter.emit(Keystroke(.char("v"), .cmd))
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
      restore(saved, to: pasteboard, ifChangeCountIs: ourChangeCount)
    }
  }

  private static func snapshot(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
    (pasteboard.pasteboardItems ?? []).map { item in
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
