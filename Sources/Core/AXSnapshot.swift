import ApplicationServices
import Foundation

// MARK: - Configuration

/// Number of concurrent threads for parallel AX attribute fetching.
/// AX calls are blocking IPC, so parallelization can significantly reduce latency.
/// Start with 2 threads; tune based on profiling results.
public let kAXSnapshotWorkerCount = 2

// MARK: - AXSnapshot

/// A complete snapshot of an accessibility tree with timing information
public struct AXSnapshot: Codable {
  public let root: AXSnapshotNode
  public let timings: [TimingEntry]
  public let metadata: SnapshotMetadata

  public init(root: AXSnapshotNode, timings: [TimingEntry], metadata: SnapshotMetadata) {
    self.root = root
    self.timings = timings
    self.metadata = metadata
  }

  public struct SnapshotMetadata: Codable {
    public let timestamp: Date
    public let totalDuration: TimeInterval
    public let nodeCount: Int

    public init(timestamp: Date, totalDuration: TimeInterval, nodeCount: Int) {
      self.timestamp = timestamp
      self.totalDuration = totalDuration
      self.nodeCount = nodeCount
    }
  }
}

// MARK: - AXSnapshotNode

/// Represents a single node in the accessibility tree snapshot
public final class AXSnapshotNode: Codable {
  public let id: String
  public weak var parent: AXSnapshotNode?
  public weak var prevSibling: AXSnapshotNode?
  public weak var nextSibling: AXSnapshotNode?
  public var children: [AXSnapshotNode]

  public let attributes: [String: AXSnapshotValue]
  public let parameterizedAttributes: [String]
  public let actions: [AXSnapshotAction]

  // Extracted geometry info
  public let bounds: CGRect?
  public let zIndex: Int?

  public init(
    id: String,
    parent: AXSnapshotNode?,
    prevSibling: AXSnapshotNode?,
    nextSibling: AXSnapshotNode?,
    children: [AXSnapshotNode],
    attributes: [String: AXSnapshotValue],
    parameterizedAttributes: [String],
    actions: [AXSnapshotAction],
    bounds: CGRect?,
    zIndex: Int?
  ) {
    self.id = id
    self.parent = parent
    self.prevSibling = prevSibling
    self.nextSibling = nextSibling
    self.children = children
    self.attributes = attributes
    self.parameterizedAttributes = parameterizedAttributes
    self.actions = actions
    self.bounds = bounds
    self.zIndex = zIndex
  }
}

// MARK: - AXSnapshotReference

/// A reference to another node in the tree (for parent/sibling relationships)
public struct AXSnapshotReference: Codable {
  public let id: String

  public init(id: String) {
    self.id = id
  }

  enum CodingKeys: String, CodingKey {
    case id = "@id"
  }
}

// MARK: - AXSnapshotAction

/// Represents an accessibility action that can be performed on an element
public struct AXSnapshotAction: Codable {
  public let name: String
  public let description: String?

  public init(name: String, description: String?) {
    self.name = name
    self.description = description
  }
}

// MARK: - AXSnapshotValue

/// Represents any value type that can appear in accessibility attributes
public enum AXSnapshotValue: Codable {
  case string(String)
  case number(Double)
  case bool(Bool)
  case null
  case url(String)
  case date(String)
  case data(String)  // base64 encoded
  case array([AXSnapshotValue])
  case dictionary([String: AXSnapshotValue])
  case cgPoint(x: Double, y: Double)
  case cgSize(width: Double, height: Double)
  case cgRect(x: Double, y: Double, width: Double, height: Double)
  case cfRange(location: Int, length: Int)
  case elementReference(String)  // reference to another element by id
  case attributedString(String)  // NSAttributedString description
  case cgPath(String)  // CGPath description
  case unknown(String)  // fallback description
}

// MARK: - TimingEntry

/// Records timing information for each operation during snapshot
public struct TimingEntry: Codable {
  public let operation: String
  public let nodeId: String
  public let duration: TimeInterval
  public let timestamp: Date

