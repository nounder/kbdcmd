import CoreGraphics
import Foundation
import Testing

@testable import Core

struct ShortcutFeatureTests {
  private enum Match {
    case complete, partial, none
  }

  @MainActor @Test func togglesApplyToBuiltInShortcutsAndSavedAssignments() throws {
    let features: [ShortcutFeature] = [.appSwitching, .clickHints, .dateSnippets]
    let defaults = UserDefaults.standard
    let savedPreferences = features.map { defaults.object(forKey: $0.rawValue) }
    defer {
      for (feature, savedPreference) in zip(features, savedPreferences) {
        defaults.set(savedPreference, forKey: feature.rawValue)
      }
    }
    for feature in features {
      defaults.removeObject(forKey: feature.rawValue)
      #expect(feature.isEnabled)
    }

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let savedBindings = KeybindingsFile(
      version: 1, items: [KeybindingItem(letter: "A", appPath: "/Applications/Example.app", windowId: nil)]
    )
    try JSONEncoder().encode(savedBindings).write(to: directory.appendingPathComponent("keys.json"))
    let keybindings = Keybindings(configDirectory: directory)
    DaemonRuntime.registerDefaultKeybindings(in: keybindings)

    func match(_ shortcut: [KeyPress]) -> Match {
      switch keybindings.matchSequence(shortcut) {
      case .complete: return .complete
      case .partial: return .partial
      case .noMatch: return .none
      }
    }

    let appShortcut = [KeyPress(key: .character("a"), flags: .maskCmdRight)]
    let assignment = [KeyPress(key: .character("`"), flags: .maskCmdRight)]
    let hints = [KeyPress(key: .character("/"), flags: .maskCmdRight)]
    let dates = "tdf".map { KeyPress(key: .character($0)) }
    let capsLock = [KeyPress(key: .named(.rightArrow), flags: .maskAlphaShift)]

    for shortcut in [appShortcut, assignment, hints, dates, capsLock] {
      #expect(match(shortcut) == .complete)
    }
    let datePrefix = Array(dates.prefix(1))
    #expect(match(datePrefix) == .partial)

    ShortcutFeature.appSwitching.isEnabled = false
    #expect(defaults.object(forKey: ShortcutFeature.appSwitching.rawValue) as? Bool == false)
    #expect(match(appShortcut) == .none)
    #expect(match(assignment) == .none)
    #expect(match(hints) == .complete)
    #expect(match([KeyPress(key: .character("t"), flags: .maskCmdRight)]) == .none)

    ShortcutFeature.clickHints.isEnabled = false
    #expect(match(hints) == .none)

    ShortcutFeature.dateSnippets.isEnabled = false
    #expect(match(datePrefix) == .none)
    #expect(match(dates) == .none)
    #expect(match(capsLock) == .complete)

    ShortcutFeature.appSwitching.isEnabled = true
    #expect(match(appShortcut) == .complete)
    #expect(match(hints) == .none)

    let newAppShortcut = [KeyPress(key: .character("b"), flags: .maskCmdRight)]
    keybindings.assignAppKeybinding(character: "B", appPath: "/Applications/Example.app")
    #expect(match(appShortcut) == .none)
    #expect(match(newAppShortcut) == .complete)

    keybindings.removeKeybinding(forLetter: "B")
    #expect(match(newAppShortcut) == .none)

    let unicodeShortcut = [KeyPress(key: .character("ß"), flags: .maskCmdRight)]
    keybindings.assignAppKeybinding(character: "ß", appPath: "/Applications/Example.app")
    #expect(match(unicodeShortcut) == .complete)
    let reloaded = Keybindings(configDirectory: directory)
    if case .complete = reloaded.matchSequence(unicodeShortcut) {
      #expect(reloaded.getAppKeybindings()["ß"] == "/Applications/Example.app")
    } else {
      Issue.record("Expected the Unicode shortcut to survive reloading")
    }

    let invalidSequence = [
      KeyPress(key: .character("X")),
      KeyPress(key: .character("Y"), flags: [.maskShiftLeft, .maskShiftRight]),
    ]
    keybindings.register(invalidSequence) { _ in }
    #expect(match(Array(invalidSequence.prefix(1))) == .none)
  }

  @Test func invalidLayoutKeyCodesAreRejected() throws {
    let event = try #require(CGEvent(source: nil))
    #expect(KeyListener.keyCodeToString(keyCode: -1, event: event) == nil)
    #expect(KeyListener.keyCodeToString(keyCode: Int.max, event: event) == nil)
  }

  @MainActor @Test func appShortcutMatchesAfterPartialDateSnippet() throws {
    let features: [ShortcutFeature] = [.appSwitching, .dateSnippets]
    let defaults = UserDefaults.standard
    let savedPreferences = features.map { defaults.object(forKey: $0.rawValue) }
    defer {
      for (feature, savedPreference) in zip(features, savedPreferences) {
        defaults.set(savedPreference, forKey: feature.rawValue)
      }
    }
    for feature in features {
      defaults.set(true, forKey: feature.rawValue)
    }

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let keybindings = Keybindings(configDirectory: directory)
    DaemonRuntime.registerDefaultKeybindings(in: keybindings)
    keybindings.assignAppKeybinding(character: "V", appPath: "/Applications/Example.app")

    for prefix in ["t", "td"] {
      let listener = KeyListener()
      var time = Date()
      var snippetStarts = 0
      func press(_ character: Character, flags: CGEventFlags = []) -> Bool {
        time.addTimeInterval(0.05)
        return listener.processKeyPress(.character(character), flags: flags, using: keybindings, at: time) {
          snippetStarts += 1
          return nil
        }
      }

      for character in prefix {
        #expect(!press(character))
      }
      #expect(snippetStarts == 1)
      #expect(press("V", flags: [.maskCommand, .maskCmdRight]))
      #expect(!press("V", flags: [.maskCommand, .maskCmdLeft]))
      #expect(!press("t"))
      #expect(!press("d"))
      #expect(press("f"))
    }
  }
}
