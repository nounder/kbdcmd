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
