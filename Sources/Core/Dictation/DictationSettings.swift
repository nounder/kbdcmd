import Foundation

public enum DictationSettings {
  public enum ShortcutBehavior: String, CaseIterable, Identifiable {
    case auto = "Auto"
    case hold = "Hold"
    case toggle = "Toggle"
    public var id: String { rawValue }
  }

  public enum CancelShortcut: Int64, CaseIterable, Identifiable {
    case escape = 53
    case f12 = 111
    case delete = 51
    public var id: Int64 { rawValue }
    public var label: String {
      switch self {
      case .escape: return "Escape"
      case .f12: return "F12"
      case .delete: return "Delete"
      }
    }
  }

  public enum ModelUnloadDelay: Int, CaseIterable, Identifiable {
    case never = -1
    case immediately = 0
    case twoMinutes = 120
    case fiveMinutes = 300
    case tenMinutes = 600
    case fifteenMinutes = 900
    case oneHour = 3600

    public var id: Int { rawValue }
    public var label: String {
      switch self {
      case .never: return "Never"
      case .immediately: return "Immediately"
      case .twoMinutes: return "After 2 minutes"
      case .fiveMinutes: return "After 5 minutes"
      case .tenMinutes: return "After 10 minutes"
      case .fifteenMinutes: return "After 15 minutes"
      case .oneHour: return "After 1 hour"
      }
    }
  }

  public enum InsertMode: String, CaseIterable, Identifiable {
    case paste
    case type

    public var id: String { rawValue }

    public var label: String {
      switch self {
      case .paste: return "Clipboard paste"
      case .type: return "Direct insertion"
      }
    }
  }

  private static var defaults: UserDefaults { .standard }

  public static var enabled: Bool {
    get { defaults.object(forKey: "dictation.enabled") as? Bool ?? true }
    set {
      let disabling = enabled && !newValue
      defaults.set(newValue, forKey: "dictation.enabled")
      guard disabling else { return }
      if Thread.isMainThread {
        DictationController.shared.deactivate()
      } else {
        DispatchQueue.main.async { DictationController.shared.deactivate() }
      }
    }
  }

  public static var transcribeShortcut: TranscribeShortcut {
    get {
      guard let data = defaults.data(forKey: "dictation.transcribeShortcut") else { return .fn }
      return (try? JSONDecoder().decode(TranscribeShortcut.self, from: data)) ?? .fn
    }
    set {
      defaults.set(try? JSONEncoder().encode(newValue), forKey: "dictation.transcribeShortcut")
    }
  }

  public static var holdEnabled: Bool {
    get { defaults.object(forKey: "dictation.holdEnabled") as? Bool ?? true }
    set { defaults.set(newValue, forKey: "dictation.holdEnabled") }
  }

  public static var doubleTapEnabled: Bool {
    get { defaults.object(forKey: "dictation.doubleTapEnabled") as? Bool ?? true }
    set { defaults.set(newValue, forKey: "dictation.doubleTapEnabled") }
  }

  public static var shortcutBehavior: ShortcutBehavior {
    get { ShortcutBehavior(rawValue: defaults.string(forKey: "dictation.shortcutBehavior") ?? "") ?? .auto }
    set { defaults.set(newValue.rawValue, forKey: "dictation.shortcutBehavior") }
  }

  public static var cancelShortcut: CancelShortcut {
    get { CancelShortcut(rawValue: Int64(defaults.integer(forKey: "dictation.cancelShortcut"))) ?? .escape }
    set { defaults.set(newValue.rawValue, forKey: "dictation.cancelShortcut") }
  }

  public static var microphoneUID: String? {
    get { defaults.string(forKey: "dictation.microphoneUID") }
    set { defaults.set(newValue, forKey: "dictation.microphoneUID") }
  }

  public static var modelUnloadDelay: ModelUnloadDelay {
    get { ModelUnloadDelay(rawValue: defaults.object(forKey: "dictation.modelUnloadDelay") as? Int ?? 300) ?? .fiveMinutes }
    set { defaults.set(newValue.rawValue, forKey: "dictation.modelUnloadDelay") }
  }

  public static var muteSystemAudioWhileListening: Bool {
    get {
      defaults.object(forKey: "dictation.muteSystemAudioWhileListening") as? Bool ?? true
    }
    set { defaults.set(newValue, forKey: "dictation.muteSystemAudioWhileListening") }
  }

  public static var insertMode: InsertMode {
    get { InsertMode(rawValue: defaults.string(forKey: "dictation.insertMode") ?? "") ?? .paste }
    set { defaults.set(newValue.rawValue, forKey: "dictation.insertMode") }
  }

  public static var smartSpacing: Bool {
    get { defaults.object(forKey: "dictation.smartSpacing") as? Bool ?? true }
    set { defaults.set(newValue, forKey: "dictation.smartSpacing") }
  }

  public static var smartParagraphs: Bool {
    get { defaults.bool(forKey: "dictation.smartParagraphs") }
    set { defaults.set(newValue, forKey: "dictation.smartParagraphs") }
  }

  public static var smartCapitalization: Bool {
    get { defaults.object(forKey: "dictation.smartCapitalization") as? Bool ?? true }
    set { defaults.set(newValue, forKey: "dictation.smartCapitalization") }
  }

  public static let encoderPrecisionKey = "dictation.encoderPrecision"

  public static var encoderPrecision: ParakeetEncoderPrecision {
    get {
      ParakeetEncoderPrecision(rawValue: defaults.string(forKey: encoderPrecisionKey) ?? "")
        ?? .int8
    }
    set { defaults.set(newValue.rawValue, forKey: encoderPrecisionKey) }
  }

  public static var inverseTextNormalization: Bool {
    get { defaults.object(forKey: "dictation.inverseTextNormalization") as? Bool ?? true }
    set { defaults.set(newValue, forKey: "dictation.inverseTextNormalization") }
  }

  public static var hotwords: [String] {
    get { defaults.stringArray(forKey: "dictation.hotwords") ?? [] }
    set {
      guard (try? validateHotwords(newValue)) != nil else { return }
      defaults.set(newValue, forKey: "dictation.hotwords")
    }
  }

  public static func validateHotwords(_ phrases: [String]) throws {
    guard phrases.count <= 64 else {
      throw DictationError.processingFailed("Custom vocabulary accepts up to 64 phrases.")
    }
    var totalBytes = 0
    for phrase in phrases {
      let bytes = phrase.utf8.prefix(129).count
      guard bytes <= 128 else {
        throw DictationError.processingFailed("Each hotword must fit in 128 UTF-8 bytes.")
      }
      totalBytes += bytes
    }
    guard totalBytes <= 4_096 else {
      throw DictationError.processingFailed("Custom vocabulary must fit in 4,096 UTF-8 bytes.")
    }
  }

  public static var hotwordBoost: Float {
    get {
      guard defaults.object(forKey: "dictation.hotwordBoost") != nil else { return 4 }
      return defaults.float(forKey: "dictation.hotwordBoost")
    }
    set { defaults.set(newValue, forKey: "dictation.hotwordBoost") }
  }
}
