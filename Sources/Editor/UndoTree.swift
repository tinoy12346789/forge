import Foundation

/// One applied change to the text: at `offset`, `removed` was replaced by `inserted`.
struct EditRecord {
    var offset: Int
    var removed: [UInt8]
    var inserted: [UInt8]
}

enum EditKind: Equatable {
    case typing, deleteBackward, deleteForward, other
    /// Kinds whose consecutive edits merge into a single undo step.
    var coalesces: Bool { self != .other }
}

/// One transaction: every edit made by a single command across all cursors. Edits are listed in the order
/// they were applied to the text.
final class UndoNode {
    let id: Int
    weak var parent: UndoNode?
    private(set) var children: [UndoNode] = []
    var edits: [EditRecord]
    var before: [Selection]
    var after: [Selection]
    var kind: EditKind
    /// The branch redo follows: the child that was visited most recently.
    fileprivate(set) var activeChild: UndoNode?

    init(id: Int, parent: UndoNode?, edits: [EditRecord], before: [Selection], after: [Selection], kind: EditKind) {
        self.id = id; self.parent = parent; self.edits = edits; self.before = before; self.after = after; self.kind = kind
    }
    fileprivate func addChild(_ c: UndoNode) { children.append(c); activeChild = c }
    var depth: Int { var d = 0; var n = parent; while let p = n { d += 1; n = p.parent }; return d }
}

/// A tree of transactions. Undoing moves to the parent; making a new edit after an undo adds a sibling
/// branch instead of discarding the old one, and redo follows the branch used most recently.
final class UndoTree {
    let root = UndoNode(id: 0, parent: nil, edits: [], before: [], after: [], kind: .other)
    private(set) var current: UndoNode
    private var nextId = 1
    private(set) var nodeCount = 1
    /// Set by `breakGrouping()`: the next transaction starts a new step even if it could merge.
    private var grouped = true

    init() { current = root }

    func breakGrouping() { grouped = false }

    /// Records a transaction made on top of the current state; returns the node that now holds it.
    @discardableResult
    func record(edits: [EditRecord], before: [Selection], after: [Selection], kind: EditKind) -> UndoNode {
        if kind.coalesces, grouped, current !== root, current.kind == kind, current.children.isEmpty,
           current.after == before {
            current.edits.append(contentsOf: edits)
            current.after = after
            return current
        }
        let n = UndoNode(id: nextId, parent: current, edits: edits, before: before, after: after, kind: kind)
        nextId += 1
        nodeCount += 1
        current.addChild(n)
        current = n
        grouped = true
        return n
    }

    var canUndo: Bool { current !== root }
    var canRedo: Bool { current.activeChild != nil }

    /// Moves to the parent and returns the node that has to be undone, or nil at the root.
    func stepBack() -> UndoNode? {
        guard let p = current.parent else { return nil }
        let n = current
        p.activeChild = n
        current = p
        grouped = false
        return n
    }

    /// Moves to the active child and returns the node that has to be redone.
    func stepForward() -> UndoNode? {
        guard let c = current.activeChild else { return nil }
        current = c
        grouped = false
        return c
    }

    /// Makes `child` the branch redo follows from its parent.
    func select(branch child: UndoNode) { child.parent?.activeChild = child }

    /// The steps from the current state to `target`: nodes to undo (nearest first), then nodes to redo.
    func path(to target: UndoNode) -> (undo: [UndoNode], redo: [UndoNode]) {
        var up: [UndoNode] = [], a: UndoNode? = current
        var ancestors = Set<Int>()
        var seen: [UndoNode] = []
        var t: UndoNode? = target
        while let n = t { ancestors.insert(n.id); seen.append(n); t = n.parent }
        while let n = a, !ancestors.contains(n.id) { up.append(n); a = n.parent }
        guard let lca = a else { return ([], []) }
        var down: [UndoNode] = []
        for n in seen { if n === lca { break }; down.append(n) }
        return (up, down.reversed())
    }

    /// Records that the state moved to `node` (after the caller applied `path(to:)`).
    func moved(to node: UndoNode) {
        var n: UndoNode? = node
        while let c = n, let p = c.parent { p.activeChild = c; n = p }
        current = node
        grouped = false
    }
}
