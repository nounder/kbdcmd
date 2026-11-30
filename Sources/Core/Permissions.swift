import ApplicationServices
import Cocoa
import Darwin
import Foundation

public enum PermissionError: LocalizedError {
  case accessibilityNotGranted

  public var errorDescription: String? {
    "Accessibility access is required. Grant access to your terminal or executable in System Settings → Privacy & Security → Accessibility."
  }
}

public struct Permissions {
  public static var isInteractive: Bool { isatty(STDERR_FILENO) == 1 }

  public static func checkAccessibility() throws {
    guard AXIsProcessTrusted() else {
      if isInteractive { openSystemPreferencesToAccessibility() }
      throw PermissionError.accessibilityNotGranted
    }
    Ax.setGlobalMessagingTimeout(1.0)
  }

  private static func openSystemPreferencesToAccessibility() {
    let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
    NSWorkspace.shared.open(url)
  }
}
