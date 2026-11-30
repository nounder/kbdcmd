import ArgumentParser
import Core

struct OpenCycleCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "open-cycle",
    abstract: "Open or focus an application, then cycle through its windows"
  )

  @Argument(help: "Installed application name or explicit .app path (e.g., Safari or ./MyApp.app)")
  var appPath: String

  func run() throws {
    try Permissions.checkAccessibility()
    guard let url = ApplicationManager.resolveArgument(appPath) else {
      throw ValidationError("Could not resolve application \(TerminalText.quoteField(appPath)). For a local bundle, use an explicit path such as ./MyApp.app.")
    }
    let result = try ApplicationManager.openOrFocus(url.path)

    if result == .opened {
      WindowManager.main.cycleAppWindows()
    }
  }
}
