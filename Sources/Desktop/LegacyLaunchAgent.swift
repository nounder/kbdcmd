import Foundation

struct LegacyLaunchAgent {
  enum Installation {
    case absent, installed, unrecognized
  }

  typealias Launchctl = ([String]) throws -> (status: Int32, output: String)

  private static let label = "org.libred.kbdcmd"
  private static let plistName = "\(label).plist"

  private let homeDirectory: URL
  private let launchctl: Launchctl
  private let fileManager = FileManager.default
  private let domain = "gui/\(getuid())"

  init(
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
    launchctl: @escaping Launchctl = LegacyLaunchAgent.runLaunchctl
  ) {
    self.homeDirectory = homeDirectory
    self.launchctl = launchctl
  }

  private var plistURL: URL {
    homeDirectory.appendingPathComponent("Library/LaunchAgents/\(Self.plistName)")
  }

  var installation: Installation {
    do {
      let attributes = try fileManager.attributesOfItem(atPath: plistURL.path)
      guard attributes[.type] as? FileAttributeType == .typeRegular,
            let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as? [String: Any],
            plist["Label"] as? String == Self.label,
            plist["Program"] == nil,
            let arguments = plist["ProgramArguments"] as? [String],
            Self.matchesCLIArguments(arguments) else {
        return .unrecognized
      }
      return .installed
    } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
      return .absent
    } catch {
      return .unrecognized
    }
  }

  private static func matchesCLIArguments(_ arguments: [String]) -> Bool {
    arguments == ["/bin/sh", "-c", #"exec "$HOME/bin/kbdcmd" daemon"#]
      || arguments == ["/bin/sh", "-c", "echo $HOME $PATH; exec $HOME/bin/kbdcmd daemon"]
  }

  func migrate(registerApp: () throws -> Void) throws {
    guard installation == .installed else {
      throw MigrationError(message: "The CLI launch agent changed. Review the current startup setting and try again.")
    }

    let wasLoaded = try isLoaded()
    let backupDirectory = homeDirectory.appendingPathComponent("Library/Application Support/kbdcmd/LaunchAgentBackups")
    try fileManager.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
    let backupURL = backupDirectory.appendingPathComponent("\(Self.label)-\(UUID().uuidString).plist")

    if wasLoaded {
      try run(["bootout", domain, plistURL.path], failure: "Could not stop the CLI launch agent.")
    }

    var archived = false
    do {
      try fileManager.moveItem(at: plistURL, to: backupURL)
      archived = true
      try registerApp()
    } catch {
      let switchError = error.localizedDescription
      do {
        if archived {
          try fileManager.moveItem(at: backupURL, to: plistURL)
          archived = false
        }
        if wasLoaded {
          try run(["bootstrap", domain, plistURL.path], failure: "Could not restart the CLI launch agent.")
        }
      } catch {
        let recoveryURL = archived ? backupURL : plistURL
        throw MigrationError(message: "\(switchError) CLI startup could not be restored. \(error.localizedDescription) The CLI plist is at \(recoveryURL.path).")
      }
      throw MigrationError(message: "\(switchError) CLI startup was restored.")
    }
  }

  private func isLoaded() throws -> Bool {
    let result = try launchctl(["print", "\(domain)/\(Self.label)"])
    // launchctl reports a missing service with status 113.
    if result.status == 113 { return false }
    guard result.status == 0 else {
      throw MigrationError(message: "Could not check whether the CLI launch agent is running (launchctl \(result.status)).")
    }

    // bootout can match by label alone. Verify the loaded job came from this plist.
    let pathPrefix = "path = "
    let loadedPath = result.output.split(separator: "\n")
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .first { $0.hasPrefix(pathPrefix) }?
      .dropFirst(pathPrefix.count)
    guard let loadedPath,
          URL(fileURLWithPath: String(loadedPath)).resolvingSymlinksInPath().path == plistURL.resolvingSymlinksInPath().path else {
      throw MigrationError(message: "A different service is using the Kbdcmd launch agent label. Stop that service before switching app startup.")
    }
    return true
  }

  private func run(_ arguments: [String], failure: String) throws {
    let result = try launchctl(arguments)
    guard result.status == 0 else {
      throw MigrationError(message: "\(failure) launchctl exited with status \(result.status).")
    }
  }

  private static func runLaunchctl(_ arguments: [String]) throws -> (status: Int32, output: String) {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: output, as: UTF8.self))
  }

  private struct MigrationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }
}
