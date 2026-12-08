@preconcurrency import ApplicationServices
import AppKit
import ArgumentParser
import Core
import Foundation

struct WatchCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "watch",
    abstract: "Watch accessibility notifications from all elements",
    discussion: """
      Monitors accessibility notifications from all running applications and prints them in real-time.

      Performs a shallow traversal of each app's accessibility tree and registers for notifications
      within a per-app limit.

      Filtering: Use logfmt-style queries to filter output
        field=value           # Exact match
        field!=value          # Not equal
        field~pattern         # Glob pattern (* and ?)
        field!~pattern        # Not matching pattern
        field>value           # Greater than (numeric)
        field<value           # Less than (numeric)

      Examples:
        kbdcmd watch                                  # Watch all apps
        kbdcmd watch --app Music                      # Watch only Music app
        kbdcmd watch --query 'app=Music'              # Filter by app
        kbdcmd watch -q 'app=Music' -q 'role!=AXStaticText'  # Multiple filters (AND)
        kbdcmd watch --query 'type~AXValue*'          # Pattern matching
        kbdcmd watch --timeout 10                     # Stop after 10 seconds
        kbdcmd watch --until 'type=AXWindowCreated'   # Stop when window created
      """
  )

  @Option(name: .long, help: "Maximum depth to traverse (default: 1)")
  var depth: Int = 1

  @Flag(name: .long, help: "Include element details in output")
  var verbose: Bool = false

  @Option(name: .shortAndLong, help: "Filter by app name (shorthand for app=<value>)")
  var app: [String] = []

  @Option(name: .shortAndLong, help: "Filter output with logfmt-style queries (e.g., app=Music role!=AXStaticText)")
  var query: [String] = []

  @Option(name: .long, help: "Stop after specified number of seconds")
  var timeout: Int?

  @Option(name: .long, help: "Stop when an event matches this query (e.g., type=AXValueChanged)")
  var until: [String] = []

  @Option(name: .shortAndLong, help: "Fields to output (e.g., -f time,app or -f _,label). Use _ for defaults (time,app,type,role,bounds). Available: time, app, type, role, desc, subrole, bounds, display, title, label, value")
  var field: [String] = []

  @Flag(name: .long, help: "Output in JSON format (one object per line)")
  var json: Bool = false

  @MainActor
  func run() async throws {
    try Permissions.checkAccessibility()

    // Combine --app values with --query values
    let allConditions = app.map { "app=\($0)" } + query
    let queryFilter = try allConditions.isEmpty ? nil : QueryFilter(conditions: allConditions)
    let untilFilter = try until.isEmpty ? nil : QueryFilter(conditions: until)

    // Parse fields: support both "-f time,app" and "-f time -f app"
    // Use "_" to insert default fields at that position
    let defaultFields = ["time", "app", "type", "role", "bounds"]
    let fields: [String]
    if field.isEmpty {
      fields = defaultFields
    } else {
      fields = field.flatMap { $0.split(separator: ",").map(String.init) }
        .flatMap { $0 == "_" ? defaultFields : [$0] }
    }

    let deadline = timeout.map { ContinuousClock.now.advanced(by: .seconds($0)) }
    let watcher = NotificationWatcher(
      maxDepth: depth,
      verbose: verbose,
      fields: fields,
      jsonOutput: json,
      queryFilter: queryFilter,
      untilFilter: untilFilter,
      deadline: deadline
    )

    defer { watcher.stop() }
    watcher.start()
    while !Task.isCancelled && !watcher.shouldStop {
      let nextCheck = ContinuousClock.now.advanced(by: .milliseconds(100))
      if let deadline, ContinuousClock.now >= deadline { break }
      try await Task.sleep(until: min(deadline ?? nextCheck, nextCheck), clock: .continuous)
    }
  }
}

private final class NotificationWatcher {
  private final class Registration {
    let observer: AXObserver
    var visited: Set<AXUIElement> = []
    var timeSpent: Duration = .zero
    init(_ observer: AXObserver) { self.observer = observer }
  }

  private static let maxElementsPerApp = 512
  private static let maxRegistrationTime: Duration = .seconds(2)
  private var observers: [pid_t: Registration] = [:]
  private var workspaceObservers: [NSObjectProtocol] = []
  private let maxDepth: Int
  private let verbose: Bool
  private let fields: [String]
  private let jsonOutput: Bool
  private let neededFields: Set<String>
  private let queryFilter: QueryFilter?
  private let untilFilter: QueryFilter?
  private let deadline: ContinuousClock.Instant?
  private(set) var shouldStop: Bool = false

