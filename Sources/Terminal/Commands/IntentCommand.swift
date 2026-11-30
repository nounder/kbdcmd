import ArgumentParser
import Core
import Darwin
import Foundation

struct IntentCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "intent",
    abstract: "Run an App Intent via Shortcuts",
    discussion: """
      Runs App Intents exposed by applications through the Shortcuts system.

      Apple does not provide a public API for direct cross-app intent invocation.
      This command runs a Shortcut that wraps the desired intent.

      Examples:
        kbdcmd intent "Create Note"
        kbdcmd intent "Send Message" --input "Hello World"
      """
  )

  @Argument(help: "Name of the shortcut that wraps the intent")
  var shortcutName: String

  @Option(name: .shortAndLong, help: "Input to pass to the intent")
  var input: String?

  func run() async throws {
    var arguments = ["run", shortcutName]

    if input != nil {
      // Pass input via stdin
      arguments += ["--input-path", "-"]
    }

    let result = try Subprocess.run(
      executable: "/usr/bin/shortcuts", arguments: arguments, input: input.map { Data($0.utf8) })

    if let outputString = String(data: result.stdout, encoding: .utf8), !outputString.isEmpty {
      print(TerminalText.escapeForTerminal(outputString, fileDescriptor: STDOUT_FILENO), terminator: "")
    }

    if result.status != 0 {
      let diagnostic: String
      if let errorString = String(data: result.stderr, encoding: .utf8), !errorString.isEmpty {
        diagnostic = "Intent failed: \(errorString)"
      } else {
        diagnostic = "Shortcut '\(shortcutName)' failed with exit code \(result.status)"
      }
      throw ValidationError(TerminalText.escapeForTerminal(diagnostic, fileDescriptor: STDERR_FILENO))
    }
  }
}
