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

  @Test func directInsertionIsDefaultAndSavedPasteMapsToManualCopy() {
    let defaults = UserDefaults.standard
    let key = "dictation.insertMode"
    let existing = defaults.object(forKey: key)
    defer { defaults.set(existing, forKey: key) }

    defaults.removeObject(forKey: key)
    #expect(DictationSettings.insertMode == .type)
    defaults.set("automatic", forKey: key)
    #expect(DictationSettings.insertMode == .type)
    defaults.set("paste", forKey: key)
    #expect(DictationSettings.insertMode == .paste)
    #expect(DictationSettings.insertMode.label == "Copy manually")
    for mode in DictationSettings.InsertMode.allCases {
      DictationSettings.insertMode = mode
      #expect(DictationSettings.insertMode == mode)
    }
  }
}
