import ArgumentParser
import Core
import Foundation

@main
struct Kbdcmd: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "kbdcmd",
    abstract: "Keyboard Command for macOS",
    version: "0.6.0",
    subcommands: [
      DaemonCommand.self,
      OpenCommand.self,
      CycleCommand.self,
      OpenCycleCommand.self,
      SwitchDesktopCommand.self,
      SnapshotCommand.self,
      TreeCommand.self,
      KeyboardCommand.self,
      IntentCommand.self,
      ShortcutCommand.self,
      WindowListCommand.self,
      PerformCommand.self,
      ClickCommand.self,
      TypeCommand.self,
      WatchCommand.self,
      OsaCommand.self,
      DictationCommand.self,
    ]
  )

  static func main() {
    do {
      var command = try parseAsRoot()
      guard var asyncCommand = command as? AsyncParsableCommand else {
        // Run AppKit's event loop directly on the main thread so queued work can drain.
        try command.run()
        return
      }

      // Keep the main run loop alive so async commands can receive events from
      // sources such as AXObserver, even if they register them after starting.
      let runLoop = RunLoop.main
      runLoop.add(Port(), forMode: .default)
      Task {
        do {
          try await asyncCommand.run()
          exit()
        } catch {
          exit(withError: error)
        }
      }
      runLoop.run()
    } catch {
      exit(withError: error)
    }
  }
}
