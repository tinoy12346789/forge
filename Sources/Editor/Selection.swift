import Foundation

/// One selection (a caret when anchor == head). Offsets are UTF-8 byte offsets, always on scalar boundaries.
/// `goal` is the column (counted in characters) vertical movement tries to return to.
struct Selection: Equatable {
    var anchor: Int
    var head: Int
    var goal: Int? = nil

    init(anchor: Int, head: Int, goal: Int? = nil) { self.anchor = anchor; self.head = head; self.goal = goal }
    init(caret: Int) { anchor = caret; head = caret }
    init(_ r: Range<Int>) { anchor = r.lowerBound; head = r.upperBound }

    var lower: Int { min(anchor, head) }
    var upper: Int { max(anchor, head) }
    var isEmpty: Bool { anchor == head }
    var range: Range<Int> { lower..<upper }
    var isReversed: Bool { head < anchor }

    static func == (a: Selection, b: Selection) -> Bool { a.anchor == b.anchor && a.head == b.head }
}

/// Sorts selections and merges the ones that overlap or touch (a caret touching a selection joins it).
func normalizeSelections(_ input: [Selection]) -> [Selection] {
    if input.count <= 1 { return input }
    let sorted = input.sorted { $0.lower != $1.lower ? $0.lower < $1.lower : $0.upper < $1.upper }
    var out: [Selection] = [sorted[0]]
    for s in sorted.dropFirst() {
        let last = out[out.count - 1]
        let touching = s.lower < last.upper || (s.lower == last.upper && (s.isEmpty || last.isEmpty))
        if touching {
            let lo = last.lower, hi = max(last.upper, s.upper)
            // keep the direction of the selection that reaches furthest
            let reversed = s.upper > last.upper ? s.isReversed : last.isReversed
            out[out.count - 1] = reversed ? Selection(anchor: hi, head: lo) : Selection(anchor: lo, head: hi)
        } else {
            out.append(s)
        }
    }
    return out
}
