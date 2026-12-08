import CoreGraphics
import Foundation

public struct TranscribeShortcut: Codable, Equatable {
  public static let fn = TranscribeShortcut()

  public let keyCode: UInt16?
  private let modifierMask: UInt64
  private let keyName: String

  private static let modifierNames: [(CGEventFlags, String)] = [
    (.maskControl, "Control"), (.maskAlternate, "Option"), (.maskShift, "Shift"),
    (.maskCommand, "Command"), (.maskSecondaryFn, "Fn"),
  ]
  private static let supportedModifiers: CGEventFlags = [
    .maskControl, .maskAlternate, .maskShift, .maskCommand, .maskSecondaryFn,
  ]

  private init() {
    keyCode = nil
    modifierMask = 0
    keyName = "Fn"
  }

  public init?(keyCode: UInt16, flags: CGEventFlags, keyName: String) {
    let modifiers = Self.modifiers(in: flags)
    guard !modifiers.isEmpty, !keyName.isEmpty else { return nil }
    self.keyCode = keyCode
    self.modifierMask = modifiers.rawValue
    self.keyName = keyName
  }

  private enum CodingKeys: String, CodingKey { case keyCode, modifierMask, keyName }

  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    let mask = try values.decode(UInt64.self, forKey: .modifierMask)
    let name = try values.decode(String.self, forKey: .keyName)
    if let code = try values.decodeIfPresent(UInt16.self, forKey: .keyCode) {
      guard let shortcut = Self(keyCode: code, flags: CGEventFlags(rawValue: mask), keyName: name),
        shortcut.modifierMask == mask
      else {
        throw DecodingError.dataCorruptedError(
          forKey: .modifierMask, in: values, debugDescription: "Invalid custom dictation shortcut")
      }
      self = shortcut
    } else {
      guard mask == 0, name == Self.fn.keyName else {
        throw DecodingError.dataCorruptedError(
          forKey: .keyCode, in: values, debugDescription: "Invalid Fn dictation shortcut")
      }
      self = .fn
    }
  }

  public var label: String {
    let modifiers = CGEventFlags(rawValue: modifierMask)
    let names = Self.modifierNames.compactMap { modifiers.contains($0.0) ? $0.1 : nil }
    return (names + [keyName]).joined(separator: " + ")
  }

  public static func isFnKey(_ keyCode: UInt16) -> Bool {
    keyCode == 63 || keyCode == 179
  }

  static func modifiers(in flags: CGEventFlags) -> CGEventFlags {
    flags.intersection(supportedModifiers)
  }

  func matches(keyCode: UInt16, flags: CGEventFlags) -> Bool {
    self.keyCode == keyCode && Self.modifiers(in: flags).rawValue == modifierMask
  }
}

// Keep ownership of the primary key until its key-up, even when releasing a
// modifier ends the gesture first. This also suppresses repeats after release.
struct TranscribeShortcutInput {
  enum KeyDown: Equatable { case ignored, repeatPress, pressed }
  enum KeyUp: Equatable { case ignored, alreadyReleased, released }

  private var keyCode: UInt16?
  private var requiredModifiers: CGEventFlags?

  mutating func keyDown(
    _ code: UInt16, flags: CGEventFlags, isRepeat: Bool, shortcut: TranscribeShortcut?
  ) -> KeyDown {
    if keyCode == code { return .repeatPress }
    guard keyCode == nil, !isRepeat, shortcut?.matches(keyCode: code, flags: flags) == true else {
      return .ignored
    }
    keyCode = code
    requiredModifiers = TranscribeShortcut.modifiers(in: flags)
    return .pressed
  }

  mutating func keyUp(_ code: UInt16) -> KeyUp {
    guard keyCode == code else { return .ignored }
    let wasPressed = requiredModifiers != nil
    keyCode = nil
    requiredModifiers = nil
    return wasPressed ? .released : .alreadyReleased
  }

  mutating func modifiersChanged(_ flags: CGEventFlags) -> Bool {
    guard let requiredModifiers, !flags.isSuperset(of: requiredModifiers) else { return false }
    self.requiredModifiers = nil
    return true
  }
}
