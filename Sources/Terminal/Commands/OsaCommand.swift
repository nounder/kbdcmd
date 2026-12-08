import AppKit
import ArgumentParser
import Core
import Darwin
import Foundation

struct OsaCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "osa",
    abstract: "Run JavaScript for Automation (JXA) via Open Scripting Architecture",
    discussion: """
      Executes JXA commands on applications or runs JXA code from stdin.
      Use an installed application name or an explicit path to an .app bundle.
      Arguments are passed as literal strings, including values that start with $.

      Examples:
        kbdcmd osa Spotify                          # List available commands/properties
        kbdcmd osa Spotify playerstate              # Get a property
        kbdcmd osa Spotify playpause                # Call a command
        kbdcmd osa Spotify play spotify:track:123   # Call with argument
        kbdcmd osa ./Example.app                    # List commands for a local bundle
        echo 'Application("Finder").name()' | kbdcmd osa   # Run JXA from stdin
      """
  )

  @Argument(help: "Installed application name or explicit .app bundle path")
  var app: String?

  @Argument(help: "Command or property name")
  var command: String?

  @Argument(parsing: .remaining, help: "Arguments to pass to the command")
  var args: [String] = []

  @Flag(name: .long, help: "Show only commands")
  var commands = false

  @Flag(name: .long, help: "Show only classes")
  var classes = false

  @Flag(name: .long, help: "Show only properties")
  var properties = false

  @Option(name: .shortAndLong, parsing: .upToNextOption, help: "Properties to extract from result objects")
  var prop: [String] = []

  func run() throws {
    // If no app provided, read from stdin
    guard let appName = app else {
      let inputData = FileHandle.standardInput.readDataToEndOfFile()
      guard let inputCode = String(data: inputData, encoding: .utf8),
            !inputCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw ValidationError("No application specified and no JXA code provided via stdin.")
      }
      let wrappedCode = try wrapWithExtraction(inputCode.trimmingCharacters(in: .whitespacesAndNewlines), propsToExtract: [])
      try executeJxa(wrappedCode)
      return
    }

    let appURL = try resolveApplication(appName)
    guard let methodName = command else {
      guard let sdef = try loadSdef(at: appURL) else {
        throw ValidationError("Application \(TerminalText.quoteField(appName)) does not have a scripting dictionary")
      }
      try listCommands(sdef)
      return
    }

    let sdef = try? loadSdef(at: appURL)
    let propsToExtract = prop.flatMap { $0.split(separator: ",").map(String.init) }
    let code = try buildJxaCode(appPath: appURL.path, method: methodName, params: args, sdef: sdef, extractProps: propsToExtract)
    try executeJxa(code)
  }

  private func loadSdef(at appURL: URL) throws -> Sdef? {
    let resourcesURL = appURL.appendingPathComponent("Contents/Resources")

    guard let contents = FileManager.default.enumerator(
      at: resourcesURL, includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants]
    ),
      let sdefURL = contents.lazy.compactMap({ $0 as? URL }).first(where: { $0.pathExtension == "sdef" })
    else {
      return nil
    }
    let limit = 4 * 1_024 * 1_024
    let descriptor = open(sdefURL.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw ValidationError("Could not open the scripting dictionary.") }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? file.close() }
    var status = stat()
    guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else {
      throw ValidationError("The scripting dictionary must be a regular file.")
    }
    guard status.st_size <= limit else { throw ValidationError("The scripting dictionary exceeds 4 MiB.") }

    var data = Data()
    while let chunk = try file.read(upToCount: min(64 * 1_024, limit - data.count + 1)), !chunk.isEmpty {
      guard chunk.count <= limit - data.count else {
        throw ValidationError("The scripting dictionary exceeds 4 MiB.")
      }
      data.append(chunk)
    }
    return try SdefParser().parse(data)
  }

  private func resolveApplication(_ appName: String) throws -> URL {
    let fileManager = FileManager.default

    if appName.contains("/") {
      let url = URL(fileURLWithPath: appName).resolvingSymlinksInPath()
      var isDirectory: ObjCBool = false
      if url.pathExtension.lowercased() == "app",
         fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
         isDirectory.boolValue {
        return url
      }
      throw ValidationError("No application at \(TerminalText.quoteField(appName))")
    }

    guard let url = ApplicationManager.resolveTargetBundle(appName, allowSystemIdentifierAlias: true) else {
      throw ValidationError("Could not resolve application \(TerminalText.quoteField(appName)) unambiguously. Use a bundle ID or explicit .app path.")
    }
    return url
  }

  private func listCommands(_ sdef: Sdef) throws {
    let showAll = !commands && !classes && !properties

    // Output as JSON
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

    if showAll {
      print(TerminalText.escapeJSON(try encoder.encode(sdef)))
    } else {
      let filtered = FilteredSdef(
        commands: commands ? sdef.commands : nil,
        classes: classes ? sdef.classes : nil,
        properties: properties ? sdef.properties : nil
      )
      print(TerminalText.escapeJSON(try encoder.encode(filtered)))
    }
  }

  private struct FilteredSdef: Encodable {
    let commands: [String: Sdef.Command]?
    let classes: [String: Sdef.Class]?
    let properties: [String: Sdef.Property]?

    func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      if let commands = commands {
        try container.encode(commands, forKey: .commands)
      }
      if let classes = classes {
        try container.encode(classes, forKey: .classes)
      }
      if let properties = properties {
        try container.encode(properties, forKey: .properties)
      }
    }

    enum CodingKeys: String, CodingKey {
      case commands, classes, properties
    }
  }

  fileprivate struct Sdef: Encodable {
    let commands: [String: Command]
    let properties: [String: Property]
    let classes: [String: Class]

    struct Command: Encodable {
      let parameters: [String: Parameter]
      let result: String?

      struct Parameter: Encodable {
        let optional: Bool
      }
    }

    struct Property: Encodable {
      let access: String
      let type: String?
    }

    struct Class: Encodable {
      let properties: [String]
    }
  }

  private func buildJxaCode(appPath: String, method: String, params: [String], sdef: Sdef?, extractProps userProps: [String]) throws -> String {
    var positionalArgs: [String] = []
    var namedArgs: [String] = []

    for param in params {
      // Keep dollar-prefixed arguments positional even if they contain an equals sign.
      if !param.hasPrefix("$"), let eqIdx = param.firstIndex(of: "="), eqIdx != param.startIndex {
        let key = String(param[..<eqIdx])
        let value = String(param[param.index(after: eqIdx)...])
        namedArgs.append("[\(try jsonLiteral(key))]: \(try jsonLiteral(value))")
      } else {
        positionalArgs.append(try jsonLiteral(param))
      }
    }

    var callArgs: [String] = positionalArgs
    if !namedArgs.isEmpty {
      callArgs.append("{\(namedArgs.joined(separator: ", "))}")
    }
    let member = "app[\(try jsonLiteral(method))]"
    let call = callArgs.isEmpty ? member : "\(member)(\(callArgs.joined(separator: ", ")))"

    // Determine properties to extract
    var propsToExtract: [String] = userProps
    if propsToExtract.isEmpty, let sdef = sdef {
      // Look up the return type from SDEF
      var returnType: String?
      if let prop = sdef.properties[method] {
        returnType = prop.type
      } else if let cmd = sdef.commands[method] {
        returnType = cmd.result
      }
      if let typeName = returnType, let classInfo = sdef.classes[typeName] {
        propsToExtract = classInfo.properties
      }
    }

    let expression = "(function(){ var app = Application(\(try jsonLiteral(appPath))); return \(call); })()"
    return try wrapWithExtraction(expression, propsToExtract: propsToExtract)
  }

  private func wrapWithExtraction(_ expression: String, propsToExtract: [String]) throws -> String {
    let propsJs = propsToExtract.isEmpty
      ? "Object.keys(o.properties ? o.properties() : {})"
      : try jsonLiteral(propsToExtract)
    return """
      (function() {
        var obj = \(expression);
        if (typeof obj === 'function') obj = obj();
        function extractProps(o) {
          if (typeof o !== 'function') return o;
          var props = \(propsJs);
          var result = Object.create(null);
          result["[display]"] = Automation.getDisplayString(o);
          for (var i = 0; i < props.length; i++) {
            var p = props[i];
            try { result[p] = o[p](); } catch(e) {}
          }
          return result;
        }
        if (typeof obj !== 'object' || obj === null) return obj;
        if (Array.isArray(obj)) {
          var arr = [];
          for (var i = 0; i < obj.length; i++) arr.push(extractProps(obj[i]));
          return JSON.stringify(arr, null, 2);
        }
        return JSON.stringify(extractProps(obj), null, 2);
      })()
      """
  }

  private func jsonLiteral<T: Encodable>(_ value: T) throws -> String {
    String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
      .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
      .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
  }

  private func executeJxa(_ code: String) throws {
    let result = try Subprocess.run(
      executable: "/usr/bin/osascript", arguments: ["-l", "JavaScript", "-"], input: Data(code.utf8))

    if let outputString = String(data: result.stdout, encoding: .utf8), !outputString.isEmpty {
      let output = TerminalText.escapeForTerminal(outputString, fileDescriptor: STDOUT_FILENO)
      print(output, terminator: "")
    }

    if result.status != 0 {
      if let errorString = String(data: result.stderr, encoding: .utf8), !errorString.isEmpty {
        let diagnostic = TerminalText.escapeForTerminal(errorString, fileDescriptor: STDERR_FILENO)
        throw ValidationError("JXA execution failed: \(diagnostic)")
      } else {
        throw ValidationError("JXA execution failed with exit code \(result.status)")
      }
    }
  }
}

