import Foundation

// Cursor movement and selection commands. None of these touch the text or the undo history.

extension Document {
    /// Moves every head with `target`; without `extend` the selections collapse to carets.
    private func moveHeads(extend: Bool, keepGoal: Bool = false, _ target: (Selection) -> Int) {
        var out: [Selection] = []
        for s in selections {
            let h = target(s)
            out.append(Selection(anchor: extend ? s.anchor : h, head: h, goal: keepGoal ? s.goal : nil))
        }
        selections = normalizeSelections(out)
    }

    func moveLeft(extend: Bool = false) {
        moveHeads(extend: extend) { s in
            if !extend && !s.isEmpty { return s.lower }
            return s.head > 0 ? self.prevScalar(s.head) : 0
        }
    }
    func moveRight(extend: Bool = false) {
        moveHeads(extend: extend) { s in
            if !extend && !s.isEmpty { return s.upper }
            return s.head < self.length ? self.nextScalar(s.head) : self.length
        }
    }
    func moveWordLeft(extend: Bool = false) { moveHeads(extend: extend) { self.wordLeft(from: $0.head) } }
    func moveWordRight(extend: Bool = false) { moveHeads(extend: extend) { self.wordRight(from: $0.head) } }

    func moveUp(extend: Bool = false) { moveVertically(-1, extend: extend) }
    func moveDown(extend: Bool = false) { moveVertically(1, extend: extend) }

    private func moveVertically(_ dir: Int, extend: Bool) {
        var out: [Selection] = []
        for s in selections {
            let line = buffer.line(of: s.head)
            let goal = s.goal ?? column(of: s.head)
            let target = line + dir
            let h: Int
            if target < 0 { h = 0 }
            else if target >= buffer.lineCount { h = length }
            else { h = offset(line: target, column: goal) }
            out.append(Selection(anchor: extend ? s.anchor : h, head: h, goal: goal))
        }
        selections = normalizeSelections(out)
    }

    func movePage(lines: Int, extend: Bool = false) {
        for _ in 0..<abs(lines) { lines < 0 ? moveUp(extend: extend) : moveDown(extend: extend) }
    }

    /// Home: first press goes to the first non-blank character, the next to the start of the line.
    func moveToLineStart(extend: Bool = false, smart: Bool = true) {
        moveHeads(extend: extend) { s in
            let line = self.buffer.line(of: s.head)
            let ls = self.buffer.lineStart(line)
            guard smart else { return ls }
            let first = ls + self.indentation(of: line).count
            return s.head == first ? ls : (s.head > first || s.head == ls ? first : ls)
        }
    }
    func moveToLineEnd(extend: Bool = false) {
        moveHeads(extend: extend) { self.buffer.lineEnd(self.buffer.line(of: $0.head)) }
    }
    func moveToDocumentStart(extend: Bool = false) { moveHeads(extend: extend) { _ in 0 } }
    func moveToDocumentEnd(extend: Bool = false) { moveHeads(extend: extend) { _ in self.length } }

    func selectAll() { selections = [Selection(anchor: 0, head: length)] }

    /// Collapses to the last selection's head (Escape after multi-cursor editing).
    func collapseToLast() {
        if let l = selections.last { selections = [Selection(caret: l.head)] }
    }

    // MARK: multiple cursors

    func addCursor(at offset: Int) {
        setSelections(selections + [Selection(caret: offset)])
    }
    func addCursorAbove() { addCursorVertically(-1) }
    func addCursorBelow() { addCursorVertically(1) }
    private func addCursorVertically(_ dir: Int) {
        var out = selections
        for s in selections {
            let line = buffer.line(of: s.head) + dir
            if line < 0 || line >= buffer.lineCount { continue }
            let goal = s.goal ?? column(of: s.head)
            out.append(Selection(anchor: offset(line: line, column: goal), head: offset(line: line, column: goal), goal: goal))
        }
        selections = normalizeSelections(out)
    }

    /// The identifier-like word around `offset`, if any.
    func wordRange(at offset: Int) -> Range<Int>? {
        var p = offset
        let onWord = p < length && Document.charClass(byteAt(p)) == .word
        if !onWord { if p > 0 && Document.charClass(byteAt(p - 1)) == .word { p -= 1 } else { return nil } }
        var lo = p, hi = p
        while lo > 0 && Document.charClass(byteAt(lo - 1)) == .word { lo -= 1 }
        while hi < length && Document.charClass(byteAt(hi)) == .word { hi += 1 }
        return lo..<hi
    }

    func selectWord(at offset: Int) {
        if let r = wordRange(at: offset) { selections = [Selection(r)] } else { selections = [Selection(caret: offset)] }
    }
    func selectLine(at offset: Int) {
        let l = buffer.line(of: offset)
        let end = l + 1 < buffer.lineCount ? buffer.lineStart(l + 1) : length
        selections = [Selection(anchor: buffer.lineStart(l), head: end)]
    }

    /// Cmd+D: with carets, selects the word under each; otherwise adds the next match of the last selection.
    func selectNextOccurrence() {
        if selections.contains(where: { $0.isEmpty }) {
            let widened = selections.map { s -> Selection in
                if !s.isEmpty { return s }
                if let r = wordRange(at: s.head) { return Selection(r) }
                return s
            }
            selections = normalizeSelections(widened)
            return
        }
        guard let last = selections.last else { return }
        let needle = buffer.bytes(in: last.range)
        if needle.isEmpty { return }
        let hay = buffer.bytes(in: 0..<length)
        var from = last.upper
        for pass in 0..<2 {
            if let at = Document.find(needle, in: hay, from: from, to: pass == 0 ? hay.count : last.lower) {
                if !selections.contains(where: { $0.lower == at }) {
                    selections = normalizeSelections(selections + [Selection(at..<(at + needle.count))])
                }
                return
            }
            from = 0
        }
    }

    static func find(_ needle: [UInt8], in hay: [UInt8], from: Int, to: Int) -> Int? {
        let n = needle.count
        if n == 0 || to - from < n { return nil }
        var i = from
        let first = needle[0]
        while i + n <= to {
            if hay[i] == first {
                var j = 1
                while j < n && hay[i + j] == needle[j] { j += 1 }
                if j == n { return i }
            }
            i += 1
        }
        return nil
    }

    // MARK: clipboard text

    /// The selected text, one piece per selection joined by newlines; carets contribute nothing.
    func selectedText() -> String {
        selections.filter { !$0.isEmpty }.map { buffer.string(in: $0.range) }.joined(separator: "\n")
    }

    func cut() -> String {
        let t = selectedText()
        if !t.isEmpty { perform(selections.filter { !$0.isEmpty }.map { PlannedEdit(range: $0.range, text: []) }, kind: .other) }
        return t
    }

    /// Pastes; with as many selections as lines in the text, each selection gets its own line.
    func paste(_ s: String) {
        let text = Document.normalizeNewlines(s)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if selections.count > 1 && lines.count == selections.count {
            let plan = zip(selections, lines).map { PlannedEdit(range: $0.range, text: Array($1.utf8)) }
            perform(plan, kind: .other)
        } else {
            perform(selections.map { PlannedEdit(range: $0.range, text: Array(text.utf8)) }, kind: .other)
        }
    }
}
