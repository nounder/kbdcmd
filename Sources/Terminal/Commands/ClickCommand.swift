import ArgumentParser
import Foundation

struct ClickCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "click",
    abstract: "Perform mouse click (alias for 'perform click')"
  )

  @Argument(parsing: .remaining, help: "Coordinates (@x,y or @x,y,w,h)")
  var operands: [String] = []

  @Option(name: .shortAndLong, help: "Target specific app by name or bundle ID")
  var app: String?

  @Option(name: .long, help: "Target specific window by title")
  var title: String?

  @Option(name: .long, help: "Target specific app by process ID")
  var pid: pid_t?

  @Option(name: .long, help: "Target specific window by CGWindowID")
  var cgid: Int?

  @Flag(name: .long, help: "Print debug information")
  var debug: Bool = false

  @Flag(name: .long, help: "Run tree command after action completes")
  var walk: Bool = false

  @Flag(name: .long, help: "Perform double-click")
  var double: Bool = false

  @MainActor
  func run() async throws {
    try await makePerformCommand().run()
  }

  func makePerformCommand() throws -> PerformCommand {
    var command = try PerformCommand.parse(["click"])
    command.operands = operands
    command.app = app
    command.title = title
    command.pid = pid
    command.cgid = cgid
    command.debug = debug
    command.walk = walk
    command.double = double
    return command
  }
}

struct TypeCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "type",
    abstract: "Type text at current focus (alias for 'perform type')",
    discussion: "Use --literal -- followed by text to type it without interpreting options, chords, or waits."
  )

  @Argument(parsing: .remaining, help: "Text and/or chords to type (e.g., \"hello\" \"<cmd-a>\" \"<0.5>\")")
  var operands: [String] = []

  @Option(name: .long, help: "Delay between keystrokes in seconds")
  var delay: Double = 0.05

  @Option(name: .long, help: "Wait time in seconds before starting")
  var wait: Double = 0

  @Flag(name: .long, help: "Clear input field before typing (select all + delete)")
  var clear: Bool = false

  @Flag(name: .long, help: "Type the operands literally, without interpreting chords or waits")
  var literal: Bool = false

  @MainActor
  func run() async throws {
    try await makePerformCommand().run()
  }

  func makePerformCommand() throws -> PerformCommand {
    var command = try PerformCommand.parse(["type"])
    command.operands = operands
    command.delay = delay
    command.wait = wait
    command.clear = clear
    command.literal = literal
    return command
  }
}
