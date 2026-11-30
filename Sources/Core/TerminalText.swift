import Darwin
import Foundation

public enum TerminalText {
  public static func escapeControls(_ text: String) -> String {
    escapeControls(text, preservingLayout: false)
  }

  public static func escapeControls(_ text: String, preservingLayout: Bool) -> String {
    escape(text, preservingLayout: preservingLayout, quoted: false)
  }

  public static func quoteField(_ text: String) -> String {
    "\"\(escape(text, preservingLayout: false, quoted: true))\""
  }

  public static func escapeForTerminal(_ text: String, fileDescriptor: Int32) -> String {
    isatty(fileDescriptor) == 1 ? escapeControls(text, preservingLayout: true) : text
  }

  /// Escape additional characters in encoded JSON without changing the decoded values.
  public static func escapeJSON(_ data: Data) -> String {
    let json = String(decoding: data, as: UTF8.self)
    var escaped = ""
    escaped.reserveCapacity(data.count)
    for scalar in json.unicodeScalars {
      if (0x7F...0x9F).contains(scalar.value) || isInvisibleFormatting(scalar.value) {
        for unit in String(scalar).utf16 {
          escaped += String(format: "\\u%04X", UInt32(unit))
        }
      } else {
        escaped.unicodeScalars.append(scalar)
      }
    }
    return escaped
  }

  private static func escape(_ text: String, preservingLayout: Bool, quoted: Bool) -> String {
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
      case let value where isInvisibleFormatting(value):
        escaped += String(format: "\\u{%04X}", scalar.value)
      case 0x22 where quoted: escaped += "\\\""
      case 0x5C where quoted: escaped += "\\\\"
      default:
        escaped.unicodeScalars.append(scalar)
      }
    }
    return escaped
  }

  private static func isInvisibleFormatting(_ value: UInt32) -> Bool {
    // Preserve the zero-width joiner and non-joiner used in shaping and emoji.
    switch value {
    case 0x00AD, 0x034F, 0x061C, 0x200B, 0x200E...0x200F, 0x2028...0x202E,
      0x2060...0x206F, 0xFEFF, 0xE0000...0xE007F:
      return true
    default:
      return false
    }
  }
}
