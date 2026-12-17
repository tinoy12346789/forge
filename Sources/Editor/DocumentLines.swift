import Foundation

// Line-oriented commands: indent, outdent, comment toggling, moving and duplicating lines.

extension Document {
    /// Every line touched by a selection, ascending. A selection that ends at the very start of a line does
    /// not include that line.
    func affectedLines() -> [Int] {
        var set = Set<Int>()
        for s in selections {
            let a = buffer.line(of: s.lower)
            var b = buffer.line(of: s.upper)
            if !s.isEmpty && b > a && s.upper == buffer.lineStart(b) { b -= 1 }
            for l in a...b { set.insert(l) }
        }
        return set.sorted()
    }

    private func remapped(_ plan: [PlannedEdit]) -> [Selection] {
        // the start of a selection stays in front of text inserted at its position; a caret moves past it
        selections.map { s in
            if s.isEmpty { let c = map(s.head, through: plan); return Selection(caret: c) }
            let lo = map(s.lower, through: plan, staysBefore: true), hi = map(s.upper, through: plan)
            return s.isReversed ? Selection(anchor: hi, head: lo) : Selection(anchor: lo, head: hi)
        }
    }

    /// Moves the selections by `shift` along with a block of lines that ends at `blockEnd`; a selection that
    /// reached into the next line (ending at its start) ends at the end of the block instead.
    private func shifted(by shift: Int, blockEnd: Int) -> [Selection] {
        selections.map { s in
            Selection(anchor: min(s.anchor, blockEnd) + shift, head: min(s.head, blockEnd) + shift)
        }
    }

    /// Tab: with a selection over several lines, indents them; otherwise inserts spaces up to the next tab stop.
    func indent() {
        let multiLine = selections.contains { !$0.isEmpty && buffer.line(of: $0.lower) != buffer.line(of: $0.upper) }
        if multiLine {
            let plan = affectedLines().filter { buffer.lineEnd($0) > buffer.lineStart($0) }.map {
                PlannedEdit(range: buffer.lineStart($0)..<buffer.lineStart($0), text: indentUnit)
            }
            perform(plan, kind: .other, selectionsAfter: remapped(plan))
        } else {
            let plan = selections.map { s -> PlannedEdit in
                let col = column(of: s.lower)
                return PlannedEdit(range: s.range, text: [UInt8](repeating: 32, count: tabWidth - col % tabWidth))
            }
            perform(plan, kind: .other)
        }
    }

    /// Shift+Tab: removes up to one indent unit (spaces or a tab) from every affected line.
    func outdent() {
        var plan: [PlannedEdit] = []
        for l in affectedLines() {
            let ls = buffer.lineStart(l)
            let lead = indentation(of: l)
            var n = 0
            if lead.first == 9 { n = 1 } else { while n < lead.count && n < tabWidth && lead[n] == 32 { n += 1 } }
            if n > 0 { plan.append(PlannedEdit(range: ls..<(ls + n), text: [])) }
        }
        perform(plan, kind: .other, selectionsAfter: remapped(plan))
    }

    /// Comments the affected lines with `//`, or removes the comment when every non-blank line has one.
    func toggleLineComment() {
        let lines = affectedLines()
        var infos: [(line: Int, indent: Int, commented: Bool)] = []
        for l in lines {
            let bytes = buffer.lineBytes(l)
            let ind = bytes.prefix { $0 == 32 || $0 == 9 }.count
            if ind == bytes.count { continue }   // blank
            infos.append((l, ind, ind + 1 < bytes.count && bytes[ind] == 47 && bytes[ind + 1] == 47))
        }
        if infos.isEmpty { return }
        var plan: [PlannedEdit] = []
        if infos.allSatisfy({ $0.commented }) {
            for i in infos {
                let at = buffer.lineStart(i.line) + i.indent
                let spaceAfter = at + 2 < length && byteAt(at + 2) == 32
                plan.append(PlannedEdit(range: at..<(at + (spaceAfter ? 3 : 2)), text: []))
            }
        } else {
            let col = infos.map { $0.indent }.min() ?? 0
            for i in infos {
                let at = buffer.lineStart(i.line) + col
                plan.append(PlannedEdit(range: at..<at, text: Array("// ".utf8)))
            }
        }
        perform(plan, kind: .other, selectionsAfter: remapped(plan))
    }

    // MARK: moving and duplicating whole lines

    private func blockBounds() -> (first: Int, last: Int) {
        let l = affectedLines()
        return (l.first ?? 0, l.last ?? 0)
    }

    func moveLinesUp() {
        let (a, b) = blockBounds()
        if a == 0 { return }
        let start = buffer.lineStart(a - 1), end = buffer.lineEnd(b)
        let above = buffer.lineBytes(a - 1)
        let block = buffer.bytes(in: buffer.lineStart(a)..<end)
        let shift = -(above.count + 1)
        perform([PlannedEdit(range: start..<end, text: block + [10] + above)], kind: .other,
                selectionsAfter: shifted(by: shift, blockEnd: buffer.lineEnd(b)))
    }

    func moveLinesDown() {
        let (a, b) = blockBounds()
        if b + 1 >= buffer.lineCount { return }
        let start = buffer.lineStart(a), end = buffer.lineEnd(b + 1)
        let below = buffer.lineBytes(b + 1)
        let block = buffer.bytes(in: start..<buffer.lineEnd(b))
        let shift = below.count + 1
        perform([PlannedEdit(range: start..<end, text: below + [10] + block)], kind: .other,
                selectionsAfter: shifted(by: shift, blockEnd: buffer.lineEnd(b)))
    }

    /// Copies the affected lines below themselves; the selections move to the copy.
    func duplicateLines() {
        let (a, b) = blockBounds()
        let end = buffer.lineEnd(b)
        let block = buffer.bytes(in: buffer.lineStart(a)..<end)
        let shift = block.count + 1
        perform([PlannedEdit(range: end..<end, text: [10] + block)], kind: .other,
                selectionsAfter: selections.map { Selection(anchor: $0.anchor + shift, head: $0.head + shift) })
    }

    /// Deletes the affected lines, newline included.
    func deleteLines() {
        let (a, b) = blockBounds()
        var start = buffer.lineStart(a), end = b + 1 < buffer.lineCount ? buffer.lineStart(b + 1) : length
        if b + 1 >= buffer.lineCount && start > 0 { start -= 1 }   // last line: take the newline before it
        perform([PlannedEdit(range: start..<end, text: [])], kind: .other, selectionsAfter: [Selection(caret: start)])
    }
}
