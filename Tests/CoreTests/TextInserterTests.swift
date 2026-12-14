import AppKit
import Testing

@testable import Core

struct TextInserterTests {
  @MainActor @Test(arguments: DictationSettings.InsertMode.allCases)
  func replacementsKeepTheirSpellingAndRespectCursorSpacing(_ mode: DictationSettings.InsertMode) throws {
    let (view, pasteboard, field) = nativeField()
    defer { pasteboard.releaseGlobally() }
    let rules = [
      WordReplacement(variants: ["lukash", "lukasz"], replacement: "Łukasz"),
      WordReplacement(variants: ["git hub", "get hub"], replacement: "GitHub"),
      WordReplacement(variants: ["push"], replacement: "send", dictation: false, liveTranscribe: true),
    ]
    let formatting = DictationFormatting(smartSpacing: true, smartCapitalization: true,
      replacements: WordReplacements(rules, for: .dictation))
    view.string = "Ask|today"
    view.setSelectedRange(NSRange(location: 3, length: 1))
    #expect(try TextInserter.insert("LUKASH to push to get hub, not git hubble", to: field,
      mode: mode, using: pasteboard, secureInputEnabled: { false }, formatting: formatting))
    #expect(view.string == "Ask Łukasz to push to GitHub, not git hubble today")
    view.string = "Then"
    view.setSelectedRange(NSRange(location: 4, length: 0))
    #expect(try TextInserter.insert("Ask lukasz.", to: field,
      mode: mode, using: pasteboard, secureInputEnabled: { false }, formatting: formatting))
    #expect(view.string == "Then ask Łukasz.")
  }

  @MainActor @Test(arguments: DictationSettings.InsertMode.allCases)
  func consecutiveDictationsAreSeparatedExactlyOnce(_ mode: DictationSettings.InsertMode) throws {
    let (view, pasteboard, field) = nativeField()
    defer { pasteboard.releaseGlobally() }
    for text in ["Testing now.", "Testing again."] {
      #expect(try TextInserter.insert(text, to: field, mode: mode, using: pasteboard,
        secureInputEnabled: { false }, formatting: .init(smartSpacing: true, smartCapitalization: true)))
    }
    #expect(view.string == "Testing now. Testing again.")
    if mode == .type { #expect(pasteboard.string(forType: .string) == nil) }
  }

  @MainActor
  private func nativeField() -> (NSTextView, NSPasteboard, TextInserter.Destination) {
    let pasteboard = NSPasteboard.withUniqueName()
    let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 80))
    view.isRichText = false
    let field = TextInserter.Destination(
      isFocused: { true }, isNonSecure: { true },
      sendPaste: { try #require(view.readSelection(from: pasteboard, type: .string)) },
      replaceSelection: { text in view.setAccessibilitySelectedText(text); return true },
      selectedRange: { view.accessibilitySelectedTextRange() },
      characterCount: { view.accessibilityNumberOfCharacters() },
      read: { view.accessibilityString(for: $0) })
    return (view, pasteboard, field)
  }

  @MainActor @Test(arguments: DictationSettings.InsertMode.allCases)
  func spacingUsesBothEdgesOfTheSelection(_ mode: DictationSettings.InsertMode) throws {
    let (view, pasteboard, field) = nativeField()
    defer { pasteboard.releaseGlobally() }
    let examples = [
      ("Hello", "", "world", "friend", "Hello friend world"),
      ("", "", "Hello", "Hi there", "Hi there Hello"),
      ("Hello", " OLD ", "world", "friend", "Hello friend world"),
      ("🎤 Zażółć", " 🙂 ", "jaźń.", "gęślą", "🎤 Zażółć gęślą jaźń."),
      ("Hello ", "", " world", "friend", "Hello friend world"),
      ("Next\n", "", "\nEnd", "step", "Next\nstep\nEnd"),
      ("Hello", "", "!", "world", "Hello world!"),
      ("Hello", "", "", ", everyone", "Hello, everyone"),
      ("(", "", ")", "test", "(test)"),
      ("[", "", "]", "tekst", "[tekst]"),
      ("東京", "", "です", "駅", "東京駅です"),
      ("汉", "", "語", "ABC", "汉ABC語"),
      ("서울", "", "역", "중앙", "서울중앙역"),
    ]
    for (before, selected, after, dictation, expected) in examples {
      view.string = before + selected + after
      view.setSelectedRange(NSRange(location: before.utf16.count, length: selected.utf16.count))
      #expect(try TextInserter.insert(dictation, to: field, mode: mode, using: pasteboard,
        secureInputEnabled: { false }, formatting: .init(smartSpacing: true, smartCapitalization: false)))
      #expect(view.string == expected)
    }
  }

  @MainActor @Test(arguments: DictationSettings.InsertMode.allCases)
  func capitalizationFollowsSentenceContextIndependentlyOfSpacing(_ mode: DictationSettings.InsertMode) throws {
    let (view, pasteboard, field) = nativeField()
    defer { pasteboard.releaseGlobally() }
    let examples = [
      ("I went to the", "Store today", "I went to the store today"),
      ("It works.", "then we ship", "It works. Then we ship"),
      ("Naprawdę?", "świetnie!", "Naprawdę? Świetnie!"),
      ("Możemy ", "Zacząć pracę.", "Możemy zacząć pracę."),
      ("Dobrze…  ", "już czas.", "Dobrze…  Już czas."),
      ("Yes!” ", "ok", "Yes!” Ok"),
      ("", "now", "Now"),
      ("On the next line\n", "another thought", "On the next line\nAnother thought"),
      ("- ", "first item", "- First item"),
      ("Things\n  • ", "one", "Things\n  • One"),
      ("\n2) ", "two", "\n2) Two"),
      ("We have ", "NASA and the ISS.", "We have NASA and the ISS."),
      ("", "iPhone", "iPhone"),
      ("Here ", "I am.", "Here I am."),
      ("Then ", "I’ll go.", "Then I’ll go."),
    ]
    for (before, dictated, expected) in examples {
      view.string = before
      view.setSelectedRange(NSRange(location: before.utf16.count, length: 0))
      #expect(try TextInserter.insert(dictated, to: field, mode: mode, using: pasteboard,
        secureInputEnabled: { false }, formatting: .init(smartSpacing: true, smartCapitalization: true)))
      #expect(view.string == expected)
    }

    for (spacing, capitalization, expected) in [
      (false, false, "Done.next"), (false, true, "Done.Next"),
      (true, false, "Done. next"), (true, true, "Done. Next"),
    ] {
      view.string = "Done."
      view.setSelectedRange(NSRange(location: 5, length: 0))
      #expect(try TextInserter.insert("next", to: field, mode: mode, using: pasteboard,
        secureInputEnabled: { false }, formatting: .init(smartSpacing: spacing, smartCapitalization: capitalization)))
      #expect(view.string == expected)
    }
  }

  @MainActor @Test func smartParagraphsAreOptInForBothInsertionModes() throws {
    let defaults = UserDefaults.standard
    let key = "dictation.smartParagraphs"
    let saved = defaults.object(forKey: key)
    defer { defaults.set(saved, forKey: key) }
    defaults.removeObject(forKey: key)
    #expect(!DictationSettings.smartParagraphs)
    let first = "We agreed to proceed. The tests look good. Yes. We can ship today. Please let everyone know."
    let next = "Tomorrow we review the feedback."
    for enabled in [true, false] {
      DictationSettings.smartParagraphs = enabled
      for mode in DictationSettings.InsertMode.allCases {
        let (view, pasteboard, field) = nativeField()
        defer { pasteboard.releaseGlobally() }
        #expect(try TextInserter.insert(first + " " + next, to: field, mode: mode, using: pasteboard,
          secureInputEnabled: { false }, formatting: .current))
        #expect(view.string == first + (enabled ? "\n\n" : " ") + next)
      }
    }
  }

  @MainActor @Test(arguments: DictationSettings.InsertMode.allCases)
  func smartParagraphsWaitForTheSentenceThatReachesFortyFiveWords(_ mode: DictationSettings.InsertMode) throws {
    let (view, pasteboard, field) = nativeField()
    defer { pasteboard.releaseGlobally() }
    let first = "Our team will review the draft in the morning and send notes before the meeting. "
      + "Once everyone has replied we can share the latest version with the whole design team. "
      + "We should keep the old draft available until everyone has checked the final page carefully."
    let second = "Please ask everyone to check that the dates, prices, and names are correct before we publish "
      + "the document because making a change after the announcement goes out will require sending an update "
      + "to each person on our mailing list. We should also keep the original file."
    let text = first + " " + second + " We can meet on Friday."
    #expect(try TextInserter.insert(text, to: field, mode: mode, using: pasteboard,
      secureInputEnabled: { false },
      formatting: .init(smartSpacing: false, smartParagraphs: true, smartCapitalization: false)))
    #expect(view.string == first + "\n\n" + second + "\n\nWe can meet on Friday.")
  }

  @MainActor @Test(arguments: DictationSettings.InsertMode.allCases)
  func smartParagraphsRespectExistingBreaksAndTextAroundTheSelection(_ mode: DictationSettings.InsertMode) throws {
    let (view, pasteboard, field) = nativeField()
    defer { pasteboard.releaseGlobally() }
    view.string = "Start.OLDend"
    view.setSelectedRange(NSRange(location: 6, length: 3))
    let first = "To jest ważna wiadomość. Mamy dziś wiele pracy. Spotkamy się w Warszawie."
    let second = "Zostały nam dwa dni. Jutro omówimy wszystkie zmiany. Tak. Zespół ma kilka pytań. Kto może dziś odpowiedzieć?"
    let text = first + "\n  " + second + "\n\n" + second + "  Zaczynamy o godzinie 9."
    #expect(try TextInserter.insert(text, to: field, mode: mode, using: pasteboard,
      secureInputEnabled: { false },
      formatting: .init(smartSpacing: true, smartParagraphs: true, smartCapitalization: true)))
    #expect(view.string == "Start. " + first + "\n  " + second + "\n\n" + second + "\n\nZaczynamy o godzinie 9. end")
  }

  @Test func smartSpacingAndCapitalizationAreIndependentAndEnabledByDefault() {
    let defaults = UserDefaults.standard
    let keys = ["dictation.smartSpacing", "dictation.smartCapitalization"]
    let saved = keys.map { defaults.object(forKey: $0) }
    defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
    for key in keys { defaults.removeObject(forKey: key) }

    #expect(DictationSettings.smartSpacing)
    #expect(DictationSettings.smartCapitalization)
    DictationSettings.smartSpacing = false
    #expect(!DictationSettings.smartSpacing)
    #expect(DictationSettings.smartCapitalization)
    DictationSettings.smartCapitalization = false
    DictationSettings.smartSpacing = true
    #expect(DictationSettings.smartSpacing)
    #expect(!DictationSettings.smartCapitalization)
  }

  @MainActor @Test(arguments: DictationSettings.InsertMode.allCases)
  func capitalizationProtectsCustomVocabularyAndIdentifiers(_ mode: DictationSettings.InsertMode) throws {
    let (view, pasteboard, field) = nativeField()
    defer { pasteboard.releaseGlobally() }
    let format = DictationFormatting(smartSpacing: true, smartCapitalization: true, hotwords: ["Kbdcmd", "Jan Nowak"])
    for text in [
      "Kbdcmd works.", "Jan Nowak today.", "macOS", "Xcode16", "WWDC", "I'm ready.",
      "J. K. Rowling", "U.S. regulations", "O’Reilly", "O'Reilly",
    ] {
      view.string = "Try "
      view.setSelectedRange(NSRange(location: 4, length: 0))
      #expect(try TextInserter.insert(text, to: field, mode: mode, using: pasteboard,
        secureInputEnabled: { false }, formatting: format))
      #expect(view.string == "Try " + text)
    }
  }

  @MainActor @Test(arguments: DictationSettings.InsertMode.allCases)
  func fieldsWithoutReadableContextSeparateConsecutiveDictations(_ mode: DictationSettings.InsertMode) throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var inserted = ""
    let field = TextInserter.Destination(isFocused: { true }, isNonSecure: { true },
      sendPaste: { inserted += try #require(pasteboard.string(forType: .string)) },
      replaceSelection: { inserted += $0; return true })
    for (spacing, capitalization, expected) in [
      (false, false, "testing.now."), (false, true, "Testing.Now."),
      (true, false, "testing. now. "), (true, true, "Testing. Now. "),
    ] {
      inserted = ""
      for text in ["testing.", "now."] {
        #expect(try TextInserter.insert(text, to: field, mode: mode, using: pasteboard,
          secureInputEnabled: { false }, formatting: .init(smartSpacing: spacing, smartCapitalization: capitalization)))
      }
      #expect(inserted == expected)
    }
    inserted = ""
    for text in ["hello ", "東京", "駅"] {
      #expect(try TextInserter.insert(text, to: field, mode: mode, using: pasteboard,
        secureInputEnabled: { false }, formatting: .init(smartSpacing: true, smartCapitalization: true)))
    }
    #expect(inserted == "Hello 東京駅")
  }

  @MainActor @Test(arguments: DictationSettings.InsertMode.allCases)
  func literalInsertionParagraphsAndSnippetsNeverReadContext(_ mode: DictationSettings.InsertMode) throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var inserted = ""
    let field = TextInserter.Destination(isFocused: { true }, isNonSecure: { true },
      sendPaste: { inserted = try #require(pasteboard.string(forType: .string)) },
      deleteBackward: { true }, selectTrigger: { $0 == "tdf" },
      replaceSelection: { inserted = $0; return true },
      selectedRange: { Issue.record("Unexpected context request"); return nil })
    let rules = [
      WordReplacement(variants: ["2026-12-13"], replacement: "today"),
      WordReplacement(variants: ["gonna"], replacement: "going to"),
    ]
    let replacements = WordReplacements(rules, for: .dictation)
    #expect(try TextInserter.insert("gonna try", to: field, mode: mode, using: pasteboard,
      secureInputEnabled: { false },
      formatting: .init(smartSpacing: false, smartCapitalization: false, replacements: replacements)))
    #expect(inserted == "going to try")
    let first = "今日はいい天気です。明日もいい天気です。私の気分も良いです。早起きして散歩しました。"
    #expect(try TextInserter.insert(first + "家まで歩きました。", to: field, mode: mode, using: pasteboard,
      secureInputEnabled: { false },
      formatting: .init(smartSpacing: false, smartParagraphs: true, smartCapitalization: false)))
    #expect(inserted == first + "\n\n家まで歩きました。")
    #expect(try TextInserter.insert("2026-12-13", to: field, mode: mode, using: pasteboard,
      secureInputEnabled: { false },
      formatting: .init(smartSpacing: true, smartParagraphs: true, smartCapitalization: true, replacements: replacements),
      replacing: "tdf"))
    #expect(inserted == "2026-12-13")
  }

  @MainActor @Test(arguments: DictationSettings.InsertMode.allCases)
  func cursorOffsetsAloneDoNotProveThatAFieldExposesItsText(_ mode: DictationSettings.InsertMode) throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var value = ""
    let field = TextInserter.Destination(isFocused: { true }, isNonSecure: { true },
      sendPaste: { value += try #require(pasteboard.string(forType: .string)) },
      replaceSelection: { value += $0; return true },
      selectedRange: { NSRange(location: value.utf16.count, length: 0) },
      characterCount: { value.utf16.count }, read: { _ in nil })
    for text in ["testing now.", "testing again."] {
      #expect(try TextInserter.insert(text, to: field, mode: mode, using: pasteboard,
        secureInputEnabled: { false }, formatting: .init(smartSpacing: true, smartCapitalization: true)))
    }
    #expect(value == "Testing now. Testing again. ")
  }

  @MainActor @Test(arguments: DictationSettings.InsertMode.allCases)
  func partialContextUsesEachReadableSideOfTheCaret(_ mode: DictationSettings.InsertMode) throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let prefix = "I went to the"
    let caret = NSRange(location: prefix.utf16.count, length: 0)
    for (left, right, expected) in [(prefix, nil, " store today "), (nil, "!", "Store today")] {
      var inserted = ""
      let field = TextInserter.Destination(isFocused: { true }, isNonSecure: { true },
        sendPaste: { inserted = try #require(pasteboard.string(forType: .string)) },
        replaceSelection: { inserted = $0; return true }, selectedRange: { caret },
        characterCount: { caret.location + 1 }, read: { $0.location == 0 ? left : right })
      #expect(try TextInserter.insert("Store today", to: field, mode: mode, using: pasteboard,
        secureInputEnabled: { false }, formatting: .init(smartSpacing: true, smartCapitalization: true)))
      #expect(inserted == expected)
    }
  }

  @MainActor @Test func pasteDoesNotOverwriteANewerCopyDuringContextLookup() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let field = TextInserter.Destination(isFocused: { true }, isNonSecure: { true },
      sendPaste: { Issue.record("Pasted after another copy") },
      selectedRange: { NSRange(location: 5, length: 0) }, characterCount: { 5 },
      read: { _ in
        pasteboard.clearContents()
        pasteboard.setString("other text", forType: .string)
        return "Hello"
      })
    let inserted = try TextInserter.insert("World", to: field, mode: .paste, using: pasteboard,
      secureInputEnabled: { false }, formatting: .init(smartSpacing: true, smartCapitalization: true))
    #expect(!inserted)
    #expect(pasteboard.string(forType: .string) == "other text")
  }

  @MainActor @Test func usesOnlyShortUnselectedRangesEvenWhenTheFieldOmitsItsLength() throws {
    let before = String(repeating: "text ", count: 100) + "Hello"
    let selection = NSRange(location: before.utf16.count, length: 10_000)
    let value = before + String(repeating: "a", count: selection.length) + "world" as NSString
    var inserted = ""
    let field = TextInserter.Destination(isFocused: { true }, isNonSecure: { true },
      replaceSelection: { inserted = $0; return true }, selectedRange: { selection },
      read: { range in
        #expect(range.length <= 64)
        #expect(NSIntersectionRange(range, selection).length == 0)
        guard range.upperBound <= value.length else { return nil }
        return value.substring(with: range)
      })
    #expect(try TextInserter.insert("Friend", to: field, mode: .type, using: nil,
      secureInputEnabled: { false }, formatting: .init(smartSpacing: true, smartCapitalization: true)))
    #expect(inserted == " friend ")
  }

  @MainActor @Test(arguments: DictationSettings.InsertMode.allCases)
  func smartInsertionCancelsIfTheFieldChangesDuringTheRead(_ mode: DictationSettings.InsertMode) throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let original = pasteboard.changeCount
    for moveCaret in [true, false] {
      var selected = NSRange(location: 5, length: 0)
      var safe = true
      let field = TextInserter.Destination(isFocused: { true }, isNonSecure: { safe },
        sendPaste: { Issue.record("Pasted into a changed field") },
        replaceSelection: { _ in Issue.record("Replaced a changed selection"); return true },
        selectedRange: { selected }, characterCount: { 5 },
        read: { _ in
          if moveCaret { selected.location = 2 } else { safe = false }
          return "Hello"
        })
      #expect(try !TextInserter.insert("test", to: field, mode: mode, using: pasteboard,
        secureInputEnabled: { false }, formatting: .init(smartSpacing: true, smartCapitalization: true)))
      #expect(pasteboard.changeCount == original)
    }
  }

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
    let destination = TextInserter.Destination(
      isFocused: { true }, isNonSecure: { true },
      sendPaste: { Issue.record("Pasted another app’s clipboard contents") },
      deleteBackward: {
        deletions += 1
        pasteboard.clearContents()
        return pasteboard.setString("other text", forType: .string)
      })
    let inserted = try TextInserter.insert(
      "2026-12-11", to: destination, mode: .paste, using: pasteboard, secureInputEnabled: { false }, replacing: "tdf")
    #expect(!inserted)
    #expect(deletions == 1)
    #expect(pasteboard.string(forType: .string) == "other text")
  }

  @MainActor @Test func directInsertionRequiresAFocusedField() throws {
    #expect(try !TextInserter.insert("sample", into: nil, mode: .type, secureInputEnabled: { false }))
    #expect(try TextInserter.insert("", into: nil, mode: .type))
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

  @MainActor @Test func secureKeyboardInputBlocksDirectInsertion() throws {
    #expect(throws: TextInserter.InsertionError.secureInput) {
      try TextInserter.insert("sample transcript", into: nil, mode: .type, secureInputEnabled: { true })
    }
  }

  @MainActor @Test func directInsertionRejectsAChangedFrontmostApp() throws {
    let placeholder = AXUIElementCreateSystemWide()
    let target = TextInserter.Target(processID: .max, window: placeholder, element: placeholder)
    #expect(try !TextInserter.insert("sample transcript", into: target, mode: .type, secureInputEnabled: { false }))
  }

  @MainActor @Test func secureKeyboardInputBlocksClipboardInsertion() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    try #require(pasteboard.setString("existing text", forType: .string))
    let changeCount = pasteboard.changeCount

    #expect(throws: TextInserter.InsertionError.secureInput) {
      try TextInserter.insert("sample transcript", into: nil, mode: .paste, using: pasteboard, secureInputEnabled: { true })
    }
    #expect(pasteboard.changeCount == changeCount)
    #expect(pasteboard.string(forType: .string) == "existing text")
  }

  @MainActor @Test func clipboardPasteWorksWhenTheFocusedFieldHasNoSubrole() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var payloadAtPaste: String?
    let destination = TextInserter.Destination(
      isFocused: { true },
      isNonSecure: { try TextInserter.isNonSecureField(subrole: nil, status: .noValue) },
      sendPaste: { payloadAtPaste = pasteboard.string(forType: .string) })

    #expect(try TextInserter.insert("sample transcript", to: destination, mode: .paste, using: pasteboard, secureInputEnabled: { false }))
    #expect(payloadAtPaste == "sample transcript")
  }

  @MainActor @Test func clipboardPasteLeavesTheClipboardAloneWhenSubroleLookupFails() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    try #require(pasteboard.setString("existing text", forType: .string))
    let changeCount = pasteboard.changeCount
    let destination = TextInserter.Destination(
      isFocused: { true },
      isNonSecure: { try TextInserter.isNonSecureField(subrole: nil, status: .cannotComplete) },
      sendPaste: { Issue.record("Paste was emitted despite the failed Accessibility request") })

    #expect(try !TextInserter.insert("sample transcript", to: destination, mode: .paste, using: pasteboard, secureInputEnabled: { false }))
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

    let destination = TextInserter.Destination(
      isFocused: { true },
      isNonSecure: { true },
      sendPaste: { Issue.record("Paste was sent with a protected clipboard item") })
    #expect(throws: TextInserter.InsertionError.protectedClipboard) {
      try TextInserter.insert("sample transcript", to: destination, mode: .paste, using: pasteboard, secureInputEnabled: { false })
    }
    #expect(pasteboard.changeCount == changeCount)
    #expect(pasteboard.string(forType: .string) == "dummy password")
  }

  @MainActor @Test func dictationCanReplaceItsOwnTransientClipboardItem() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var pasted: [String] = []
    let destination = TextInserter.Destination(
      isFocused: { true },
      isNonSecure: { true },
      sendPaste: { pasted.append(pasteboard.string(forType: .string) ?? "") })

    #expect(try TextInserter.insert("first transcript", to: destination, mode: .paste, using: pasteboard, secureInputEnabled: { false }))
    #expect(try TextInserter.insert("second transcript", to: destination, mode: .paste, using: pasteboard, secureInputEnabled: { false }))
    #expect(pasted == ["first transcript", "second transcript"])
  }

  @MainActor @Test func bothInsertionModesRejectAChangedFrontmostApp() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    try #require(pasteboard.setString("existing text", forType: .string))
    let changeCount = pasteboard.changeCount
    let placeholder = AXUIElementCreateSystemWide()
    let target = TextInserter.Target(processID: .max, window: placeholder, element: placeholder)

    #expect(try !TextInserter.insert("sample transcript", into: target, mode: .type, secureInputEnabled: { false }))
    #expect(try !TextInserter.insert("sample transcript", into: target, mode: .paste, using: pasteboard, secureInputEnabled: { false }))
    #expect(try !TextInserter.insert("sample transcript", into: nil, mode: .paste, using: pasteboard, secureInputEnabled: { false }))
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
