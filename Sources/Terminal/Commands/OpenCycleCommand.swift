import ArgumentParser
import Core

struct OpenCycleCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "open-cycle",
    abstract: "Open or focus an application, then cycle through its windows"
  )

  @Argument(help: "Installed application name or explicit .app path (e.g., Safari or ./MyApp.app)")
  var appPath: String

  @MainActor
  func run() async throws {
    try Permissions.checkAccessibility()
    guard let url = ApplicationManager.resolveArgument(appPath) else {
      throw ValidationError("Could not resolve application \(TerminalText.quoteField(appPath)) unambiguously. Use a bundle ID or explicit .app path.")
    }
    try await ApplicationManager.openOrCycle(url)
  }
}
