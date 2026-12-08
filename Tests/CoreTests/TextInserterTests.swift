import AppKit
import Testing

@testable import Core

struct TextInserterTests {
  @Test func directInsertionRequiresAFocusedField() throws {
    #expect(try !TextInserter.insertDirectly("sample", into: nil, secureInputEnabled: { false }))
    #expect(try TextInserter.insertDirectly("", into: nil))
  }

  @Test func secureFieldsSurfaceAnInsertionError() throws {
    #expect(throws: TextInserter.InsertionError.secureField) {
      try TextInserter.isNonSecureField(subrole: kAXSecureTextFieldSubrole, status: .success)
    }
    #expect(try TextInserter.isNonSecureField(subrole: nil, status: .attributeUnsupported))
  }

  @Test func failedSubroleReadsDoNotAuthorizeInsertion() throws {
    for status: AXError in [.cannotComplete, .invalidUIElement, .noValue, .failure, .success] {
      #expect(try !TextInserter.isNonSecureField(subrole: nil, status: status))
    }
    #expect(try TextInserter.isNonSecureField(subrole: "AXSearchField", status: .success))
  }

  @Test func secureKeyboardInputBlocksDirectInsertion() throws {
    #expect(throws: TextInserter.InsertionError.secureInput) {
      try TextInserter.insertDirectly("sample transcript", into: nil, secureInputEnabled: { true })
    }
  }

  @Test func directInsertionRejectsAChangedFrontmostApp() throws {
    let placeholder = AXUIElementCreateSystemWide()
    let target = TextInserter.Target(processID: .max, window: placeholder, element: placeholder)
    #expect(try !TextInserter.insertDirectly("sample transcript", into: target, secureInputEnabled: { false }))
  }

  @MainActor @Test func secureKeyboardInputBlocksClipboardInsertion() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    try #require(pasteboard.setString("existing text", forType: .string))
    let changeCount = pasteboard.changeCount

    #expect(throws: TextInserter.InsertionError.secureInput) {
      try TextInserter.paste("sample transcript", into: nil, using: pasteboard, secureInputEnabled: { true })
    }
    #expect(pasteboard.changeCount == changeCount)
    #expect(pasteboard.string(forType: .string) == "existing text")
  }

  @Test func pasteRecognizesConcealedAndTransientClipboardItems() {
    let plain = NSPasteboardItem()
    plain.setString("sample", forType: .string)
    #expect(!TextInserter.hasProtectedClipboardContents([plain]))

    for marker in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] {
      let protectedItem = NSPasteboardItem()
      protectedItem.setString("", forType: NSPasteboard.PasteboardType(marker))
      #expect(TextInserter.hasProtectedClipboardContents([plain, protectedItem]))
    }
  }

  @MainActor @Test func explicitPastePreservesProtectedClipboard() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let item = NSPasteboardItem()
    item.setString("dummy password", forType: .string)
    item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    try #require(pasteboard.writeObjects([item]))
    let changeCount = pasteboard.changeCount

    let placeholder = AXUIElementCreateSystemWide()
    let target = TextInserter.Target(
      processID: TextInserter.frontmostProcessID ?? getpid(), window: placeholder, element: placeholder)
    #expect(try !TextInserter.paste("sample transcript", into: target, using: pasteboard, secureInputEnabled: { false }))
    #expect(pasteboard.changeCount == changeCount)
    #expect(pasteboard.string(forType: .string) == "dummy password")
  }

  @MainActor @Test func bothInsertionModesRejectAChangedFrontmostApp() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    try #require(pasteboard.setString("existing text", forType: .string))
    let changeCount = pasteboard.changeCount
    let placeholder = AXUIElementCreateSystemWide()
    let target = TextInserter.Target(processID: .max, window: placeholder, element: placeholder)

    #expect(try !TextInserter.insertDirectly("sample transcript", into: target))
    #expect(try !TextInserter.paste("sample transcript", into: target, using: pasteboard, secureInputEnabled: { false }))
    #expect(try !TextInserter.paste("sample transcript", into: nil, using: pasteboard, secureInputEnabled: { false }))
    #expect(pasteboard.changeCount == changeCount)
    #expect(pasteboard.string(forType: .string) == "existing text")
  }

  @Test func clipboardPasteIsDefaultAndExplicitPreferencesArePreserved() {
    let defaults = UserDefaults.standard
    let key = "dictation.insertMode"
    let existing = defaults.object(forKey: key)
    defer { defaults.set(existing, forKey: key) }

    defaults.removeObject(forKey: key)
    #expect(DictationSettings.insertMode == .paste)
    defaults.set("automatic", forKey: key)
    #expect(DictationSettings.insertMode == .paste)
    #expect(DictationSettings.InsertMode.allCases == [.paste, .type])
    for mode in DictationSettings.InsertMode.allCases {
      DictationSettings.insertMode = mode
      #expect(DictationSettings.insertMode == mode)
    }
  }
}
