import AppKit
import Testing

@testable import Core

struct TextInserterTests {
  @Test(arguments: ["tdf", "tds"])
  func directInsertionSelectsOnlyTheTriggerBeforeTheCaret(_ trigger: String) {
    let field = "📆 " + trigger + " next" as NSString
    let caret = NSRange(location: 6, length: 0)
    let range = TextInserter.triggerRange(trigger, before: caret) { field.substring(with: $0) }
    #expect(range == NSRange(location: 3, length: 3))
  }

  @Test func directInsertionLeavesUnverifiedTextAlone() {
    let caret = NSRange(location: 3, length: 0)
    #expect(TextInserter.triggerRange("tdf", before: caret) { _ in "tds" } == nil)
    #expect(TextInserter.triggerRange("tdf", before: caret) { _ in nil } == nil)
    for selection in [NSRange(location: 2, length: 0), NSRange(location: 3, length: 1)] {
      #expect(TextInserter.triggerRange("tdf", before: selection) { _ in "tdf" } == nil)
    }
  }

  @MainActor @Test func snippetStopsWhenAnotherAppCopiesDuringDeletion() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var deletions = 0
    let destination = TextInserter.PasteDestination(
      isFocused: { true }, isNonSecure: { true },
      sendPaste: { Issue.record("Pasted another app’s clipboard contents") },
      deleteBackward: {
        deletions += 1
        pasteboard.clearContents()
        return pasteboard.setString("other text", forType: .string)
      })
    let inserted = try TextInserter.paste(
      "2026-12-11", to: destination, using: pasteboard, secureInputEnabled: { false }, replacing: "tdf")
    #expect(!inserted)
    #expect(deletions == 1)
    #expect(pasteboard.string(forType: .string) == "other text")
  }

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
    for status: AXError in [.cannotComplete, .invalidUIElement, .failure, .success] {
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

  @MainActor @Test func clipboardPasteWorksWhenTheFocusedFieldHasNoSubrole() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var payloadAtPaste: String?
    let destination = TextInserter.PasteDestination(
      isFocused: { true },
      isNonSecure: { try TextInserter.isNonSecureField(subrole: nil, status: .noValue) },
      sendPaste: { payloadAtPaste = pasteboard.string(forType: .string) })

    #expect(try TextInserter.paste("sample transcript", to: destination, using: pasteboard, secureInputEnabled: { false }))
    #expect(payloadAtPaste == "sample transcript")
  }

  @MainActor @Test func clipboardPasteLeavesTheClipboardAloneWhenSubroleLookupFails() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    try #require(pasteboard.setString("existing text", forType: .string))
    let changeCount = pasteboard.changeCount
    let destination = TextInserter.PasteDestination(
      isFocused: { true },
      isNonSecure: { try TextInserter.isNonSecureField(subrole: nil, status: .cannotComplete) },
      sendPaste: { Issue.record("Paste was emitted despite the failed Accessibility request") })

    #expect(try !TextInserter.paste("sample transcript", to: destination, using: pasteboard, secureInputEnabled: { false }))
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

    let destination = TextInserter.PasteDestination(
      isFocused: { true },
      isNonSecure: { true },
      sendPaste: { Issue.record("Paste was sent with a protected clipboard item") })
    #expect(throws: TextInserter.InsertionError.protectedClipboard) {
      try TextInserter.paste("sample transcript", to: destination, using: pasteboard, secureInputEnabled: { false })
    }
    #expect(pasteboard.changeCount == changeCount)
    #expect(pasteboard.string(forType: .string) == "dummy password")
  }

  @MainActor @Test func dictationCanReplaceItsOwnTransientClipboardItem() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var pasted: [String] = []
    let destination = TextInserter.PasteDestination(
      isFocused: { true },
      isNonSecure: { true },
      sendPaste: { pasted.append(pasteboard.string(forType: .string) ?? "") })

    #expect(try TextInserter.paste("first transcript", to: destination, using: pasteboard, secureInputEnabled: { false }))
    #expect(try TextInserter.paste("second transcript", to: destination, using: pasteboard, secureInputEnabled: { false }))
    #expect(pasted == ["first transcript", "second transcript"])
  }

  @MainActor @Test func bothInsertionModesRejectAChangedFrontmostApp() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    try #require(pasteboard.setString("existing text", forType: .string))
    let changeCount = pasteboard.changeCount
    let placeholder = AXUIElementCreateSystemWide()
    let target = TextInserter.Target(processID: .max, window: placeholder, element: placeholder)

    #expect(try !TextInserter.insertDirectly("sample transcript", into: target, secureInputEnabled: { false }))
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
