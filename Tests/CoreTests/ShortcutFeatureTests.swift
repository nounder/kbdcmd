import AppKit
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

  @MainActor
  private func expandDateSnippet(
    _ trigger: String, into destination: TextInserter.PasteDestination, using pasteboard: NSPasteboard
  ) throws {
    let defaults = UserDefaults.standard
    let key = ShortcutFeature.dateSnippets.rawValue
    let saved = defaults.object(forKey: key)
    defer { defaults.set(saved, forKey: key) }
    defaults.set(true, forKey: key)

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let bindings = Keybindings(configDirectory: directory)
    let date = try #require(Calendar(identifier: .gregorian).date(
      from: DateComponents(year: 2026, month: 12, day: 11, hour: 12)))
    Snippets.registerDates(in: bindings, now: { date }) { date, _, trigger in
      try TextInserter.paste(
        date, to: destination, using: pasteboard, secureInputEnabled: { false }, replacing: trigger)
    }
    let input = trigger.map { KeyPress(key: .character($0)) }
    guard case .complete(let expand, let sequence, _) = bindings.matchSequence(input) else {
      Issue.record("Expected \(trigger) to trigger the enabled date snippet")
      return
    }
    expand(sequence)
  }

  @MainActor @Test(arguments: [("tdf", "2026-12-11"), ("tds", "261211")])
  func dateSnippetPastesTheFullDateOnce(trigger: String, expected: String) throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var field = "Due " + trigger
    var edits: [String] = []
    let destination = TextInserter.PasteDestination(
      isFocused: { edits.isEmpty }, isNonSecure: { true },
      sendPaste: {
        let text = try #require(pasteboard.string(forType: .string))
        edits.append(text)
        field += text
      },
      deleteBackward: { field.removeLast(); return true })
    try expandDateSnippet(trigger, into: destination, using: pasteboard)
    #expect(edits == [expected])
    #expect(field == "Due " + expected)
    #expect(pasteboard.string(forType: .string) == expected)
  }

  @MainActor @Test(arguments: ["Due tdf", "Due td", "Due t", "Due "])
  func dateSnippetStopsIfFocusChangesBeforeInsertion(textAtFocusLoss: String) throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var field = "Due tdf"
    let destination = TextInserter.PasteDestination(
      isFocused: { field != textAtFocusLoss }, isNonSecure: { true },
      sendPaste: { Issue.record("Sent a date after the original field lost focus") },
      deleteBackward: { field.removeLast(); return true })
    try expandDateSnippet("tdf", into: destination, using: pasteboard)
    #expect(field == textAtFocusLoss)
  }

  @MainActor @Test func dateSnippetPreservesTriggerAndProtectedClipboard() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let item = NSPasteboardItem()
    item.setString("protected", forType: .string)
    item.setString("", forType: .init("org.nspasteboard.ConcealedType"))
    try #require(pasteboard.writeObjects([item]))
    let changeCount = pasteboard.changeCount
    let destination = TextInserter.PasteDestination(
      isFocused: { true }, isNonSecure: { true },
      sendPaste: { Issue.record("Sent a paste despite a protected clipboard") },
      deleteBackward: { Issue.record("Deleted the trigger before checking the clipboard"); return false })
    try expandDateSnippet("tdf", into: destination, using: pasteboard)
    #expect(pasteboard.changeCount == changeCount)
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
