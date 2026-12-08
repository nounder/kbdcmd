@preconcurrency import ApplicationServices
import AppKit
import ArgumentParser
import Core
import Foundation

private func isTreeName(_ name: String) -> Bool {
  let bytes = name.utf8
  guard let first = bytes.first, (65...90).contains(first) || (97...122).contains(first) else {
    return false
  }
  return bytes.dropFirst().allSatisfy { byte in
    switch byte {
    case 45, 48...57, 65...90, 97...122: return true
    default: return false
    }
  }
}

private final class AXRegistry {
  private var actionsCache: [ObjectIdentifier: [String]] = [:]
  private var boundsCache: [ObjectIdentifier: CGRect?] = [:]
  private var childrenCache: [ObjectIdentifier: [AXUIElement]] = [:]
  private var attrCache: [ObjectIdentifier: [String: AnyObject?]] = [:]
  private var attributeBudget = AXAttributeBudget()

  var attributesIncomplete: Bool { attributeBudget.isIncomplete }

  func getActions(_ element: AXUIElement) -> [String] {
    let key = ObjectIdentifier(element)
    if let cached = actionsCache[key] {
      return cached
    }
    var names: CFArray?
    guard attributeBudget.takeValue(),
          AXUIElementCopyActionNames(element, &names) == .success,
          let actionNames = names as NSArray? else {
      actionsCache[key] = []
      return []
    }
    let result = attributeBudget.names(actionNames)
      .compactMap { $0.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) }
      .filter { $0.hasPrefix("AX") && isTreeName($0) }
    actionsCache[key] = result
    return result
  }

  func getBounds(_ element: AXUIElement) -> CGRect? {
    let key = ObjectIdentifier(element)
    if let cached = boundsCache[key] {
      return cached
    }
    let result = computeBounds(element)
    boundsCache[key] = result
    return result
  }

  private func computeBounds(_ element: AXUIElement) -> CGRect? {
    guard let pos = getAttr(element, kAXPositionAttribute),
          let size = getAttr(element, kAXSizeAttribute),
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

  func getChildren(
    _ element: AXUIElement, depth: Int, visibleOnly: Bool, budget: inout AXTree.Budget
  ) -> [AXUIElement] {
    let key = ObjectIdentifier(element)
    if let cached = childrenCache[key] {
      return cached
    }
    let attr = visibleOnly ? kAXVisibleChildrenAttribute : kAXChildrenAttribute
    let result = budget.children(of: element, depth: depth, attribute: attr)
    childrenCache[key] = result
    return result
  }

  func getAttr(_ element: AXUIElement, _ attr: String) -> AnyObject? {
    let key = ObjectIdentifier(element)
    if let elementCache = attrCache[key], elementCache.keys.contains(attr) {
      return elementCache[attr] ?? nil
    }
    var rawValue: CFTypeRef?
    let value: AnyObject?
    if attributeBudget.takeValue(),
       AXUIElementCopyAttributeValue(element, attr as CFString, &rawValue) == .success,
       let rawValue
    {
      if let text = rawValue as? NSString {
        value = attributeBudget.text(text).map { $0 as NSString }
      } else if CFGetTypeID(rawValue) == AXValueGetTypeID() || rawValue is NSNumber {
        value = rawValue
      } else {
        value = nil
      }
    } else {
      value = nil
    }
    if attrCache[key] == nil {
      attrCache[key] = [:]
    }
    attrCache[key]![attr] = .some(value)
    return value
  }
}

private struct WalkerNode {
  let role: String
  let rawRole: String
  let depth: Int
  let nodeId: String
  let title: String?
  let value: String?
  let description: String?
  let roleDescription: String?
  let label: String?
  let bounds: CGRect?
  let actions: [String]
  let hasChildren: Bool
  let selected: Bool
}

enum OutputFormat: String, ExpressibleByArgument, CaseIterable {
  case indent
  case xml
}

