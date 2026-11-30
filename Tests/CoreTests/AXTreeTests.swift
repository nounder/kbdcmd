import ApplicationServices
import Testing

@testable import Core

struct AXTreeTests {
  @Test func budgetCountsEachElementOnceAndStopsAtTheNodeLimit() {
    let first = AXUIElementCreateApplication(101)
    let duplicate = AXUIElementCreateApplication(101)
    let other = AXUIElementCreateApplication(102)
    let next = AXUIElementCreateApplication(103)
    var budget = AXTree.Budget(limits: .init(
      maxDepth: 2, maxNodes: 2, maxChildren: 2,
      deadline: ContinuousClock.now.advanced(by: .seconds(10))))

    let visitedFirst = budget.visit(first, depth: 0)
    #expect(visitedFirst)
    let visitedDuplicate = budget.visit(duplicate, depth: 1)
    #expect(!visitedDuplicate)
    let visitedOther = budget.visit(other, depth: 1)
    #expect(visitedOther)
    #expect(!budget.isIncomplete)
    let visitedNext = budget.visit(next, depth: 1)
    #expect(!visitedNext)
    #expect(budget.isIncomplete)
  }

  @Test func budgetReportsDepthTruncation() {
    var budget = AXTree.Budget(limits: .init(
      maxDepth: 0, maxNodes: 2, maxChildren: 2,
      deadline: ContinuousClock.now.advanced(by: .seconds(10))))
    let visited = budget.visit(AXUIElementCreateSystemWide(), depth: 1)
    #expect(!visited)
    #expect(budget.isIncomplete)
  }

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