  public init(operation: String, nodeId: String, duration: TimeInterval, timestamp: Date) {
    self.operation = operation
    self.nodeId = nodeId
    self.duration = duration
    self.timestamp = timestamp
  }
}

// MARK: - TimingRecorder

/// Helper class to record timing information during snapshot generation
class TimingRecorder {
  private var entries: [TimingEntry] = []
  private let startTime: Date

  init() {
    self.startTime = Date()
  }

  func measure<T>(_ operation: String, _ nodeId: String, _ block: () -> T) -> T {
    let start = Date()
    let result = block()
    let duration = Date().timeIntervalSince(start)

    entries.append(
      TimingEntry(
        operation: operation,
        nodeId: nodeId,
        duration: duration,
        timestamp: start
      )
    )

    return result
  }

  func finalize() -> [TimingEntry] {
    return entries
  }

  var totalDuration: TimeInterval {
    return Date().timeIntervalSince(startTime)
  }
}

// MARK: - Geometry Info

struct GeometryInfo {
  let bounds: CGRect?
  let zIndex: Int?
}

// MARK: - AXElementIdRegistry

/// Maintains stable IDs for AXUIElements encountered during snapshot collection
final class AXElementIdRegistry {
  private var entries: [AXUIElement: String] = [:]

  func register(_ element: AXUIElement, id: String) {
    if entries[element] == nil { entries[element] = id }
  }

  func lookup(_ element: AXUIElement) -> String? {
    entries[element]
  }
}

// MARK: - Snapshot Generation

