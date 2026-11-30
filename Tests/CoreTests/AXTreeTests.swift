import ApplicationServices
import Testing

@testable import Core

struct AXTreeTests {
  @Test func traversalStopsAtAnExpiredDeadlineOrAnExhaustedNodeLimit() {
    let tree = AXTree(root: AXUIElementCreateSystemWide())
    let now = ContinuousClock.now
    var visited = 0
    tree.traverse(limits: .init(maxDepth: 1, maxNodes: 1, maxChildren: 1, deadline: now)) { _, _ in
      visited += 1
      return .skipChildren
    }
    tree.traverse(limits: .init(maxDepth: 1, maxNodes: 0, maxChildren: 1, deadline: now.advanced(by: .seconds(1)))) { _, _ in
      visited += 1
      return .skipChildren
    }
    #expect(visited == 0)
  }
}
