import Carbon
import CoreGraphics
import Testing

@testable import Core

struct EmergencyQuitShortcutTests {
  @Test func quitRequiresRightCommandSlashAndQ() {
    let q = Int64(kVK_ANSI_Q)

    #expect(EmergencyQuitShortcut.matches(keyCode: q, flags: .maskCmdRight, slashIsDown: true))
    #expect(!EmergencyQuitShortcut.matches(keyCode: q, flags: .maskCmdRight, slashIsDown: false))
    #expect(!EmergencyQuitShortcut.matches(keyCode: q, flags: .maskCmdLeft, slashIsDown: true))
    #expect(!EmergencyQuitShortcut.matches(keyCode: Int64(kVK_ANSI_Slash), flags: .maskCmdRight, slashIsDown: true))
  }

  @Test func existingOptionEscapeShortcutStillWorks() {
    let escape = Int64(kVK_Escape)

    #expect(EmergencyQuitShortcut.matches(keyCode: escape, flags: [.maskCmdRight, .maskAlternate], slashIsDown: false))
    #expect(!EmergencyQuitShortcut.matches(keyCode: escape, flags: .maskCmdRight, slashIsDown: false))
  }
}