extension AXSnapshot {
  /// Captures the accessibility tree up to the traversal and attribute limits.
  /// - Parameters:
  ///   - root: The root AXUIElement to start traversal from
  ///   - progressCallback: Optional callback called for each node processed (nodeId, nodeCount, node)
  public static func snapshot(
    root: AXUIElement,
    onLimitReached: () -> Void = {},
    progressCallback: ((String, Int, MutableNode) -> Void)? = nil
  ) -> AXSnapshot {
    let tree = AXTree(root: root)
    let timings = TimingRecorder()
    let elementIdRegistry = AXElementIdRegistry()
    let start = ContinuousClock.now
    let deadline = start.advanced(by: .seconds(6))
    let limits = AXTree.Limits(maxDepth: 100, maxNodes: 5_000, maxChildren: 1_024,
      deadline: start.advanced(by: .seconds(2)))
    var elements: [(AXUIElement, Int)] = []

    // PASS 1: Build complete element-to-ID map
    var idStack: [String] = []
    var siblingCountStack: [Int] = [0]

    var incomplete = tree.traverse(limits: limits) { element, depth in
      elements.append((element, depth))
      // Adjust ID stack to match current depth (path to current node)
      while idStack.count > depth {
        idStack.removeLast()
      }

      // Adjust sibling count stack - keep counts for all depths we've seen
      // But reset counts for depths deeper than current + 1
      while siblingCountStack.count > depth + 1 {
        siblingCountStack.removeLast()
      }

      // Ensure sibling count stack has an entry for this depth
      while siblingCountStack.count <= depth {
        siblingCountStack.append(0)
      }

      let siblingIndex = siblingCountStack[depth]
      let parentId = idStack.last
      let nodeId = composeId(parentId: parentId, index: siblingIndex)

      // Register this element's ID in the map
      elementIdRegistry.register(element, id: nodeId)

      // Update stacks
      idStack.append(nodeId)
      siblingCountStack[depth] += 1

      return .continue
    }

    // PASS 2: Collect attributes and build tree structure
    var nodeStack: [MutableNode] = []
    var siblingStack: [[MutableNode]] = [[]]
    var rootNode: MutableNode?
    var nodeCount = 0
    var attributeBudget = AXAttributeBudget()

    for (element, depth) in elements {
      guard ContinuousClock.now < deadline else {
        incomplete = true
        break
      }
      // Adjust stacks to match current depth
      while nodeStack.count > depth {
        nodeStack.removeLast()
        siblingStack.removeLast()
      }

      // Ensure sibling stack has an entry for this depth
      if siblingStack.count <= depth {
        siblingStack.append([])
      }

      let siblingIndex = siblingStack[depth].count
      let parentId = nodeStack.last?.id
      let nodeId = composeId(parentId: parentId, index: siblingIndex)

      // Collect data with timing
      let attributes = timings.measure("attributes", nodeId) {
        collectAttributes(element: element, elementIdRegistry: elementIdRegistry, deadline: deadline, budget: &attributeBudget)
      }

      let parameterized = timings.measure("parameterized", nodeId) {
        ContinuousClock.now < deadline ? collectParameterizedAttributes(element: element, budget: &attributeBudget) : []
      }

      let actions = timings.measure("actions", nodeId) {
        ContinuousClock.now < deadline ? collectActions(element: element, deadline: deadline, budget: &attributeBudget) : []
      }

      let geometry = timings.measure("geometry", nodeId) {
        collectGeometry(attributes: attributes, element: element)
      }

      // Create mutable node
      let prevSibling = siblingStack[depth].last
      let node = MutableNode(
        id: nodeId,
        parent: nodeStack.last,
        prevSibling: prevSibling,
        attributes: attributes,
        parameterizedAttributes: parameterized,
        actions: actions,
        bounds: geometry.bounds,
        zIndex: geometry.zIndex
      )

      // Wire up next sibling reference
      if let prev = prevSibling {
        prev.nextSibling = node
      }

      // Add to parent's children or set as root
      if let parent = nodeStack.last {
        parent.children.append(node)
      } else {
        rootNode = node
      }

      // Update stacks
      siblingStack[depth].append(node)
      nodeStack.append(node)
      nodeCount += 1

      // Call progress callback if provided with node data
      progressCallback?(nodeId, nodeCount, node)

    }

    if incomplete || attributeBudget.isIncomplete || ContinuousClock.now >= deadline { onLimitReached() }
    let root = rootNode ?? MutableNode(id: "#0", parent: nil, prevSibling: nil,
      attributes: [:], parameterizedAttributes: [], actions: [], bounds: nil, zIndex: nil)

    let metadata = AXSnapshot.SnapshotMetadata(
      timestamp: Date(),
      totalDuration: timings.totalDuration,
      nodeCount: nodeCount
    )

    // Finalize the tree with a cache to avoid duplicates
    var cache: [String: AXSnapshotNode] = [:]
    let finalizedRoot = root.finalize(cache: &cache)

    return AXSnapshot(
      root: finalizedRoot,
      timings: timings.finalize(),
      metadata: metadata
    )
  }
}

// MARK: - MutableNode

/// Internal mutable node used during tree construction
public class MutableNode {
  public let id: String
  public weak var parent: MutableNode?
  public weak var prevSibling: MutableNode?
  public var nextSibling: MutableNode?
  public var children: [MutableNode] = []

  public let attributes: [String: AXSnapshotValue]
  public let parameterizedAttributes: [String]
  public let actions: [AXSnapshotAction]
  public let bounds: CGRect?
  public let zIndex: Int?

  public init(
    id: String,
    parent: MutableNode?,
    prevSibling: MutableNode?,
    attributes: [String: AXSnapshotValue],
    parameterizedAttributes: [String],
    actions: [AXSnapshotAction],
    bounds: CGRect?,
    zIndex: Int?
  ) {
    self.id = id
    self.parent = parent
    self.prevSibling = prevSibling
    self.attributes = attributes
    self.parameterizedAttributes = parameterizedAttributes
    self.actions = actions
    self.bounds = bounds
    self.zIndex = zIndex
  }

