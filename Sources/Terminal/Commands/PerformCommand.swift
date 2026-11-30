@preconcurrency import ApplicationServices
import AppKit
import ArgumentParser
import Carbon
import Core
import Foundation

struct PerformCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "perform",
    abstract: "Perform accessibility actions or type text",
    discussion: """
      Performs an accessibility action on an element at the specified coordinates,
      types text at the current focus, presses a special key, or performs a mouse click.

      Examples:
        kbdcmd perform click @100,200                     # Mouse click at coordinates
        kbdcmd perform click @100,200,50,30               # Click center of bounds (125,215)
        kbdcmd perform move @100,200                      # Move cursor to coordinates (hover)
        kbdcmd perform AXPress @100,200                   # Trigger AXPress on element
        kbdcmd perform AXPress @100,200 --app Spotify     # AXPress in specific app's window
        kbdcmd perform AXShowMenu @100,200                # Show context menu
        kbdcmd perform type "Hello World"                 # Type text at current focus
        kbdcmd perform type "<ctrl-a>" "<ctrl-k>" "hello" # Chords and text with 50ms delay
        kbdcmd perform type "<cmd-c>" "<cmd-v>"           # Copy and paste
        kbdcmd perform key return                         # Press Enter/Return key
        kbdcmd perform key tab                            # Press Tab key
        kbdcmd perform --menu "New Window"                # Perform menu action by name
        kbdcmd perform --menu "Shell > New Window"        # Perform menu action by path
        kbdcmd perform --menu "Quit" --app Finder         # Perform menu action in specific app

      Coordinates require @ prefix: @x,y or @x,y,w,h (bounds, clicks center).
      Type operation supports chords (<modifier-key>) and plain text.
      Modifiers: ctrl/c, alt/opt/m, shift/s, cmd/super/win. Separator: - or +.
      """
  )

  @Argument(help: "Operation: click, move, type, key, or an AX action (e.g., AXPress, AXShowMenu)")
  var operation: String = ""

  @Argument(parsing: .remaining, help: "Coordinates, text/chords for type, or key name")
  var operands: [String] = []

  @Option(name: .shortAndLong, help: "Focus and target an app by exact name or bundle ID")
  var app: String?

  @Option(name: .long, help: "Target specific window by title (AX actions only, auto-detected if omitted)")
  var title: String?

  @Option(name: .long, help: "Target specific app by process ID (AX actions only, auto-detected if omitted)")
  var pid: pid_t?

  @Option(name: .long, help: "Target specific window by CGWindowID (AX actions only, auto-detected if omitted)")
  var cgid: Int?

  @Flag(name: .long, help: "Print debug information")
  var debug: Bool = false

  @Flag(name: .long, help: "Run walker command after action completes (0.2s delay)")
  var walk: Bool = false

  @Flag(name: .long, help: "Perform the action twice (e.g., double-click)")
  var double: Bool = false

  @Option(name: .long, help: "Delay between keystrokes in seconds (default: 0.05, type operation only)")
  var delay: Double = 0.05

  @Option(name: .long, help: "Wait time in seconds before starting (type operation only)")
  var wait: Double = 0

  @Flag(name: .long, help: "Clear input field before typing (select all + delete)")
  var clear: Bool = false

  @Option(name: .long, help: "Perform menu item action by name (e.g., \"New Window\" or \"File > New Window\")")
  var menu: String?

  @MainActor
  func run() async throws {
    // Validate filter exclusivity
    let filterCount = [app != nil, title != nil, pid != nil, cgid != nil].filter { $0 }.count
    if filterCount > 1 {
      throw ValidationError("--app, --title, --pid, and --cgid are mutually exclusive")
    }

    let op = operation.lowercased()
    if menu != nil || ["type", "key", "click", "move"].contains(op) {
      guard title == nil, pid == nil, cgid == nil else {
        throw ValidationError("Use --app to target an application for menu, type, key, click, or move operations.")
      }
    }

    try Permissions.checkAccessibility()

    if let menuPath = menu {
      let target = try await focusRequestedApp()
      try performMenuAction(menuPath, in: target)
      return
    }

    guard !operation.isEmpty else {
      throw ValidationError("Operation required (click, move, type, key, or AX action)")
    }

    // Handle type operation
    if op == "type" {
      guard !operands.isEmpty else {
        throw ValidationError("Text argument required for type operation")
      }
      let items = try KeystrokeParser.parseMultiple(operands)
      if wait > 0 {
        sleepSeconds(wait)
      }
      let processID = try await focusRequestedApp()?.processIdentifier
      if clear {
        try KeyEmitter.emit(cmd(.char("a")), to: processID)
        usleep(20000)
        try KeyEmitter.emit(Keystroke(.delete), to: processID)
        usleep(50000)
      }
      try KeyEmitter.emit(items, delay: delay, to: processID)
      return
    }

    // Handle key operation
    if op == "key" {
      guard let keyName = operands.first else {
        throw ValidationError("Key name required for key operation")
      }
      try await performKeyPress(keyName)
      return
    }

    // Handle click operation
    if op == "click" {
      guard let coords = operands.first else {
        throw ValidationError("Coordinates required for click operation")
      }
      try await performClick(coords)
      return
    }

    // Handle move operation
    if op == "move" {
      guard let coords = operands.first else {
        throw ValidationError("Coordinates required for move operation")
      }
      try await performMove(coords)
      return
    }

    // Assume it's an AX action (e.g., AXPress, AXShowMenu)
    let actionName = operation  // Use original case for AX actions
    guard let coords = operands.first else {
      throw ValidationError("Coordinates required for \(actionName) action")
    }

    let (point, targetBounds) = try parseCoordinates(coords)
    let x = point.x
    let y = point.y

    // Get the target window
    let root: AXUIElement
    if let targetApp = try await focusRequestedApp() {
      guard let window = WindowFinder.findWindowAndApp(pid: targetApp.processIdentifier)?.window else {
        throw ValidationError("No window found for app \(TerminalText.quoteField(app ?? ""))")
      }
      root = window
    } else if let titleFilter = title {
      guard let window = findWindowByTitle(titleFilter) else {
        throw ValidationError("No window found with title '\(titleFilter)'")
      }
      root = window
    } else if let pidFilter = pid {
      guard let window = findWindowByPid(pidFilter) else {
        throw ValidationError("No window found for pid \(pidFilter)")
      }
      root = window
    } else if let cgidFilter = cgid {
      guard let window = findWindowByCGID(CGWindowID(cgidFilter)) else {
        throw ValidationError("No window found with cgid \(cgidFilter)")
      }
      root = window
    } else {
      // Auto-detect window at coordinates
      guard let (window, runningApp) = findWindowAtPoint(point) else {
        throw ValidationError("No window found at (\(Int(x)),\(Int(y)))")
      }
      AXUIElementPerformAction(window, kAXRaiseAction as CFString)
      runningApp.activate()
      usleep(50000)
      root = window
    }

    // Find element at coordinates that supports the action
    if debug {
      print("Looking for action '\(actionName)' at (\(Int(x)),\(Int(y)))")
    }
    let (element, availableActions) = findElementAtPoint(root: root, point: point, action: actionName, targetBounds: targetBounds, debug: debug)
    guard let element = element else {
      if availableActions.isEmpty {
        throw ValidationError("No element found at (\(Int(x)),\(Int(y)))")
      } else {
        let actions = availableActions.map { TerminalText.escapeControls($0) }.joined(separator: ", ")
        throw ValidationError("Action '\(actionName)' not available. Available: \(actions)")
      }
    }

    // Get CGID before performing action (for --walk)
    let windowCGID = root.containingWindowId() ?? CGWindowID()

    // Perform the action
    let result = AXUIElementPerformAction(element, actionName as CFString)
    // Allow cannotComplete (-25204) and attributeUnsupported (-25205) since the action often succeeds
    // but the UI changes before confirmation can be obtained (e.g., opening a new tab in Ghostty)
    if result != .success && result != .cannotComplete && result != .attributeUnsupported {
      throw ValidationError("Failed to perform action '\(actionName)': error \(result.rawValue)")
    }

    print("Performed \(actionName) at (\(Int(x)),\(Int(y)))")

    // Run walker if --walk flag is set
    if walk && windowCGID != 0 {
      usleep(500000)  // 0.5s delay
      let walker = try TreeCommand.parse(["--cgid", String(windowCGID)])
      try await walker.run()
    }
  }

  @MainActor
  private func performKeyPress(_ keyName: String) async throws {
    guard let key = KeystrokeParser.specialKey(named: keyName) else {
      let validKeys = KeystrokeParser.specialKeyNames.joined(separator: ", ")
      throw ValidationError("Unknown key '\(keyName)'. Valid keys: \(validKeys)")
    }

    let processID = try await focusRequestedApp()?.processIdentifier
    try KeyEmitter.emit(Keystroke(key), to: processID)

    print("Pressed: \(keyName)")
  }

  @MainActor
  private func performClick(_ coords: String) async throws {
    let (point, _) = try parseCoordinates(coords)
    let x = point.x
    let y = point.y

    // Ensure target app is frontmost if specified
    let target = try await focusRequestedApp()
    if let target {
      try requireTarget(target, at: point)
    } else if let (window, runningApp) = findWindowAtPoint(point) {
      // Raise and activate the window at coordinates
      AXUIElementPerformAction(window, kAXRaiseAction as CFString)
      runningApp.activate()
      usleep(50000)
    }

    guard let source = CGEventSource(stateID: .hidSystemState) else {
      throw ValidationError("Failed to create event source")
    }

    // Move mouse to position first (some apps need this)
    if let moveEvent = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                mouseCursorPosition: point, mouseButton: .left) {
      post(moveEvent, to: target)
      usleep(10000) // 10ms delay
    }

    // Mouse down
    guard let mouseDown = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                   mouseCursorPosition: point, mouseButton: .left) else {
      throw ValidationError("Failed to create mouse down event")
    }

    // Mouse up
    guard let mouseUp = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                                 mouseCursorPosition: point, mouseButton: .left) else {
      throw ValidationError("Failed to create mouse up event")
    }

    post(mouseDown, to: target)
    usleep(50000) // 50ms delay between down and up
    post(mouseUp, to: target)

    if double {
      usleep(50000) // 50ms delay before second click
      if let target { try requireTarget(target, at: point) }
      post(mouseDown, to: target)
      usleep(50000)
      post(mouseUp, to: target)
      print("Double-clicked at (\(Int(x)),\(Int(y)))")
    } else {
      print("Clicked at (\(Int(x)),\(Int(y)))")
    }
  }

  @MainActor
  private func performMove(_ coords: String) async throws {
    let (point, _) = try parseCoordinates(coords)
    let x = point.x
    let y = point.y

    // Ensure target app is frontmost if specified
    let target = try await focusRequestedApp()
    if let target {
      try requireTarget(target, at: point)
    } else if let (window, runningApp) = findWindowAtPoint(point) {
      // Raise and activate the window at coordinates
      AXUIElementPerformAction(window, kAXRaiseAction as CFString)
      runningApp.activate()
      usleep(100000)
    }

    // Use CGWarpMouseCursorPosition for reliable cursor movement
    CGWarpMouseCursorPosition(point)

    // Also post a mouse move event to trigger hover effects
    if let source = CGEventSource(stateID: .hidSystemState),
       let moveEvent = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                mouseCursorPosition: point, mouseButton: .left) {
      post(moveEvent, to: target)
    }

    print("Moved to (\(Int(x)),\(Int(y)))")
  }

  private func performMenuAction(_ menuPath: String, in app: NSRunningApplication?) throws {
    // Parse menu path: "File > New Window" or just "New Window"
    let components = menuPath.split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces) }

    // Get the target app
    guard let targetApp = app ?? NSWorkspace.shared.frontmostApplication else {
      throw ValidationError("No frontmost application")
    }

    let axApp = AXUIElementCreateApplication(targetApp.processIdentifier)

    // Get the menu bar
    var menuBarRef: AnyObject?
    guard AXUIElementCopyAttributeValue(axApp, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
          let menuBar = menuBarRef,
          CFGetTypeID(menuBar) == AXUIElementGetTypeID() else {
      throw ValidationError("Could not access menu bar for \(TerminalText.quoteField(targetApp.localizedName ?? "app"))")
    }

    let menuBarElement = menuBar as! AXUIElement

    // Get menu bar items (top-level menus like File, Edit, etc.)
    var menuBarItemsRef: AnyObject?
    guard AXUIElementCopyAttributeValue(menuBarElement, kAXChildrenAttribute as CFString, &menuBarItemsRef) == .success,
          let menuBarItems = menuBarItemsRef as? [AXUIElement] else {
      throw ValidationError("Could not get menu bar items")
    }

    // Find the menu item
    let menuItem: AXUIElement?

    if components.count == 1 {
      // Search all menus for the item
      menuItem = findMenuItemByName(components[0], in: menuBarItems)
    } else {
      // Navigate through the menu path
      menuItem = findMenuItemByPath(components, in: menuBarItems)
    }

    guard let item = menuItem else {
      throw ValidationError("Menu item '\(menuPath)' not found")
    }

    // Check if enabled
    var enabledRef: AnyObject?
    if AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enabledRef) == .success,
       let enabled = enabledRef as? Bool, !enabled {
      throw ValidationError("Menu item '\(menuPath)' is disabled")
    }

    // Perform AXPress on the menu item
    let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
    if result != .success {
      throw ValidationError("Failed to perform menu action '\(menuPath)': error \(result.rawValue)")
    }

    print("Performed menu action: \(menuPath)")
  }

  private func findMenuItemByName(_ name: String, in menuBarItems: [AXUIElement]) -> AXUIElement? {
    // Skip the Apple menu (first item) and search through all menus
    for menuBarItem in menuBarItems {
      // Get the menu for this menu bar item
      var menuRef: AnyObject?
      guard AXUIElementCopyAttributeValue(menuBarItem, kAXChildrenAttribute as CFString, &menuRef) == .success,
            let menus = menuRef as? [AXUIElement],
            let menu = menus.first else {
        continue
      }

      // Search this menu's items
      if let found = searchMenuForItem(name, in: menu) {
        return found
      }
    }
    return nil
  }

  private func searchMenuForItem(_ name: String, in menu: AXUIElement) -> AXUIElement? {
    var childrenRef: AnyObject?
    guard AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute as CFString, &childrenRef) == .success,
          let children = childrenRef as? [AXUIElement] else {
      return nil
    }

    for child in children {
      // Get the title
      var titleRef: AnyObject?
      if AXUIElementCopyAttributeValue(child, kAXTitleAttribute as CFString, &titleRef) == .success,
         let title = titleRef as? String {
        if title.localizedCaseInsensitiveCompare(name) == .orderedSame {
          return child
        }
      }

      // Check for submenu
      var submenuRef: AnyObject?
      if AXUIElementCopyAttributeValue(child, kAXChildrenAttribute as CFString, &submenuRef) == .success,
         let submenus = submenuRef as? [AXUIElement],
         let submenu = submenus.first {
        if let found = searchMenuForItem(name, in: submenu) {
          return found
        }
      }
    }
    return nil
  }

  private func findMenuItemByPath(_ components: [String], in menuBarItems: [AXUIElement]) -> AXUIElement? {
    guard !components.isEmpty else { return nil }

    let menuName = components[0]

    // Find the top-level menu
    for menuBarItem in menuBarItems {
      var titleRef: AnyObject?
      if AXUIElementCopyAttributeValue(menuBarItem, kAXTitleAttribute as CFString, &titleRef) == .success,
         let title = titleRef as? String,
         title.localizedCaseInsensitiveCompare(menuName) == .orderedSame {

        // Get the menu
        var menuRef: AnyObject?
        guard AXUIElementCopyAttributeValue(menuBarItem, kAXChildrenAttribute as CFString, &menuRef) == .success,
              let menus = menuRef as? [AXUIElement],
              let menu = menus.first else {
          return nil
        }

        if components.count == 1 {
          return menuBarItem
        }

        // Navigate the remaining path
        return navigateMenuPath(Array(components.dropFirst()), in: menu)
      }
    }
    return nil
  }

  private func navigateMenuPath(_ components: [String], in menu: AXUIElement) -> AXUIElement? {
    guard !components.isEmpty else { return nil }

    var childrenRef: AnyObject?
    guard AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute as CFString, &childrenRef) == .success,
          let children = childrenRef as? [AXUIElement] else {
      return nil
    }

    let targetName = components[0]

    for child in children {
      var titleRef: AnyObject?
      if AXUIElementCopyAttributeValue(child, kAXTitleAttribute as CFString, &titleRef) == .success,
         let title = titleRef as? String,
         title.localizedCaseInsensitiveCompare(targetName) == .orderedSame {

        if components.count == 1 {
          return child
        }

        // Navigate into submenu
        var submenuRef: AnyObject?
        if AXUIElementCopyAttributeValue(child, kAXChildrenAttribute as CFString, &submenuRef) == .success,
           let submenus = submenuRef as? [AXUIElement],
           let submenu = submenus.first {
          return navigateMenuPath(Array(components.dropFirst()), in: submenu)
        }
      }
    }
    return nil
  }

  private func parseCoordinates(_ coords: String) throws -> (point: CGPoint, targetBounds: CGRect?) {
    // Coordinates must start with @ prefix
    guard coords.hasPrefix("@") else {
      throw ValidationError("Coordinates must start with @, e.g., @100,200 or @100,200,50,30")
    }

    let coordStr = String(coords.dropFirst())
    let parts = coordStr.split(separator: ",")

    if parts.count == 2 {
      // Simple x,y format
      guard let x = Double(parts[0].trimmingCharacters(in: .whitespaces)),
            let y = Double(parts[1].trimmingCharacters(in: .whitespaces)) else {
        throw ValidationError("Coordinates must be in format: x,y (e.g., 100,200)")
      }
      return (CGPoint(x: x, y: y), nil)
    } else if parts.count == 4 {
      // Bounds format: x,y,width,height - calculate center and preserve bounds
      guard let x = Double(parts[0].trimmingCharacters(in: .whitespaces)),
            let y = Double(parts[1].trimmingCharacters(in: .whitespaces)),
            let width = Double(parts[2].trimmingCharacters(in: .whitespaces)),
            let height = Double(parts[3].trimmingCharacters(in: .whitespaces)) else {
        throw ValidationError("Bounds must be in format: x,y,width,height (e.g., 100,200,50,30)")
      }
      let centerX = x + width / 2
      let centerY = y + height / 2
      let targetBounds = CGRect(x: x, y: y, width: width, height: height)
      return (CGPoint(x: centerX, y: centerY), targetBounds)
    } else {
      throw ValidationError("Coordinates must be x,y or bounds x,y,width,height")
    }
  }

  private func findElementAtPoint(root: AXUIElement, point: CGPoint, action: String, targetBounds: CGRect? = nil, debug: Bool = false) -> (element: AXUIElement?, availableActions: [String]) {
    var bestMatch: AXUIElement? = nil
    var bestArea: CGFloat = CGFloat.infinity
    var bestMatchActions: [String] = []

    var stack: [AXUIElement] = [root]

    while let element = stack.popLast() {
      // Get bounds first
      if let bounds = getBounds(element) {
        let actions = getActions(element)

        // When targetBounds is provided, search by bounds matching (for off-screen elements)
        // Otherwise, use point containment
        let shouldCheck: Bool
        if let target = targetBounds {
          // Match if bounds are approximately equal (within 2px tolerance)
          shouldCheck = abs(bounds.origin.x - target.origin.x) <= 2 &&
                        abs(bounds.origin.y - target.origin.y) <= 2 &&
                        abs(bounds.width - target.width) <= 2 &&
                        abs(bounds.height - target.height) <= 2
        } else {
          shouldCheck = bounds.contains(point)
        }

        if debug && shouldCheck {
          let role = TerminalText.escapeControls(getRole(element) ?? "unknown")
          let displayActions = actions.map { TerminalText.escapeControls($0) }
          print("  [\(role)] bounds=\(Int(bounds.origin.x)),\(Int(bounds.origin.y)),\(Int(bounds.width)),\(Int(bounds.height)) actions=\(displayActions) MATCH")
        }

        if shouldCheck {
          // Prefer smaller elements (more specific)
          let area = bounds.width * bounds.height
          if area < bestArea {
            bestMatch = element
            bestArea = area
            bestMatchActions = actions
          }
        }

        // When searching by bounds, traverse entire tree; otherwise only traverse if point is contained
        if targetBounds != nil || bounds.contains(point) {
          let children = getChildren(element)
          for child in children {
            stack.append(child)
          }
        }
      }
    }

    if let match = bestMatch, bestMatchActions.contains(action) {
      return (match, bestMatchActions)
    }
    return (nil, bestMatchActions)
  }

  private func getRole(_ element: AXUIElement) -> String? {
    var value: AnyObject?
    guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success else {
      return nil
    }
    return value as? String
  }

  private func findWindowByTitle(_ titleFilter: String) -> AXUIElement? {
    return WindowFinder.findWindowAndApp(title: titleFilter)?.window
  }

  private func findWindowByPid(_ pidFilter: pid_t) -> AXUIElement? {
    return WindowFinder.findWindowAndApp(pid: pidFilter)?.window
  }

  private func findWindowByCGID(_ targetCGID: CGWindowID) -> AXUIElement? {
    return WindowFinder.findWindowAndApp(cgid: targetCGID)?.window
  }

  private func findWindowAtPoint(_ point: CGPoint) -> (AXUIElement, NSRunningApplication)? {
    // Get all on-screen windows sorted by z-index (front to back)
    let windowsInfo = CGWindowListCopyWindowInfo(
      [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)

    guard let windowList = windowsInfo as? [[String: Any]] else {
      return nil
    }

    // Windows are already in z-order (front to back), find the topmost one containing the point
    for windowDict in windowList {
      guard let windowId = windowDict[kCGWindowNumber as String] as? CGWindowID,
            let pid = windowDict[kCGWindowOwnerPID as String] as? pid_t,
            let bounds = windowDict[kCGWindowBounds as String] as? [String: Any],
            let x = bounds["X"] as? CGFloat,
            let y = bounds["Y"] as? CGFloat,
            let width = bounds["Width"] as? CGFloat,
            let height = bounds["Height"] as? CGFloat else {
        continue
      }

      let windowRect = CGRect(x: x, y: y, width: width, height: height)

      // Check if point is within this window
      if windowRect.contains(point) {
        // Get the running app for this pid
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy == .regular else {
          continue
        }

        // Get AX window for this window ID
        let axApp = AXUIElementCreateApplication(pid)
        guard let axWindows = axApp.get(Ax.windowsAttr) else {
          continue
        }

        for axWindow in axWindows {
          if axWindow.containingWindowId() == windowId {
            return (axWindow, app)
          }
        }
      }
    }

    return nil
  }

  private func getChildren(_ element: AXUIElement) -> [AXUIElement] {
    var value: AnyObject?
    guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else {
      return []
    }
    return (value as? [AXUIElement]) ?? []
  }

  private func getActions(_ element: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(element, &names) == .success,
          let actionNames = names as? [String] else {
      return []
    }
    return actionNames
      .compactMap { $0.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) }
      .filter { $0.hasPrefix("AX") }
  }

  private func getBounds(_ element: AXUIElement) -> CGRect? {
    var posValue: AnyObject?
    var sizeValue: AnyObject?

    guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posValue) == .success,
          AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
          let pos = posValue,
          let size = sizeValue,
          CFGetTypeID(pos as CFTypeRef) == AXValueGetTypeID(),
          CFGetTypeID(size as CFTypeRef) == AXValueGetTypeID() else {
      return nil
    }

    var point = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(pos as! AXValue, .cgPoint, &point),
          AXValueGetValue(size as! AXValue, .cgSize, &sz) else {
      return nil
    }
    return CGRect(origin: point, size: sz)
  }

  @MainActor
  private func focusRequestedApp() async throws -> NSRunningApplication? {
    guard let app else { return nil }
    let workspace = NSWorkspace.shared
    let target: NSRunningApplication
    if let running = try WindowFinder.runningApplication(named: app) {
      target = running
    } else {
      let url = workspace.urlForApplication(withBundleIdentifier: app)
        ?? (app.contains("/") ? nil : ApplicationManager.resolve(app).map { URL(fileURLWithPath: $0) })
      guard let url else {
        throw ValidationError("Could not find application \(TerminalText.quoteField(app)). Use its exact name or bundle ID.")
      }
      do {
        target = try await workspace.openApplication(at: url, configuration: .init())
      } catch {
        let message = TerminalText.escapeControls(error.localizedDescription)
        throw ValidationError("Could not open application \(TerminalText.quoteField(app)): \(message)")
      }
    }

    if workspace.frontmostApplication?.processIdentifier != target.processIdentifier {
      target.activate()
      let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
      while workspace.frontmostApplication?.processIdentifier != target.processIdentifier,
        ContinuousClock.now < deadline, !target.isTerminated
      {
        try await Task.sleep(for: .milliseconds(25))
      }
    }
    guard workspace.frontmostApplication?.processIdentifier == target.processIdentifier else {
      throw ValidationError("Could not focus application \(TerminalText.quoteField(app))")
    }
    return target
  }

  private func requireTarget(_ target: NSRunningApplication, at point: CGPoint) throws {
    guard findWindowAtPoint(point)?.1.processIdentifier == target.processIdentifier,
      NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier
    else {
      throw ValidationError("Coordinates are outside the focused application \(TerminalText.quoteField(app ?? ""))")
    }
  }

  private func post(_ event: CGEvent, to target: NSRunningApplication?) {
    if let target {
      event.postToPid(target.processIdentifier)
    } else {
      event.post(tap: .cghidEventTap)
    }
  }
}