private class SdefParser: NSObject, XMLParserDelegate {
  private var elementsRemaining = 50_000
  private var commands: [String: OsaCommand.Sdef.Command] = [:]
  private var properties: [String: OsaCommand.Sdef.Property] = [:]
  private var classes: [String: OsaCommand.Sdef.Class] = [:]

  private var currentClassName: String?
  private var currentClassProps: [String] = []
  private var currentCommandName: String?
  private var currentCommandParams: [String: OsaCommand.Sdef.Command.Parameter] = [:]
  private var currentCommandResult: String?

  func parse(_ data: Data) throws -> OsaCommand.Sdef {
    let parser = XMLParser(data: data)
    parser.delegate = self
    parser.shouldResolveExternalEntities = false
    guard parser.parse(), elementsRemaining >= 0 else {
      let message = elementsRemaining < 0
        ? "The scripting dictionary exceeds 50,000 XML elements."
        : "Could not parse the scripting dictionary."
      throw ValidationError(message)
    }
    return OsaCommand.Sdef(commands: commands, properties: properties, classes: classes)
  }

  func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
              qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
    elementsRemaining -= 1
    guard elementsRemaining >= 0 else {
      parser.abortParsing()
      return
    }
    switch elementName {
    case "class":
      if let name = attributeDict["name"] {
        currentClassName = name
        currentClassProps = []
      }

    case "command":
      if let name = attributeDict["name"] {
        currentCommandName = toCamelCase(name)
        currentCommandParams = [:]
        currentCommandResult = nil
      }

    case "property":
      guard let name = attributeDict["name"] else { return }
      let camelName = toCamelCase(name)

      if currentClassName != nil {
        currentClassProps.append(camelName)
      }

      if currentClassName == "application" {
        let access = attributeDict["access"] == "r" ? "r" : "rw"
        let type = attributeDict["type"]
        properties[camelName] = OsaCommand.Sdef.Property(access: access, type: type)
      }

    case "direct-parameter":
      if let name = attributeDict["name"] {
        let camelName = toCamelCase(name)
        let optional = attributeDict["optional"] == "yes"
        currentCommandParams[camelName] = OsaCommand.Sdef.Command.Parameter(optional: optional)
      } else {
        let optional = attributeDict["optional"] == "yes"
        currentCommandParams["_"] = OsaCommand.Sdef.Command.Parameter(optional: optional)
      }

    case "parameter":
      if let name = attributeDict["name"] {
        let camelName = toCamelCase(name)
        let optional = attributeDict["optional"] == "yes"
        currentCommandParams[camelName] = OsaCommand.Sdef.Command.Parameter(optional: optional)
      }

    case "result":
      currentCommandResult = attributeDict["type"]

    default:
      break
    }
  }

  func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
              qualifiedName qName: String?) {
    switch elementName {
    case "class":
      if let name = currentClassName {
        classes[name] = OsaCommand.Sdef.Class(properties: currentClassProps)
      }
      currentClassName = nil

    case "command":
      if let name = currentCommandName {
        commands[name] = OsaCommand.Sdef.Command(
          parameters: currentCommandParams,
          result: currentCommandResult
        )
      }
      currentCommandName = nil

    default:
      break
    }
  }

  private func toCamelCase(_ str: String) -> String {
    let words = str.split(separator: " ")
    guard let first = words.first else { return str }
    let rest = words.dropFirst().map { $0.capitalized }
    return String(first).lowercased() + rest.joined()
  }
}
