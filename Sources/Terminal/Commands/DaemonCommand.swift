import AppKit
import ArgumentParser
import Core
import Foundation

struct DaemonCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "daemon",
    abstract: "Start the keyboard command daemon"
  )

  func run() throws {
    do {
      try Permissions.checkAccessibility()
    } catch PermissionError.accessibilityNotGranted where !Permissions.isInteractive {
      // A successful exit stops launchd retrying until the user starts the job again.
      print("Kbdcmd daemon stopped. Grant Accessibility access to ~/bin/kbdcmd in System Settings, then run ./install-service.sh again.")
      return
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    guard DaemonRuntime.start() else { throw ExitCode.failure }
    defer { DaemonRuntime.stop() }
    print("kbdcmd daemon started")
    app.run()
  }
}