  private static let allNotifications: [String] = [
    kAXWindowCreatedNotification,
    // Application notifications
    kAXApplicationActivatedNotification,
    kAXApplicationDeactivatedNotification,
    kAXApplicationHiddenNotification,
    kAXApplicationShownNotification,

    // Window notifications
    kAXWindowMovedNotification,
    kAXWindowResizedNotification,
    kAXWindowMiniaturizedNotification,
    kAXWindowDeminiaturizedNotification,
    kAXMainWindowChangedNotification,
    kAXFocusedWindowChangedNotification,

    // UI Element notifications
    kAXFocusedUIElementChangedNotification,
    kAXUIElementDestroyedNotification,
    kAXTitleChangedNotification,
    kAXValueChangedNotification,
    kAXSelectedTextChangedNotification,
    kAXSelectedChildrenChangedNotification,
    kAXSelectedRowsChangedNotification,
    kAXSelectedColumnsChangedNotification,
    kAXRowCountChangedNotification,
    kAXSelectedCellsChangedNotification,
    kAXUnitsChangedNotification,
    kAXSelectedChildrenMovedNotification,

    // Layout notifications
    kAXCreatedNotification,
    kAXMovedNotification,
    kAXResizedNotification,
    kAXLayoutChangedNotification,
    kAXAnnouncementRequestedNotification,

    // Menu notifications
    kAXMenuOpenedNotification,
    kAXMenuClosedNotification,
    kAXMenuItemSelectedNotification,

    // Drawer/sheet notifications
    kAXDrawerCreatedNotification,
    kAXSheetCreatedNotification,
    kAXHelpTagCreatedNotification,
  ]

  init(
    maxDepth: Int, verbose: Bool, fields: [String], jsonOutput: Bool = false,
    queryFilter: QueryFilter? = nil, untilFilter: QueryFilter? = nil,
    deadline: ContinuousClock.Instant?
  ) {
    self.maxDepth = maxDepth
    self.verbose = verbose
    self.fields = fields
    self.jsonOutput = jsonOutput
    self.queryFilter = queryFilter
    self.untilFilter = untilFilter
    self.deadline = deadline

    // Compute all fields needed for output and filtering
    var needed = Set(fields)
    if let filter = queryFilter {
      needed.formUnion(filter.usedFields)
    }
    if let filter = untilFilter {
      needed.formUnion(filter.usedFields)
    }
    self.neededFields = needed
  }

  func start() {
    Ax.setGlobalMessagingTimeout(0.025)
    if let deadline, ContinuousClock.now >= deadline { return }
    setupWorkspaceNotifications()
    setupObserversForRunningApps()
  }

  func stop() {
    removeObservers()
    removeWorkspaceNotifications()
  }

  private func setupWorkspaceNotifications() {
    let workspace = NSWorkspace.shared
    let launchObserver = workspace.notificationCenter.addObserver(
      forName: NSWorkspace.didLaunchApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
        return
      }
      self?.addObserverForApp(app, isLaunch: true)
    }
    workspaceObservers.append(launchObserver)