struct TreeCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "tree",
    abstract: "Walk the accessibility tree",
    discussion: """
      Traverses the accessibility tree of the frontmost window and outputs it.

      Examples:
        kbdcmd tree                    # Walk focused window (indent format)
        kbdcmd tree --format xml       # Walk focused window (XML format)
        kbdcmd tree --max-depth 5      # Limit traversal to 5 levels deep
        kbdcmd tree --all-windows --invisible  # Walk entire app
        kbdcmd tree --title "My Doc"   # Walk window with matching title
        kbdcmd tree --pid 12345        # Walk window by process ID
      """
  )

  @Option(name: .long, help: "Output format: indent (default) or xml")
  var format: OutputFormat = .indent

  @Option(name: .long, help: "Maximum depth to traverse (default: 100)")
  var maxDepth: Int?

  @Option(name: .long, help: "Target window by CGWindowID (use window-list to find)")
  var cgid: Int?

  @Option(name: .shortAndLong, help: "Filter by application name or bundle ID")
  var app: String?

  @Option(name: .long, help: "Filter by window title")
  var title: String?

  @Option(name: .long, help: "Filter by process ID")
  var pid: pid_t?

  @Flag(name: .long, help: "Include element IDs")
  var id: Bool = false

  @Flag(inversion: .prefixedNo, help: "Include position and size information (default: on)")
  var bounds: Bool = true

  @Flag(name: .customLong("role-tag"), inversion: .prefixedNo, help: "Use human-readable tag names (default: on)")
  var roleTag: Bool = true

  @Flag(name: .long, help: "Traverse entire app instead of just focused window")
  var allWindows: Bool = false

  @Flag(name: .customLong("collapse-title"), inversion: .prefixedNo, help: "Hide description if same as title (default: on)")
  var collapseTitle: Bool = true

  @Flag(name: .customLong("inline-text"), inversion: .prefixedNo, help: "Render AXStaticText as quoted text nodes, concatenating consecutive text at same depth (default: on)")
  var inlineText: Bool = true

  @Flag(name: .customLong("scrollbar"), inversion: .prefixedNo, help: "Include scroll bar elements (default: off)")
  var scrollbar: Bool = false

  @Flag(inversion: .prefixedNo, help: "Include available actions (default: on)")
  var action: Bool = true

  @Option(name: .long, help: "Include actions matching pattern (glob: 'AX*', list: 'AXPress,AXScroll'). Default: 'AXPress,AXConfirm'")
  var actionP: String = "AXPress,AXConfirm"

  @Flag(name: .long, help: "Include action descriptions as values")
  var actionDesc: Bool = false

  @Flag(name: .customLong("tiny"), inversion: .prefixedNo, help: "Include tiny elements (width/height <= 5px) (default: off)")
  var tiny: Bool = false

  @Flag(name: .customLong("empty"), inversion: .prefixedNo, help: "Include empty groups and elements without text/attributes/actions (default: off)")
  var empty: Bool = false

  @Flag(name: .shortAndLong, help: "Show all elements without filtering (enables --scrollbar --tiny --empty --invisible)")
  var verbose: Bool = false

  @Flag(name: .long, help: "Include all children. By default, use only children the app reports as visible.")
  var invisible: Bool = false

  @MainActor
  func run() async throws {
    try Permissions.checkAccessibility()

    let filterCount = [cgid != nil, app != nil, title != nil, pid != nil].filter { $0 }.count
    if filterCount > 1 {
      throw ValidationError("--cgid, --app, --title, and --pid are mutually exclusive")
    }

    let actionMatcher: ((String) -> Bool)? = if action {
      { self.matchesFilter($0, pattern: self.actionP) }
    } else {
      nil
    }

    let root: AXUIElement

    if let cgid = cgid {
      guard let window = WindowFinder.findWindowAndApp(cgid: CGWindowID(cgid))?.window else {
        throw ValidationError("No window found with cgid \(cgid)")
      }
      root = window
    } else if let app = app {
      guard let window = try WindowFinder.findWindowAndApp(app: app)?.window else {
        throw ValidationError("No window found for app \(TerminalText.quoteField(app))")
      }
      root = window
    } else if let title = title {
      guard let window = try WindowFinder.uniqueWindowAndApp(title: title)?.window else {
        throw ValidationError("No window found with title '\(title)'")
      }
      root = window
    } else if let pid = pid {
      guard let window = WindowFinder.findWindowAndApp(pid: pid)?.window else {
        throw ValidationError("No window found for pid \(pid)")
      }
      root = window
    } else if allWindows {
      guard let app = NSWorkspace.shared.frontmostApplication else {
        throw ValidationError("No frontmost application found")
      }
      root = AXUIElementCreateApplication(app.processIdentifier)
    } else {
      guard let app = NSWorkspace.shared.frontmostApplication else {
        throw ValidationError("No frontmost application found")
      }
      let appElement = AXUIElementCreateApplication(app.processIdentifier)
      var focusedWindow: AnyObject?
      guard AXUIElementCopyAttributeValue(
        appElement,
        kAXFocusedWindowAttribute as CFString,
        &focusedWindow
      ) == .success,
            let window = focusedWindow,
            CFGetTypeID(window as CFTypeRef) == AXUIElementGetTypeID()
      else {
        throw ValidationError("No focused window found")
      }
      root = window as! AXUIElement
    }

    let registry = AXRegistry()
    let nodes = traverse(root: root, registry: registry, actionMatcher: actionMatcher)

    switch format {
    case .indent:
      printIndentFormat(nodes: nodes, actionMatcher: actionMatcher)
    case .xml:
      printXmlFormat(nodes: nodes, actionMatcher: actionMatcher)
    }
  }

  private func traverse(
    root: AXUIElement,
    registry: AXRegistry,
    actionMatcher: ((String) -> Bool)?
  ) -> [WalkerNode] {
    let includeScrollbar = verbose || scrollbar
    let includeTiny = verbose || tiny
    let includeEmpty = verbose || empty
    let visibleOnly = !(verbose || invisible)
    let depthLimit = min(maxDepth ?? 100, 256)
    var budget = AXTree.Budget(limits: .init(
      maxDepth: depthLimit, maxNodes: 5_000, maxChildren: 1_024,
      deadline: ContinuousClock.now.advanced(by: .seconds(5))))

    func buildNode(
      element: AXUIElement,
      depth: Int,
      nodeId: String
    ) -> (node: WalkerNode, hasMeaningfulContent: Bool)? {
      if depth > depthLimit {
        return nil
      }

      let rawRole = registry.getAttr(element, kAXRoleAttribute) as? String ?? "Unknown"

      if !includeScrollbar && rawRole == "AXScrollBar" {
        return nil
      }

      if !includeTiny {
        if let b = registry.getBounds(element) {
          if b.width <= 5 || b.height <= 5 {
            return nil
          }
        } else {
          return nil
        }
      }

      let children = depth < depthLimit
        ? registry.getChildren(element, depth: depth, visibleOnly: visibleOnly, budget: &budget) : []
      let hasChildren = !children.isEmpty

      let title = registry.getAttr(element, kAXTitleAttribute) as? String
      let value = registry.getAttr(element, kAXValueAttribute) as? String
      let description = registry.getAttr(element, kAXDescriptionAttribute) as? String
      let roleDescription = (registry.getAttr(element, kAXRoleDescriptionAttribute) as? String)
        .flatMap { !$0.isEmpty && $0.lowercased() != "unknown" ? $0 : nil }
      let label = registry.getAttr(element, "AXLabel") as? String
      let elementBounds = bounds ? registry.getBounds(element) : nil
      let selected = (registry.getAttr(element, kAXSelectedAttribute) as? Bool) ?? false

      let role: String
      let showRoleDescription: Bool
      if roleTag, let tag = tagMap[rawRole] ?? roleDescription.map({ simplifyRole(hyphenize($0)) }),
        isTreeName(tag)
      {
        role = tag
        showRoleDescription = false
      } else {
        let fallbackRole = roleTag && rawRole == "Unknown" ? "AXUnknown" : rawRole
        role = isTreeName(fallbackRole) ? fallbackRole : "AXUnknown"
        showRoleDescription = roleDescription != nil
      }

      let actions: [String]
      if let actionMatcher = actionMatcher {
        actions = registry.getActions(element).filter(actionMatcher)
      } else {
        actions = []
      }

      let hasTitle = title.map { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? false
      let hasValue = value.map { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? false
      let hasDesc = description.map { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? false
      let hasLabel = label.map { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? false
      let hasRoleDesc = showRoleDescription
      let hasActions = !actions.isEmpty

      let hasMeaningfulContent = hasTitle || hasValue || hasDesc || hasLabel || hasRoleDesc || hasActions

      let node = WalkerNode(
        role: role,
        rawRole: rawRole,
        depth: depth,
        nodeId: nodeId,
        title: title,
        value: value,
        description: description,
        roleDescription: showRoleDescription ? roleDescription : nil,
        label: label,
        bounds: elementBounds,
        actions: actions,
        hasChildren: hasChildren,
        selected: selected
      )

      return (node, hasMeaningfulContent)
    }

    func traverseRecursive(
      element: AXUIElement,
      depth: Int,
      nodeId: String
    ) -> (nodes: [WalkerNode], hasMeaningfulDescendant: Bool) {
      guard budget.visit(element, depth: depth),
        let (node, hasMeaningfulContent) = buildNode(element: element, depth: depth, nodeId: nodeId)
      else {
        return ([], false)
      }

      let children = depth < depthLimit
        ? registry.getChildren(element, depth: depth, visibleOnly: visibleOnly, budget: &budget) : []
      var childNodes: [WalkerNode] = []
      var anyChildHasMeaningful = false

      for (index, child) in children.enumerated() {
        let childId = "\(nodeId)-\(index)"
        let (descendantNodes, hasMeaningful) = traverseRecursive(element: child, depth: depth + 1, nodeId: childId)
        childNodes.append(contentsOf: descendantNodes)
        if hasMeaningful {
          anyChildHasMeaningful = true
        }
      }

      let shouldInclude = includeEmpty || hasMeaningfulContent || anyChildHasMeaningful

      if shouldInclude {
        return ([node] + childNodes, hasMeaningfulContent || anyChildHasMeaningful)
      } else {
        return ([], false)
      }
    }

    let (nodes, _) = traverseRecursive(element: root, depth: 0, nodeId: "#0")
    if budget.isIncomplete || registry.attributesIncomplete || (maxDepth ?? 100) > depthLimit {
      FileHandle.standardError.write(Data("Accessibility tree reached a traversal or attribute limit. Output may be incomplete.\n".utf8))
    }
    return nodes
  }

  private func printIndentFormat(nodes: [WalkerNode], actionMatcher: ((String) -> Bool)?) {
    var pendingTexts: [String] = []
    var pendingDepth: Int = 0

    func flushPendingTexts() {
      if !pendingTexts.isEmpty {
        let indent = String(repeating: "  ", count: pendingDepth)
        let text = TerminalText.quoteField(pendingTexts.joined(separator: " "))
        print("\(indent)\(text)")
        pendingTexts.removeAll()
      }
    }

    for node in nodes {
      if inlineText && node.rawRole == "AXStaticText" && node.actions.isEmpty {
        let textContent = node.value ?? node.title ?? ""
        if !textContent.isEmpty {
          if pendingTexts.isEmpty {
            pendingDepth = node.depth
            pendingTexts.append(textContent)
          } else if node.depth == pendingDepth {
            pendingTexts.append(textContent)
          } else {
            flushPendingTexts()
            pendingDepth = node.depth
            pendingTexts.append(textContent)
          }
        }
        continue
      }

      flushPendingTexts()

      let indent = String(repeating: "  ", count: node.depth)
      var parts: [String] = [node.role.uppercased()]

      // Determine text part and remaining attributes
      // Priority: title, then value -> description -> label for text part
      let title = node.title.flatMap { hasContent($0) ? $0 : nil }
      let value = node.value.flatMap { hasContent($0) ? $0 : nil }
      let description = node.description.flatMap { hasContent($0) ? $0 : nil }
      let label = node.label.flatMap { hasContent($0) ? $0 : nil }

      var textPart: String? = nil
      var showValue = false
      var showDescription = false
      var showLabel = false

      if let t = title {
        // Title is always the text part if present
        textPart = t
        // Show other attrs only if different from title
        showValue = value != nil && value != t
        showDescription = description != nil && description != t && !(collapseTitle && description == t)
        showLabel = label != nil && label != t
      } else {
        // No title - collapse value/description/label
        // Pick first non-nil as text part, show others only if different
        if let v = value {
          textPart = v
          showDescription = description != nil && description != v
          showLabel = label != nil && label != v
        } else if let d = description {
          textPart = d
          showLabel = label != nil && label != d
        } else if let l = label {
          textPart = l
        }
      }

      if let text = textPart {
        parts.append(TerminalText.quoteField(truncate(text)))
      }

      if showValue, let v = value {
        parts.append("value=\(TerminalText.quoteField(truncate(v)))")
      }

      if showDescription, let d = description {
        parts.append("description=\(TerminalText.quoteField(truncate(d)))")
      }

      if let rd = node.roleDescription {
        parts.append("roleDescription=\(TerminalText.quoteField(truncate(rd)))")
      }

      if showLabel, let l = label {
        parts.append("label=\(TerminalText.quoteField(truncate(l)))")
      }

      if id {
        parts.append("id=\"\(node.nodeId)\"")
      }

      if node.selected {
        parts.append("selected=true")
      }

      // Actions as attributes (e.g., on:AXPress)
      for action in node.actions {
        parts.append("on:\(action)")
      }

      if let b = node.bounds?.integerBounds {
        parts.append("@\(b.x),\(b.y),\(b.width),\(b.height)")
      }

      print("\(indent)\(parts.joined(separator: " "))")
    }

    flushPendingTexts()
  }

  private func printXmlFormat(nodes: [WalkerNode], actionMatcher: ((String) -> Bool)?) {
    var openTags: [(role: String, depth: Int)] = []

    for node in nodes {
      while let last = openTags.last, last.depth >= node.depth {
        openTags.removeLast()
        print("\(String(repeating: "  ", count: last.depth))</\(last.role)>")
      }

      let indent = String(repeating: "  ", count: node.depth)

      if inlineText && node.rawRole == "AXStaticText" && node.actions.isEmpty {
        let textContent = node.value ?? node.title ?? ""
        if !textContent.isEmpty {
          print("\(indent)\(TerminalText.escapeControls(escapeAttribute(textContent)))")
        }
        continue
      }

      var attrs = ""
      if id {
        attrs += "id=\"\(escapeAttribute(node.nodeId))\""
      }
      if let b = node.bounds?.integerBounds {
        if !attrs.isEmpty { attrs += " " }
        attrs += "bounds=\"\(b.x),\(b.y),\(b.width),\(b.height)\""
      }
      if let title = node.title, hasContent(title) {
        if !attrs.isEmpty { attrs += " " }
        attrs += "title=\"\(truncate(escapeAttribute(title)))\""
      }
      if let value = node.value, hasContent(value) {
        if !attrs.isEmpty { attrs += " " }
        attrs += "value=\"\(truncate(escapeAttribute(value)))\""
      }
      let showDescription = node.description != nil && hasContent(node.description!) && !(collapseTitle && node.description == node.title)
      if showDescription {
        if !attrs.isEmpty { attrs += " " }
        attrs += "description=\"\(truncate(escapeAttribute(node.description!)))\""
      }
      if let rd = node.roleDescription {
        if !attrs.isEmpty { attrs += " " }
        attrs += "roleDescription=\"\(truncate(escapeAttribute(rd)))\""
      }
      if let label = node.label, !label.isEmpty {
        if !attrs.isEmpty { attrs += " " }
        attrs += "label=\"\(truncate(escapeAttribute(label)))\""
      }
      if node.selected {
        if !attrs.isEmpty { attrs += " " }
        attrs += "selected=true"
      }
      for actionName in node.actions {
        if !attrs.isEmpty { attrs += " " }
        attrs += "action:\(actionName)"
      }

      let role = node.role
      let attrStr = attrs.isEmpty ? "" : " \(TerminalText.escapeControls(attrs))"
      if node.hasChildren {
        print("\(indent)<\(role)\(attrStr)>")
        openTags.append((role: role, depth: node.depth))
      } else {
        print("\(indent)<\(role)\(attrStr) />")
      }
    }

    while let last = openTags.popLast() {
      print("\(String(repeating: "  ", count: last.depth))</\(last.role)>")
    }
  }

  private func getActionDescription(_ element: AXUIElement, _ action: String) -> String? {
    var desc: CFString?
    guard AXUIElementCopyActionDescription(element, action as CFString, &desc) == .success,
          let description = desc as String? else {
      return nil
    }
    return description
  }

  /// Escapes a string for use in HTML5-like output.
  ///
  /// Only escapes characters that would break parsing:
  /// - `<` → `&lt;` (would start a tag)
  /// - `"` → `&quot;` (would end an attribute value)
  ///
  /// Unlike strict XML, we don't escape:
  /// - `&` (kept as-is for readability, e.g., "Foo & Bar")
  /// - `>` (safe outside of tags)
  private func escapeAttribute(_ string: String) -> String {
    var result = ""
    result.reserveCapacity(string.count)
    for scalar in string.unicodeScalars {
      switch scalar {
      case "<": result += "&lt;"
      case "\"": result += "&quot;"
      default: result.unicodeScalars.append(scalar)
      }
    }
    return result
  }

  private func truncate(_ string: String, max: Int = 100) -> String {
    string.count > max ? String(string.prefix(max)) + "..." : string
  }

  private func hasContent(_ string: String) -> Bool {
    !empty ? !string.trimmingCharacters(in: .whitespaces).isEmpty : !string.isEmpty
  }

  private func hyphenize(_ string: String) -> String {
    string.replacingOccurrences(of: " ", with: "-")
  }

  private func simplifyRole(_ role: String) -> String {
    let lowercased = role.lowercased()
    switch lowercased {
    case "outline-row", "table-row":
      return "row"
    case "toggle-button":
      return "button"
    default:
      return role
    }
  }

  private var tagMap: [String: String] {
    [
      "AXWindow": "window",
    ]
  }

  private func matchesFilter(_ input: String, pattern: String) -> Bool {
    let patterns = pattern.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }

    return patterns.contains { p in
      if p.contains("*") || p.contains("?") {
        return fnmatch(p, input, 0) == 0
      } else {
        return input == p
      }
    }
  }
}
