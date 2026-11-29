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
    try Permissions.checkAccessibility()

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    guard DaemonRuntime.start() else { throw ExitCode.failure }
    defer { DaemonRuntime.stop() }
    print("kbdcmd daemon started")
    app.run()
  }
}