    let terminateObserver = workspace.notificationCenter.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
        return
      }
      self?.removeObserverForApp(app.processIdentifier)
    }
    workspaceObservers.append(terminateObserver)
  }

  private func removeWorkspaceNotifications() {
    for observer in workspaceObservers {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
    workspaceObservers.removeAll()
  }

  private func setupObserversForRunningApps() {
    let runningApps = NSWorkspace.shared.runningApplications

    for app in runningApps {
      if let deadline, ContinuousClock.now >= deadline { break }
      addObserverForApp(app)
    }
  }

  private func addObserverForApp(_ app: NSRunningApplication, isLaunch: Bool = false) {
    guard app.activationPolicy == .regular, !shouldStop else { return }
    if let deadline, ContinuousClock.now >= deadline { return }

    let pid = app.processIdentifier
    let appName = app.localizedName ?? "Unknown"

    // Check if app matches query filter (if filtering by app)
    if let filter = queryFilter, !filter.matchesApp(appName, deadline: deadline) {
      return
    }

    // Check if we already have an observer for this pid
    guard observers[pid] == nil else { return }

    var observer: AXObserver?
    let result = AXObserverCreate(
      pid,
      { (_, element, notification, refcon) in
        guard let refcon = refcon else { return }
        let watcher = Unmanaged<NotificationWatcher>.fromOpaque(refcon).takeUnretainedValue()
        watcher.handleNotification(element: element, notification: notification as String)
      },
      &observer
    )

    guard result == .success, let observer = observer else {
      return
    }

    let appElement = AXUIElementCreateApplication(pid)
    let entry = Registration(observer)
    let elementCount = traverseAndRegister(root: appElement, entry: entry)

    CFRunLoopAddSource(
      CFRunLoopGetCurrent(),
      AXObserverGetRunLoopSource(observer),
      .defaultMode
    )

    observers[pid] = entry

    if isLaunch {
      let displayedName = TerminalText.escapeControls(appName)
      if verbose {
        diagnostic("[\(timestamp())] Launch detected: \(displayedName) (pid: \(pid)) - \(elementCount) elements")
      } else {
        diagnostic("[\(timestamp())] Launch detected: \(displayedName)")
      }
    }
  }

  private func traverseAndRegister(root: AXUIElement, entry: Registration) -> Int {
    let previouslyVisited = entry.visited.count
    let available = Self.maxElementsPerApp - previouslyVisited
    let remaining = Self.maxRegistrationTime - entry.timeSpent
    guard available > 0, remaining > .zero, !entry.visited.contains(root) else { return 0 }
    let start = ContinuousClock.now
    defer { entry.timeSpent += start.duration(to: .now) }
    let batchEnd = start.advanced(by: min(remaining, .milliseconds(250)))
    let end = min(deadline ?? batchEnd, batchEnd)
    var budget = AXTree.Budget(limits: .init(
      maxDepth: min(max(0, maxDepth), 32), maxNodes: available, maxChildren: 128, deadline: end))
    var pending = [(root, 0)]
    let refcon = Unmanaged.passUnretained(self).toOpaque()

    while budget.canVisitMore, let (element, depth) = pending.popLast() {
      guard budget.visit(element, depth: depth), entry.visited.insert(element).inserted else { continue }
      for notification in Self.allNotifications {
        guard setTimeout(for: element, until: end) else { return entry.visited.count - previouslyVisited }
        let result = AXObserverAddNotification(entry.observer, element, notification as CFString, refcon)
        if result == .cannotComplete { return entry.visited.count - previouslyVisited }
      }
      if setTimeout(for: element, until: end) {
        pending.append(contentsOf: budget.children(of: element, depth: depth).reversed().map { ($0, depth + 1) })
      }
    }
    return entry.visited.count - previouslyVisited
  }

  private func setTimeout(for element: AXUIElement, until end: ContinuousClock.Instant) -> Bool {
    let remaining = ContinuousClock.now.duration(to: end)
    guard remaining > .zero else { return false }
    let capped = min(remaining, .milliseconds(25)).components
    let seconds = Float(capped.attoseconds) / 1e18
    return AXUIElementSetMessagingTimeout(element, seconds) == .success
  }

  private func removeObserverForApp(_ pid: pid_t) {
    guard let entry = observers.removeValue(forKey: pid) else {
      return
    }

    CFRunLoopRemoveSource(
      CFRunLoopGetCurrent(),
      AXObserverGetRunLoopSource(entry.observer),
      .defaultMode
    )
  }

  private func removeObservers() {
    for entry in observers.values {
      CFRunLoopRemoveSource(
        CFRunLoopGetCurrent(),
        AXObserverGetRunLoopSource(entry.observer),
        .defaultMode
      )
    }
    observers.removeAll()
  }

  private func handleNotification(element: AXUIElement, notification: String) {
    guard !shouldStop else { return }
    if let deadline, ContinuousClock.now >= deadline { return }
    var pid: pid_t = 0
    AXUIElementGetPid(element, &pid)
    // When a new window is created, traverse and register notifications on its elements
    if notification == kAXWindowCreatedNotification, let entry = observers[pid] {
      let elementCount = traverseAndRegister(root: element, entry: entry)
      if verbose {
        let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "Unknown"
        diagnostic("[\(timestamp())] New window in \(TerminalText.escapeControls(appName)) - registered \(elementCount) elements")
      }
    }

    // Only query attributes that are needed for output or filtering
    let bounds = neededFields.contains("bounds") || neededFields.contains("display") ? getBounds(element) : nil
    let display = neededFields.contains("display") ? bounds.flatMap { getDisplayIndex(for: $0.origin) } : nil

    let notif = WatchNotification(
      time: timestamp(),
      type: extractNotificationType(notification),
      app: NSRunningApplication(processIdentifier: pid)?.localizedName ?? "Unknown",
      role: neededFields.contains("role") ? (getAttr(element, kAXRoleAttribute) ?? "Unknown") : "Unknown",
      desc: neededFields.contains("desc") ? getAttr(element, kAXRoleDescriptionAttribute) : nil,
      subrole: neededFields.contains("subrole") ? getAttr(element, kAXSubroleAttribute) : nil,
      title: neededFields.contains("title") ? getAttr(element, kAXTitleAttribute) : nil,
      label: neededFields.contains("label") ? getAttr(element, kAXDescriptionAttribute) : nil,
      value: neededFields.contains("value") ? getAttr(element, kAXValueAttribute) : nil,
      bounds: bounds,
      display: display
    )

    // Apply query filter before outputting
    if let filter = queryFilter {
      guard filter.matches(notif, deadline: deadline) else { return }
    }

    let message = jsonOutput ? notif.formatJSON(fields: fields) : notif.format(fields: fields)
    if let deadline, ContinuousClock.now >= deadline { return }
    output(message)

    // Check if we should stop (after outputting the matching event)
    if let untilFilter = untilFilter, untilFilter.matches(notif, deadline: deadline) {
      shouldStop = true
    }
  }

  private func getAttr(_ element: AXUIElement, _ attr: String) -> String? {
    if let deadline, !setTimeout(for: element, until: deadline) { return nil }
    var value: AnyObject?
    guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success else {
      return nil
    }
    return value as? String
  }

  private func getBounds(_ element: AXUIElement) -> CGRect? {
    var posValue: AnyObject?
    var sizeValue: AnyObject?
    guard deadline.map({ setTimeout(for: element, until: $0) }) != false,
          AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posValue) == .success,
          deadline.map({ setTimeout(for: element, until: $0) }) != false,
          AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
          let posValue, let sizeValue,
          CFGetTypeID(posValue) == AXValueGetTypeID(),
          CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
      return nil
    }
    var point = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(posValue as! AXValue, .cgPoint, &point),
          AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else {
      return nil
    }
    let rect = CGRect(origin: point, size: size)
    return rect.integerBounds == nil ? nil : rect
  }

  /// Returns the display index (0 = main) containing the given point.
  /// Note: This returns physical display index, not macOS Space ID.
  /// Space IDs require private APIs (CGSConnection/SkyLight) which we don't use.
  private func getDisplayIndex(for point: CGPoint) -> Int? {
    let screens = NSScreen.screens
    for (index, screen) in screens.enumerated() {
      if screen.frame.contains(point) {
        return index
      }
    }
    return nil
  }

  private func extractNotificationType(_ notification: String) -> String {
    // Convert "kAXValueChangedNotification" -> "AXValueChanged"
    // Remove "k" prefix and "Notification" suffix
    var result = notification
    if result.hasPrefix("k") {
      result = String(result.dropFirst())
    }
    if result.hasSuffix("Notification") {
      result = String(result.dropLast("Notification".count))
    }
    return result
  }

  private func timestamp() -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss.SSS"
    return formatter.string(from: Date())
  }

  private func output(_ message: String) {
    print(message)
    fflush(stdout)
  }

  private func diagnostic(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
  }
}

