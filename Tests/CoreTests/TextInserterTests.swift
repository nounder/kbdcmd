import AppKit
import Testing

@testable import Core

struct TextInserterTests {
  @Test func ambiguousAccessibilityErrorsRequireRecovery() {
    #expect(TextInserter.DirectInsertionResult(writeStatus: .success) == .inserted)
    #expect(TextInserter.DirectInsertionResult(writeStatus: .attributeUnsupported) == .unsupported)
    #expect(TextInserter.DirectInsertionResult(writeStatus: .notImplemented) == .unsupported)
    #expect(TextInserter.DirectInsertionResult(writeStatus: .cannotComplete) == .failed)
    #expect(TextInserter.DirectInsertionResult(writeStatus: .invalidUIElement) == .failed)

    let target = AXUIElementCreateSystemWide()
    #expect(!TextInserter.completeInsertion("sample", mode: .automatic, directResult: .failed, target: target))
    #expect(!TextInserter.completeInsertion("sample", mode: .automatic, directResult: .unsupported, target: nil))
    #expect(!TextInserter.completeInsertion("sample", mode: .type, directResult: .unsupported, target: target))
  }

  @Test func automaticPasteRecognizesConcealedAndTransientClipboardItems() {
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

    let target = TextInserter.PasteTarget(processID: getpid(), window: nil, element: nil)
    #expect(!TextInserter.paste("sample transcript", into: target, using: pasteboard))
    #expect(pasteboard.changeCount == changeCount)
    #expect(pasteboard.string(forType: .string) == "dummy password")
  }

  @MainActor @Test func explicitPasteRejectsAChangedFrontmostApp() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    try #require(pasteboard.setString("existing text", forType: .string))
    let changeCount = pasteboard.changeCount
    let target = TextInserter.PasteTarget(processID: .max, window: nil, element: nil)

    #expect(!TextInserter.paste("sample transcript", into: target, using: pasteboard))
    #expect(pasteboard.changeCount == changeCount)
    #expect(pasteboard.string(forType: .string) == "existing text")
    #expect(!TextInserter.completeInsertion("sample", mode: .paste, directResult: .failed, target: nil))
  }

  @Test func automaticIsDefaultAndExplicitPreferencesArePreserved() {
    let defaults = UserDefaults.standard
    let key = "dictation.insertMode"
    let existing = defaults.object(forKey: key)
    defer { defaults.set(existing, forKey: key) }

    defaults.removeObject(forKey: key)
    #expect(DictationSettings.insertMode == .automatic)
    for mode in DictationSettings.InsertMode.allCases {
      DictationSettings.insertMode = mode
      #expect(DictationSettings.insertMode == mode)
    }
  }
}
