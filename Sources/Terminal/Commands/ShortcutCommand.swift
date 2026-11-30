import ArgumentParser
import Core
import Darwin
import Foundation

struct ShortcutCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "shortcut",
    abstract: "Run a macOS Shortcut by name"
  )

  @Argument(help: "Name of the shortcut to run")
  var name: String

  @Option(name: .shortAndLong, help: "Input file path to pass to the shortcut")
  var input: String?

  @Option(name: .shortAndLong, help: "Output file path to write the result")
  var output: String?

  func run() throws {
    var arguments = ["run", name]

    if let inputPath = input {
      arguments += ["-i", inputPath]
    }

    if let outputPath = output {
      arguments += ["-o", outputPath]
    }

    let result = try Subprocess.run(executable: "/usr/bin/shortcuts", arguments: arguments)

    if let outputString = String(data: result.stdout, encoding: .utf8), !outputString.isEmpty {
      print(TerminalText.escapeForTerminal(outputString, fileDescriptor: STDOUT_FILENO), terminator: "")
    }

    if result.status != 0 {
      let diagnostic: String
      if let errorString = String(data: result.stderr, encoding: .utf8), !errorString.isEmpty {
        diagnostic = "Shortcut failed: \(errorString)"
      } else {
        diagnostic = "Shortcut '\(name)' failed with exit code \(result.status)"
      }
      throw ValidationError(TerminalText.escapeForTerminal(diagnostic, fileDescriptor: STDERR_FILENO))
    }
  }
}