private struct WatchNotification {
  let time: String
  let type: String
  let app: String
  let role: String
  let desc: String?
  let subrole: String?
  let title: String?
  let label: String?
  let value: String?
  let bounds: CGRect?
  let display: Int?

  func field(_ name: String) -> String? {
    switch name {
    case "time": return time
    case "type": return type
    case "app": return app
    case "role": return role
    case "desc": return desc
    case "subrole": return subrole
    case "title": return title
    case "label": return label
    case "value": return value
    case "bounds": return bounds.flatMap { formatBounds($0) }
    case "display": return display.map { String($0) }
    default: return nil
    }
  }

  private func formatBounds(_ rect: CGRect) -> String? {
    guard let bounds = rect.integerBounds else { return nil }
    return "\(bounds.x),\(bounds.y),\(bounds.width),\(bounds.height)"
  }

  func format(fields: [String], truncateLength: Int = 50) -> String {
    var parts: [String] = []

    for fieldName in fields {
      let value = field(fieldName) ?? ""
      let field = TerminalText.quoteField(truncate(value, max: truncateLength))
      parts.append("\(fieldName)=\(field)")
    }

    return parts.joined(separator: "\t")
  }

  func formatJSON(fields: [String]) -> String {
    var dict: [String: Any] = [:]

    for fieldName in fields {
      if fieldName == "bounds", let b = bounds?.integerBounds {
        dict["bounds"] = [b.x, b.y, b.width, b.height]
      } else if fieldName == "display", let d = display {
        dict["display"] = d
      } else if let value = field(fieldName) {
        dict[fieldName] = value
      }
    }

    guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else {
      return "{}"
    }
    return TerminalText.escapeJSON(data)
  }

