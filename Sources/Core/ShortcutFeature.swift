import Foundation

public enum ShortcutFeature: String {
  case appSwitching = "appSwitchingEnabled"
  case clickHints = "clickHintsEnabled"
  case dateSnippets = "dateSnippetsEnabled"

  public var isEnabled: Bool {
    get { UserDefaults.standard.object(forKey: rawValue) as? Bool ?? true }
    nonmutating set {
      guard newValue != isEnabled else { return }
      UserDefaults.standard.set(newValue, forKey: rawValue)
      KeyListener.shared.shortcutFeatureDidChange(self, isEnabled: newValue)
    }
  }
}
