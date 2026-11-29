import Foundation

public enum TerminalText {
  public static func escapeControls(_ text: String) -> String {
    escapeControls(text, preservingLayout: false)
  }

  public static func escapeControls(_ text: String, preservingLayout: Bool) -> String {
    var escaped = ""
    escaped.reserveCapacity(text.utf8.count)
    for scalar in text.unicodeScalars {
      switch scalar.value {
      case 0x09 where preservingLayout, 0x0A where preservingLayout:
        escaped.unicodeScalars.append(scalar)
      case 0x09: escaped += "\\t"
      case 0x0A: escaped += "\\n"
      case 0x0D: escaped += "\\r"
      case 0x00...0x1F, 0x7F...0x9F:
        escaped += String(format: "\\x%02X", scalar.value)
      default:
        escaped.unicodeScalars.append(scalar)
      }
    }
    return escaped
  }
}