  private func truncate(_ string: String, max: Int) -> String {
    string.count > max ? String(string.prefix(max)) + "..." : string
  }
}

private struct QueryFilter {
  enum MatchOperator {
    case equals
    case notEquals
    case glob
    case notGlob
    case greaterThan
    case lessThan
  }

  struct Condition {
    let field: String
    let op: MatchOperator
    let pattern: String

    func matches(_ notification: WatchNotification, deadline: ContinuousClock.Instant?) -> Bool {
      guard let value = notification.field(field) else { return false }
      return matchesValue(value, deadline: deadline)
    }

    func matchesValue(_ value: String, deadline: ContinuousClock.Instant?) -> Bool {
      if let deadline, ContinuousClock.now >= deadline { return false }
      switch op {
      case .equals:
        return value == pattern
      case .notEquals:
        return value != pattern
      case .glob:
        return WatchGlob.matches(value, pattern: pattern, deadline: deadline) == true
      case .notGlob:
        return WatchGlob.matches(value, pattern: pattern, deadline: deadline) == false
      case .greaterThan:
        return (Double(value) ?? 0) > (Double(pattern) ?? 0)
      case .lessThan:
        return (Double(value) ?? 0) < (Double(pattern) ?? 0)
      }
    }
  }

  let conditions: [Condition]

  init(conditions: [String]) throws {
    var parsed: [Condition] = []
    for condition in conditions {
      let parts = condition.split(separator: " ", omittingEmptySubsequences: true)
      for part in parts {
        let condition = try QueryFilter.parseCondition(String(part))
        parsed.append(condition)
      }
    }
    self.conditions = parsed
  }

  static func parseCondition(_ condition: String) throws -> Condition {
    let operators: [(String, MatchOperator)] = [
      ("!=", .notEquals),
      ("!~", .notGlob),
      ("<=", .lessThan),
      (">=", .greaterThan),
      ("=", .equals),
      ("~", .glob),
      (">", .greaterThan),
      ("<", .lessThan),
    ]

    for (opString, op) in operators {
      guard let range = condition.range(of: opString) else { continue }
      let field = String(condition[..<range.lowerBound])
      var pattern = String(condition[range.upperBound...])

      // Validate field name (non-empty, alphanumeric + underscore)
      guard !field.isEmpty && field.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else {
        throw NSError(domain: "QueryFilter", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid field name: '\(field)'. Must be alphanumeric."])
      }

      // Check for invalid double operators like ==
      if opString == "=" && pattern.hasPrefix("=") {
        throw NSError(domain: "QueryFilter", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid operator '=='. Did you mean '='? Use operators: =, !=, ~, !~, >, <"])
      }

      // Remove surrounding quotes if present
      if pattern.hasPrefix("\"") && pattern.hasSuffix("\"") {
        pattern = String(pattern.dropFirst().dropLast())
      }

      return Condition(field: field, op: op, pattern: pattern)
    }

    throw NSError(domain: "QueryFilter", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid query condition: '\(condition)'. Use operators: =, !=, ~, !~, >, <"])
  }

  func matches(_ notification: WatchNotification, deadline: ContinuousClock.Instant?) -> Bool {
    conditions.allSatisfy { $0.matches(notification, deadline: deadline) }
  }

  func matchesApp(_ appName: String, deadline: ContinuousClock.Instant?) -> Bool {
    let appConditions = conditions.filter { $0.field == "app" }
    guard !appConditions.isEmpty else { return true }
    return appConditions.allSatisfy { $0.matchesValue(appName, deadline: deadline) }
  }

  var usedFields: Set<String> {
    Set(conditions.map { $0.field })
  }
}
