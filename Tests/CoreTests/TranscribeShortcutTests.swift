import Carbon
import CoreGraphics
import Foundation
import Testing

@testable import Core

struct TranscribeShortcutTests {
  @Test func meetingShortcutClaimsFnMUntilTheKeyIsReleased() throws {
    let shortcut = try #require(KeyListener.meetingTranscriptShortcut)
    let m = UInt16(kVK_ANSI_M)
    var input = TranscribeShortcutInput()
    #expect(input.keyDown(m, flags: [], isRepeat: false, shortcut: shortcut) == .ignored)
    #expect(input.keyDown(m, flags: [.maskSecondaryFn, .maskShift], isRepeat: false, shortcut: shortcut) == .ignored)
    #expect(input.keyDown(m, flags: .maskSecondaryFn, isRepeat: false, shortcut: shortcut) == .pressed)
    #expect(input.keyDown(m, flags: [], isRepeat: true, shortcut: shortcut) == .repeatPress)
    #expect(input.keyUp(m) == .released)
  }

  private let space: UInt16 = 49

  @Test func storedShortcutsRoundTrip() throws {
    let custom = try #require(TranscribeShortcut(keyCode: space, flags: .maskAlternate, keyName: "Space"))
    for shortcut in [TranscribeShortcut.fn, custom] {
      let data = try JSONEncoder().encode(shortcut)
      #expect(try JSONDecoder().decode(TranscribeShortcut.self, from: data) == shortcut)
    }
  }

  @Test func invalidSavedShortcutFallsBackToFn() {
    let defaults = UserDefaults.standard
    let key = "dictation.transcribeShortcut"
    let previous = defaults.object(forKey: key)
    defer { defaults.set(previous, forKey: key) }
    defaults.set(Data(#"{"keyCode":49,"modifierMask":0,"keyName":"Space"}"#.utf8), forKey: key)
    #expect(DictationSettings.transcribeShortcut == .fn)
  }

  @Test func matchesOnlyConfiguredModifiersAndKey() throws {
    let shortcut = try #require(TranscribeShortcut(keyCode: space, flags: .maskAlternate, keyName: "Space"))
    #expect(shortcut.matches(keyCode: space, flags: [.maskAlternate, .maskAlphaShift, .maskOptionLeft]))
    #expect(!shortcut.matches(keyCode: space, flags: [.maskAlternate, .maskShift]))
    #expect(!shortcut.matches(keyCode: space, flags: []))
    #expect(!shortcut.matches(keyCode: 48, flags: .maskAlternate))
  }

  @Test func modifierReleaseFinishesTheGestureAndStillConsumesTheKeyUp() throws {
    let shortcut = try #require(TranscribeShortcut(keyCode: space, flags: .maskAlternate, keyName: "Space"))
    var input = TranscribeShortcutInput()
    #expect(input.keyDown(space, flags: .maskAlternate, isRepeat: true, shortcut: shortcut) == .ignored)
    #expect(input.keyDown(space, flags: .maskAlternate, isRepeat: false, shortcut: shortcut) == .pressed)
    #expect(input.keyDown(space, flags: .maskAlternate, isRepeat: true, shortcut: shortcut) == .repeatPress)
    let releasedOnModifierChange = input.modifiersChanged([])
    let releasedAgain = input.modifiersChanged([])
    #expect(releasedOnModifierChange)
    #expect(!releasedAgain)
    #expect(input.keyDown(space, flags: [], isRepeat: true, shortcut: shortcut) == .repeatPress)
    #expect(input.keyUp(space) == .alreadyReleased)
    #expect(input.keyDown(space, flags: .maskAlternate, isRepeat: false, shortcut: shortcut) == .pressed)
    #expect(input.keyUp(space) == .released)
    let releasedAfterKeyUp = input.modifiersChanged([])
    #expect(!releasedAfterKeyUp)
  }
}