  func finalize(cache: inout [String: AXSnapshotNode]) -> AXSnapshotNode {
    // Check cache first to avoid duplicates
    if let cached = cache[id] {
      return cached
    }

    // Create node without relationships first
    let node = AXSnapshotNode(
      id: id,
      parent: nil,
      prevSibling: nil,
      nextSibling: nil,
      children: [],
      attributes: attributes,
      parameterizedAttributes: parameterizedAttributes,
      actions: actions,
      bounds: bounds,
      zIndex: zIndex
    )

    // Cache it immediately to handle any potential cycles
    cache[id] = node

    // Now finalize children and wire up relationships
    node.children = children.map { child in
      let childNode = child.finalize(cache: &cache)
      childNode.parent = node
      return childNode
    }

    // Wire up sibling relationships
    for i in 0..<node.children.count {
      if i > 0 {
        node.children[i].prevSibling = node.children[i - 1]
      }
      if i < node.children.count - 1 {
        node.children[i].nextSibling = node.children[i + 1]
      }
    }

    return node
  }
}

// MARK: - Helper Functions

/// Composes a hierarchical node ID based on parent ID and sibling index
private func composeId(parentId: String?, index: Int) -> String {
  if let parentId = parentId {
    return "\(parentId)-\(index)"
  } else {
    return "#0"
  }
}

/// Collects all attributes from an element
private func collectAttributes(
  element: AXUIElement, elementIdRegistry: AXElementIdRegistry, deadline: ContinuousClock.Instant,
  budget: inout AXAttributeBudget
)
  -> [String: AXSnapshotValue]
{
  var result: [String: AXSnapshotValue] = [:]

  // Get the list of attributes this element actually has
  var names: CFArray?
  guard budget.takeValue(), AXUIElementCopyAttributeNames(element, &names) == .success,
    let attributeNames = names as NSArray?
  else {
    return result
  }

  // Additionally, try to fetch all standard attributes that Accessibility Inspector shows
  // even if they're not in the reported list (some may be computed or conditionally available)
  let limitedArrays: Set<String> = [kAXChildrenAttribute, kAXVisibleChildrenAttribute,
    kAXSelectedChildrenAttribute, kAXRowsAttribute, kAXVisibleRowsAttribute, kAXSelectedRowsAttribute,
    kAXColumnsAttribute, kAXWindowsAttribute]
  var seen: Set<String> = []
  for name in budget.names(attributeNames) + getStandardAccessibilityAttributes() {
    guard ContinuousClock.now < deadline else { break }
    guard seen.insert(name).inserted else { continue }
    guard budget.takeValue() else { break }
    var value: AnyObject?
    if limitedArrays.contains(name) {
      var values: CFArray?
      if AXUIElementCopyAttributeValues(element, name as CFString, 0, 1_025, &values) == .success {
        value = values
      }
    } else {
      _ = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    }
    if let value {
      result[name] = convertValue(value, elementIdRegistry: elementIdRegistry, budget: &budget)
    }
  }

  return result
}

