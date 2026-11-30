import ApplicationServices

// MARK: - Traversal Control

enum AXTraversalAction {
  case `continue`
  case skipChildren
  case stop
}

// MARK: - AXTree

class AXTree {
  struct Limits {
    let maxDepth: Int
    let maxNodes: Int
    let maxChildren: Int
    let deadline: ContinuousClock.Instant
  }

  let root: AXUIElement

  init(root: AXUIElement) {
    self.root = root
  }

  /// Traverse the accessibility tree depth-first
  /// Visitor returns AXTraversalAction to control flow (nil = continue)
  func traverse(limits: Limits? = nil, _ visitor: (AXUIElement, Int) -> AXTraversalAction?) {
    var queue: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0

    while let (element, depth) = queue.popLast() {
      if let limits, visited >= limits.maxNodes || ContinuousClock.now >= limits.deadline { return }
      visited += 1
      let action = visitor(element, depth) ?? .continue

      if action == .stop {
        return
      }

      if action == .continue {
        let childElements: [AXUIElement]
        if let limits {
          guard depth < limits.maxDepth, visited < limits.maxNodes,
            ContinuousClock.now < limits.deadline
          else { continue }
          var children: CFArray?
          let count = min(limits.maxChildren, limits.maxNodes - visited)
          guard count > 0, AXUIElementCopyAttributeValues(
            element, kAXChildrenAttribute as CFString, 0, count, &children
          ) == .success else { continue }
          childElements = Array((children as? [AXUIElement] ?? []).prefix(count))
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
