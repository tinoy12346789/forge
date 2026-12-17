import Foundation

/// A change to the text, reported to listeners (highlighter, diagnostics) after it is applied.
struct TextChange {
    var offset: Int
    var removed: Int
    var inserted: Int
    var startLine: Int
    var removedLines: Int    // newlines in the removed text
    var insertedLines: Int   // newlines in the inserted text
}

/// One planned replacement. `caret` and `anchor` say where the selection ends up, as byte positions inside
/// `text` (the caret defaults to the end of the inserted text).
struct PlannedEdit {
    var range: Range<Int>
    var text: [UInt8]
    var caret: Int? = nil
    var anchor: Int? = nil
}

/// The editable document: text, a set of selections, undo history and change notifications.
/// Every command works on all selections and is applied as one transaction (one undo step).
final class Document {
    let buffer: TextBuffer
    var selections: [Selection]
    let undo = UndoTree()
    /// Increments on every change to the text, including undo and redo.
    private(set) var version = 0
    var tabWidth = 4
    var onChange: ((TextChange) -> Void)?
    private var observers: [(TextChange) -> Void] = []
    /// Registers a listener that is told about every change (edits, undo and redo).
    func observe(_ f: @escaping (TextChange) -> Void) { observers.append(f) }
    private var savedNode: UndoNode?

    init(_ text: String = "") {
        buffer = TextBuffer(Document.normalizeNewlines(text))
        selections = [Selection(caret: 0)]
        savedNode = undo.root
    }

    static func normalizeNewlines(_ s: String) -> String {
        // "\r\n" is a single Character in Swift, so look at the UTF-8 bytes
        let u = s.utf8
        if !u.contains(13) { return s }
        var out: [UInt8] = []
        out.reserveCapacity(u.count)
        var prevCR = false
        for b in u {
            if b == 13 { out.append(10); prevCR = true; continue }
            if b == 10 && prevCR { prevCR = false; continue }
            prevCR = false
            out.append(b)
        }
        return String(decoding: out, as: UTF8.self)
    }

    var text: String { buffer.string() }
    var length: Int { buffer.length }
    var isModified: Bool { undo.current !== savedNode }
    func markSaved() { savedNode = undo.current }

    // MARK: selections

    func setSelections(_ s: [Selection]) {
        let clamped = s.map { Selection(anchor: snap(min(max($0.anchor, 0), length)), head: snap(min(max($0.head, 0), length)), goal: $0.goal) }
        selections = normalizeSelections(clamped.isEmpty ? [Selection(caret: 0)] : clamped)
    }
    func setCaret(_ offset: Int) { setSelections([Selection(caret: offset)]) }

    /// Moves an offset back to the start of the character it is inside.
    func snap(_ offset: Int) -> Int {
        var o = offset
        while o > 0 && o < length && (buffer.byte(at: o) & 0xC0) == 0x80 { o -= 1 }
        return o
    }

    // MARK: applying edits

    /// Applies planned edits (ascending, non-overlapping) as one transaction. `selectionsAfter` overrides the
    /// default of placing a caret at the end of each inserted text. Returns false when nothing changed.
    @discardableResult
    func perform(_ plan: [PlannedEdit], kind: EditKind, selectionsAfter: [Selection]? = nil) -> Bool {
        // Deleting edits made for neighbouring carets can overlap (two backspaces over the same indent);
        // the later one then only removes what the earlier one left.
        var clipped: [PlannedEdit] = []
        var lastUpper = 0
        for var e in plan {
            if e.range.lowerBound < lastUpper {
                if !e.text.isEmpty { continue }
                e.range = lastUpper..<max(lastUpper, e.range.upperBound)
            }
            lastUpper = max(lastUpper, e.range.upperBound)
            clipped.append(e)
        }
        let plan = clipped.filter { !$0.range.isEmpty || !$0.text.isEmpty }
        if plan.isEmpty { return false }
        let before = selections
        var records: [EditRecord] = []
        // apply from the end so earlier offsets stay valid
        for e in plan.reversed() { records.append(applyEdit(at: e.range, with: e.text)) }
        var after: [Selection] = []
        if let s = selectionsAfter { after = s } else {
            var delta = 0
            for e in plan {
                let base = e.range.lowerBound + delta
                after.append(Selection(anchor: base + (e.anchor ?? e.caret ?? e.text.count), head: base + (e.caret ?? e.text.count)))
                delta += e.text.count - e.range.count
            }
        }
        selections = normalizeSelections(after)
        undo.record(edits: records, before: before, after: selections, kind: kind)
        return true
    }

    private func applyEdit(at range: Range<Int>, with text: [UInt8]) -> EditRecord {
        let startLine = buffer.line(of: range.lowerBound)
        let removed = buffer.replace(range, with: text)
        version += 1
        let change = TextChange(offset: range.lowerBound, removed: removed.count, inserted: text.count, startLine: startLine,
                                removedLines: removed.reduce(0) { $0 + ($1 == 10 ? 1 : 0) },
                                insertedLines: text.reduce(0) { $0 + ($1 == 10 ? 1 : 0) })
        onChange?(change)
        for o in observers { o(change) }
        return EditRecord(offset: range.lowerBound, removed: removed, inserted: text)
    }

    /// Maps an offset through ascending edits: positions after an edit shift, positions inside a replaced
    /// range move to the end of its replacement.
    /// With `staysBefore`, a position exactly at an insertion point stays in front of the inserted text.
    func map(_ o: Int, through plan: [PlannedEdit], staysBefore: Bool = false) -> Int {
        var delta = 0
        for e in plan {
            if staysBefore && e.range.isEmpty && o == e.range.lowerBound { break }
            if o >= e.range.upperBound { delta += e.text.count - e.range.count }
            else if o > e.range.lowerBound { return e.range.lowerBound + delta + e.text.count }
            else { break }
        }
        return o + delta
    }

    // MARK: undo and redo

    private func revert(_ n: UndoNode) {
        for r in n.edits.reversed() { _ = applyEdit(at: r.offset..<(r.offset + r.inserted.count), with: r.removed) }
        selections = n.before
    }
    private func reapply(_ n: UndoNode) {
        for r in n.edits { _ = applyEdit(at: r.offset..<(r.offset + r.removed.count), with: r.inserted) }
        selections = n.after
    }

    @discardableResult
    func undoStep() -> Bool {
        guard let n = undo.stepBack() else { return false }
        revert(n)
        return true
    }
    @discardableResult
    func redoStep() -> Bool {
        guard let n = undo.stepForward() else { return false }
        reapply(n)
        return true
    }
    /// Jumps to any state in the history, across branches.
    func jump(to target: UndoNode) {
        let p = undo.path(to: target)
        for n in p.undo { revert(n) }
        for n in p.redo { reapply(n) }
        undo.moved(to: target)
    }
    /// Ends the current typing group so the next edit becomes its own undo step.
    func breakUndoGrouping() { undo.breakGrouping() }
}