/// Returns a comprehensive list of standard accessibility attributes
/// Based on Apple's Accessibility Programming Guide and common attributes
private func getStandardAccessibilityAttributes() -> [String] {
  return [
    // Basic identification
    kAXRoleAttribute,
    kAXSubroleAttribute,
    kAXRoleDescriptionAttribute,
    kAXTitleAttribute,
    kAXDescriptionAttribute,
    kAXHelpAttribute,
    kAXIdentifierAttribute,

    // Hierarchy and relationships
    kAXParentAttribute,
    kAXChildrenAttribute,
    kAXSelectedChildrenAttribute,
    kAXVisibleChildrenAttribute,
    kAXWindowAttribute,
    kAXTopLevelUIElementAttribute,
    kAXTitleUIElementAttribute,
    kAXServesAsTitleForUIElementsAttribute,
    kAXLinkedUIElementsAttribute,

    // Visual state
    kAXEnabledAttribute,
    kAXFocusedAttribute,
    kAXPositionAttribute,
    kAXSizeAttribute,
    kAXOrientationAttribute,

    // Value attributes
    kAXValueAttribute,
    kAXValueDescriptionAttribute,
    kAXMinValueAttribute,
    kAXMaxValueAttribute,
    kAXValueIncrementAttribute,
    kAXValueWrapsAttribute,
    kAXAllowedValuesAttribute,

    // Text-specific
    kAXSelectedTextAttribute,
    kAXSelectedTextRangeAttribute,
    kAXSelectedTextRangesAttribute,
    kAXVisibleCharacterRangeAttribute,
    kAXNumberOfCharactersAttribute,
    kAXSharedTextUIElementsAttribute,
    kAXSharedCharacterRangeAttribute,
    kAXInsertionPointLineNumberAttribute,

    // Window-specific
    kAXMainAttribute,
    kAXMinimizedAttribute,
    kAXCloseButtonAttribute,
    kAXZoomButtonAttribute,
    kAXMinimizeButtonAttribute,
    kAXToolbarButtonAttribute,
    kAXProxyAttribute,
    kAXGrowAreaAttribute,
    kAXModalAttribute,
    kAXDefaultButtonAttribute,
    kAXCancelButtonAttribute,
    "AXFullScreen",  // Not in standard constants
    kAXFullScreenButtonAttribute,

    // Menu-specific
    kAXMenuItemCmdCharAttribute,
    kAXMenuItemCmdVirtualKeyAttribute,
    kAXMenuItemCmdGlyphAttribute,
    kAXMenuItemCmdModifiersAttribute,
    kAXMenuItemMarkCharAttribute,
    kAXMenuItemPrimaryUIElementAttribute,

    // Application-specific
    kAXMenuBarAttribute,
    kAXWindowsAttribute,
    kAXFrontmostAttribute,
    kAXHiddenAttribute,
    kAXMainWindowAttribute,
    kAXFocusedWindowAttribute,
    kAXFocusedUIElementAttribute,
    kAXExtrasMenuBarAttribute,

    // Table/outline/browser-specific
    kAXRowsAttribute,
    kAXVisibleRowsAttribute,
    kAXSelectedRowsAttribute,
    kAXColumnsAttribute,
    kAXVisibleColumnsAttribute,
    kAXSelectedColumnsAttribute,
    kAXSortDirectionAttribute,
    kAXColumnHeaderUIElementsAttribute,
    kAXIndexAttribute,
    kAXDisclosingAttribute,
    kAXDisclosedRowsAttribute,
    kAXDisclosedByRowAttribute,
    kAXSelectedCellsAttribute,
    kAXVisibleCellsAttribute,
    kAXRowIndexRangeAttribute,
    kAXColumnIndexRangeAttribute,
    kAXHorizontalUnitsAttribute,
    kAXVerticalUnitsAttribute,
    kAXHorizontalUnitDescriptionAttribute,
    kAXVerticalUnitDescriptionAttribute,
    kAXRowCountAttribute,
    kAXColumnCountAttribute,

    // Layout-specific
    kAXHorizontalScrollBarAttribute,
    kAXVerticalScrollBarAttribute,
    kAXHeaderAttribute,
    kAXEditedAttribute,
    kAXTabsAttribute,
    kAXOverflowButtonAttribute,
    kAXFilenameAttribute,
    kAXExpandedAttribute,
    kAXSelectedAttribute,
    kAXSplittersAttribute,
    kAXContentsAttribute,
    kAXNextContentsAttribute,
    kAXPreviousContentsAttribute,
    kAXDocumentAttribute,

    // UI element attributes
    kAXIncrementorAttribute,
    kAXDecrementButtonAttribute,
    kAXIncrementButtonAttribute,
    kAXColumnTitleAttribute,
    kAXURLAttribute,
    kAXLabelUIElementsAttribute,
    kAXLabelValueAttribute,
    kAXShownMenuUIElementAttribute,
    kAXIsApplicationRunningAttribute,
    kAXFocusedApplicationAttribute,
    kAXElementBusyAttribute,
    kAXAlternateUIVisibleAttribute,

    // Matte-specific
    kAXMatteHoleAttribute,
    kAXMatteContentUIElementAttribute,

    // Ruler-specific
    kAXMarkerUIElementsAttribute,
    kAXUnitsAttribute,
    kAXUnitDescriptionAttribute,
    kAXMarkerTypeAttribute,
    kAXMarkerTypeDescriptionAttribute,

    // Date/time-specific
    kAXHourFieldAttribute,
    kAXMinuteFieldAttribute,
    kAXSecondFieldAttribute,
    kAXAMPMFieldAttribute,
    kAXDayFieldAttribute,
    kAXMonthFieldAttribute,
    kAXYearFieldAttribute,

    // Additional common attributes not in constants
    "AXEnhancedUserInterface",
    "AXActivationPoint",
    "AXAutomationType",
    "AXDocument",
    "AXFrame",
    "AXKeyboardFocused",
    "AXMain",
    "AXSections",
    "AXSharedFocusElements",
  ]
}

