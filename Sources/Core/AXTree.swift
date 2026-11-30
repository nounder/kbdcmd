import ApplicationServices

// MARK: - Traversal Control

enum AXTraversalAction {
  case `continue`
  case skipChildren
  case stop
}

// MARK: - AXTree

public class AXTree {
  public struct Limits {
    let maxDepth: Int
    let maxNodes: Int
    let maxChildren: Int
    let deadline: ContinuousClock.Instant

    public init(maxDepth: Int, maxNodes: Int, maxChildren: Int, deadline: ContinuousClock.Instant) {
      self.maxDepth = maxDepth
      self.maxNodes = maxNodes
      self.maxChildren = maxChildren
      self.deadline = deadline
    }
  }

  public struct Budget {
    private let limits: Limits
    private var visited: Set<AXUIElement> = []
    private var truncated = false

    public init(limits: Limits) {
      self.limits = limits
    }

    var hasTimeRemaining: Bool { ContinuousClock.now < limits.deadline }

    public var canVisitMore: Bool { visited.count < limits.maxNodes && hasTimeRemaining }

    public var isIncomplete: Bool { truncated || !hasTimeRemaining }

    public mutating func visit(_ element: AXUIElement, depth: Int) -> Bool {
      guard !visited.contains(element) else { return false }
      guard depth <= limits.maxDepth, canVisitMore else {
        truncated = true
        return false
      }
      return visited.insert(element).inserted
    }

    public mutating func children(
      of element: AXUIElement, depth: Int, attribute: String = kAXChildrenAttribute, firstOnly: Bool = false
    ) -> [AXUIElement] {
      guard depth < limits.maxDepth, canVisitMore, limits.maxChildren > 0 else {
        truncated = true
        return []
      }

      let count = min(limits.maxChildren, limits.maxNodes - visited.count, Int.max - 1)
      // Read one extra entry to tell a complete search from a truncated one.
      var values: CFArray?
      guard AXUIElementCopyAttributeValues(element, attribute as CFString, 0, firstOnly ? 1 : count + 1, &values)
        == .success, let children = values as? [AXUIElement]
      else { return [] }

      if !firstOnly, children.count > count { truncated = true }
      return Array(children.prefix(firstOnly ? 1 : count))
    }
  }

  let root: AXUIElement

  init(root: AXUIElement) {
    self.root = root
  }

  /// Traverse the accessibility tree depth-first
  /// Visitor returns AXTraversalAction to control flow (nil = continue)
  @discardableResult
  func traverse(limits: Limits? = nil, _ visitor: (AXUIElement, Int) -> AXTraversalAction?) -> Bool {
    var queue: [(AXUIElement, Int)] = [(root, 0)]
    var budget = limits.map(Budget.init)

    while let (element, depth) = queue.popLast() {
      if budget?.canVisitMore == false { return true }
      if budget?.visit(element, depth: depth) == false { continue }
      let action = visitor(element, depth) ?? .continue

      if action == .stop {
        return budget?.isIncomplete == true
      }

      if action == .continue {
        let childElements: [AXUIElement]
        if let boundedChildren = budget?.children(of: element, depth: depth) {
          childElements = boundedChildren
        } else {
          var children: CFTypeRef?
          guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
            == .success else { continue }
          childElements = children as? [AXUIElement] ?? []
        }
        for child in childElements.reversed() {
          queue.append((child, depth + 1))
        }
      }
    }
    return budget?.isIncomplete == true
  }

  /// Collect elements based on visitor callback
  /// Returns array of all elements where visitor was called
  func collect(_ visitor: (AXUIElement, Int) -> AXTraversalAction?) -> [AXUIElement] {
    var results: [AXUIElement] = []

    traverse { element, depth in
      results.append(element)
      return visitor(element, depth)
    }

    return results
  }
}