/// Collects parameterized attribute names
private func collectParameterizedAttributes(element: AXUIElement, budget: inout AXAttributeBudget) -> [String] {
  var names: CFArray?
  guard budget.takeValue(), AXUIElementCopyParameterizedAttributeNames(element, &names) == .success,
    let attributeNames = names as NSArray?
  else {
    return []
  }

  return budget.names(attributeNames)
}

/// Collects available actions for an element
private func collectActions(
  element: AXUIElement, deadline: ContinuousClock.Instant, budget: inout AXAttributeBudget
) -> [AXSnapshotAction] {
  var names: CFArray?
  guard budget.takeValue(), AXUIElementCopyActionNames(element, &names) == .success,
    let actionNames = names as NSArray?
  else {
    return []
  }

  let boundedNames = budget.names(actionNames)
  return boundedNames.compactMap { name in
    guard ContinuousClock.now < deadline else { return nil }
    var descriptionRef: CFString?
    let description: String?
    if AXUIElementCopyActionDescription(element, name as CFString, &descriptionRef) == .success,
      let desc = descriptionRef as NSString?
    {
      description = budget.text(desc)
    } else {
      description = nil
    }

    return AXSnapshotAction(name: name, description: description)
  }
}

/// Extracts geometry information from attributes
private func collectGeometry(
  attributes: [String: AXSnapshotValue],
  element: AXUIElement
) -> GeometryInfo {
  var bounds: CGRect?
  var zIndex: Int?

  // Extract position and size from attributes
  if case .cgPoint(let x, let y) = attributes[kAXPositionAttribute],
    case .cgSize(let width, let height) = attributes[kAXSizeAttribute]
  {
    let rect = CGRect(x: x, y: y, width: width, height: height)
    if rect.integerBounds != nil { bounds = rect }
  }

  // Try to get z-index (may not always be available)
  // Note: AX API doesn't always expose z-index; this is a best-effort attempt
  if case .number(let z) = attributes["AXZIndex"] {
    zIndex = Int(exactly: z.rounded(.towardZero))
  }

  return GeometryInfo(bounds: bounds, zIndex: zIndex)
}

/// Converts an AnyObject value to AXSnapshotValue
private func convertValue(
  _ value: AnyObject, elementIdRegistry: AXElementIdRegistry, budget: inout AXAttributeBudget,
  depth: Int = 0
) -> AXSnapshotValue?
{
  if depth >= 16 {
    budget.markIncomplete()
    return .null
  }
  if value is NSNull { return .null }

  // Handle String
  if let str = value as? NSString {
    return budget.text(str).map(AXSnapshotValue.string)
  }

  // Handle NSNumber (could be bool or numeric)
  if let num = value as? NSNumber {
    // Check if it's a boolean
    if CFGetTypeID(num as CFTypeRef) == CFBooleanGetTypeID() {
      return .bool(num.boolValue)
    }
    let number = num.doubleValue
    return number.isFinite ? .number(number) : .null
  }

  // Handle URL
  if let url = value as? URL {
    return budget.text(url.absoluteString as NSString).map(AXSnapshotValue.url)
  }

  // Handle Date
  if let date = value as? Date {
    let formatter = ISO8601DateFormatter()
    return .date(formatter.string(from: date))
  }

  // Handle Data
  if let data = value as? NSData {
    let length = budget.takePayload(data.length, limit: 3_072)
    guard length > 0 || data.length == 0 else { return nil }
    return .data(data.subdata(with: NSRange(location: 0, length: length)).base64EncodedString())
  }

  // Handle AXValue (CGPoint, CGSize, CGRect, CFRange)
  if CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() {
    let axValue = value as! AXValue
    let valueType = AXValueGetType(axValue)

    switch valueType {
    case .cgPoint:
      var point = CGPoint.zero
      if AXValueGetValue(axValue, .cgPoint, &point), point.x.isFinite, point.y.isFinite {
        return .cgPoint(x: point.x, y: point.y)
      }
    case .cgSize:
      var size = CGSize.zero
      if AXValueGetValue(axValue, .cgSize, &size), size.width.isFinite, size.height.isFinite {
        return .cgSize(width: size.width, height: size.height)
      }
    case .cgRect:
      var rect = CGRect.zero
      if AXValueGetValue(axValue, .cgRect, &rect), rect.integerBounds != nil {
        return .cgRect(
          x: rect.origin.x, y: rect.origin.y, width: rect.width, height: rect.height)
      }
    case .cfRange:
      var range = CFRange(location: 0, length: 0)
      if AXValueGetValue(axValue, .cfRange, &range) {
        return .cfRange(location: range.location, length: range.length)
      }
    default:
      break
    }
  }

  // Handle AXUIElement (nested element reference)
  if CFGetTypeID(value as CFTypeRef) == AXUIElementGetTypeID() {
    let element = value as! AXUIElement

    if let id = elementIdRegistry.lookup(element) {
      return .elementReference(id)
    } else {
      return .elementReference("external-element")
    }
  }

  // Handle NSAttributedString
  if let attrString = value as? NSAttributedString {
    return budget.text(attrString.string as NSString).map(AXSnapshotValue.attributedString)
  }

  // CGPath descriptions can materialize every path segment. Retain its bounds instead.
  if CFGetTypeID(value as CFTypeRef) == CGPath.typeID {
    let path = value as! CGPath
    return budget.text("Bounds: \(path.boundingBox)" as NSString).map(AXSnapshotValue.cgPath)
  }

  if let array = value as? NSArray {
    if array.count > 1_024 { budget.markIncomplete() }
    var result: [AXSnapshotValue] = []
    for index in 0..<min(array.count, 1_024) {
      guard budget.takeValue() else { break }
      let item = array.object(at: index) as AnyObject
      result.append(convertValue(item, elementIdRegistry: elementIdRegistry, budget: &budget, depth: depth + 1) ?? .null)
    }
    return .array(result)
  }

  if let dict = value as? NSDictionary {
    if dict.count > 1_024 { budget.markIncomplete() }
    var result: [String: AXSnapshotValue] = [:]
    let keys = dict.keyEnumerator()
    for _ in 0..<min(dict.count, 1_024) {
      guard budget.takeValue(), let key = keys.nextObject() else { break }
      if let key = key as? NSString, let name = budget.nameIfFits(key), let item = dict.object(forKey: key) {
        result[name] = convertValue(item as AnyObject, elementIdRegistry: elementIdRegistry, budget: &budget, depth: depth + 1)
      }
    }
    return .dictionary(result)
  }

  // Avoid generating arbitrary descriptions of provider values.
  return .unknown(String(describing: type(of: value)))
}
