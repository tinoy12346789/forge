import Foundation

// Test notation: `|` is a caret, ⟨ and ⟩ mark a selection.

private func make(_ s: String) -> Document {
    var text = "", sels: [Selection] = []
    var open: Int? = nil
    var off = 0
    for ch in s {
        switch ch {
        case "|": sels.append(Selection(caret: off))
        case "⟨": open = off
        case "⟩": if let o = open { sels.append(Selection(anchor: o, head: off)); open = nil }
        default: text.append(ch); off += String(ch).utf8.count
        }
    }
    let d = Document(text)
    d.setSelections(sels.isEmpty ? [Selection(caret: 0)] : sels)
    return d
}

private func render(_ d: Document) -> String {
    let bytes = Array(d.text.utf8)
    var marks: [(Int, String)] = []
    for s in d.selections {
        if s.isEmpty { marks.append((s.head, "|")) } else { marks.append((s.lower, "⟨")); marks.append((s.upper, "⟩")) }
    }
    var out = ""
    var last = 0
    for (o, m) in marks.sorted(by: { $0.0 < $1.0 }) {
        out += String(decoding: bytes[last..<o], as: UTF8.self) + m
        last = o
    }
    return out + String(decoding: bytes[last...], as: UTF8.self)
}

func documentTests(_ t: TestRunner) {
    t.test("selection.normalize") {
        let n = normalizeSelections([Selection(5..<8), Selection(caret: 2), Selection(7..<10), Selection(caret: 10), Selection(caret: 20)])
        t.check(n.map { $0.range } == [2..<2, 5..<10, 20..<20], "\(n.map { $0.range })")
        t.check(normalizeSelections([Selection(caret: 3), Selection(caret: 3)]).count == 1)
        t.check(normalizeSelections([Selection(anchor: 9, head: 4), Selection(2..<5)]).first?.range == 2..<9)
    }
    t.test("doc.typing") {
        let d = make("ab|cd")
        d.insertText("X")
        t.check(render(d) == "abX|cd", render(d))
        d.insertText("é")
        t.check(render(d) == "abXé|cd")
        let s = make("a⟨bc⟩d")
        s.insertText("Z")
        t.check(render(s) == "aZ|d")
    }
    t.test("doc.multiCursor") {
        let d = make("a|b|c|")
        d.insertText("-")
        t.check(render(d) == "a-|b-|c-|", render(d))
        d.deleteBackward()
        t.check(render(d) == "a|b|c|", render(d))
        let e = make("one |two |three")
        e.deleteWordBackward()
        t.check(e.text == "three" && e.selections.count == 1, e.text)
        let f = make("⟨ab⟩ ⟨cd⟩")
        f.insertText("x")
        t.check(render(f) == "x| x|", render(f))
        t.check(f.selections.count == 2)
    }
    t.test("doc.undoCoalescing") {
        let d = make("|")
        for c in "hello" { d.insertText(String(c)) }
        t.check(d.text == "hello")
        t.check(d.undo.nodeCount == 2, "typing made \(d.undo.nodeCount) nodes")
        d.undoStep()
        t.check(d.text == "" && render(d) == "|")
        d.redoStep()
        t.check(d.text == "hello" && render(d) == "hello|")
        // a movement-free break: newline starts a new step
        d.insertText("\n")
        d.insertText("x")
        d.undoStep()
        t.check(d.text == "hello\n")
        d.undoStep()
        t.check(d.text == "hello")
        // backspace runs coalesce too
        d.deleteBackward(); d.deleteBackward(); d.deleteBackward()
        t.check(d.text == "he")
        d.undoStep()
        t.check(d.text == "hello", d.text)
        d.undoStep()
        t.check(d.text == "")
    }
    t.test("doc.undoSelections") {
        let d = make("a⟨bc⟩d")
        d.insertText("Z")
        d.undoStep()
        t.check(render(d) == "a⟨bc⟩d", render(d))
        d.redoStep()
        t.check(render(d) == "aZ|d")
        let m = make("x|y|z")
        m.insertText("1")
        m.undoStep()
        t.check(render(m) == "x|y|z" && m.text == "xyz")
    }
    t.test("doc.undoBranches") {
        let d = make("|")
        d.insertText("a"); d.breakUndoGrouping()
        d.insertText("b"); d.breakUndoGrouping()
        t.check(d.text == "ab")
        d.undoStep()
        t.check(d.text == "a")
        d.insertText("c")                    // new branch beside "b"
        t.check(d.text == "ac")
        let branchC = d.undo.current
        d.undoStep()
        t.check(d.text == "a" && d.undo.current.children.count == 2)
        d.redoStep()
        t.check(d.text == "ac", "redo follows the newest branch")
        // go to the old branch directly
        let parent = branchC.parent!
        let old = parent.children.first { $0 !== branchC }!
        d.jump(to: old)
        t.check(d.text == "ab", d.text)
        d.jump(to: branchC)
        t.check(d.text == "ac")
        d.jump(to: d.undo.root)
        t.check(d.text == "")
    }
    t.test("doc.modifiedFlag") {
        let d = make("a|")
        t.check(!d.isModified)
        d.insertText("b")
        t.check(d.isModified)
        d.markSaved()
        t.check(!d.isModified)
        d.undoStep()
        t.check(d.isModified)
        d.redoStep()
        t.check(!d.isModified)
    }
    t.test("doc.newlineIndent") {
        let d = make("fn f() {|}")
        d.insertText("\n")
        t.check(render(d) == "fn f() {\n    |\n}", render(d))
        d.insertText("x")
        d.insertText("\n")
        t.check(render(d) == "fn f() {\n    x\n    |\n}", render(d))
        d.insertText("}")
        t.check(render(d) == "fn f() {\n    x\n}|\n}", render(d))
        let e = make("  abc|def")
        e.insertText("\n")
        t.check(render(e) == "  abc\n  |def", render(e))
        let f = make("let x = 1|")
        f.insertText("\n")
        t.check(render(f) == "let x = 1\n|")
    }
    t.test("doc.backspaceIndent") {
        let d = make("        |x")
        d.deleteBackward()
        t.check(render(d) == "    |x", render(d))
        d.deleteBackward()
        t.check(render(d) == "|x")
        let e = make("   |x")
        e.deleteBackward()
        t.check(render(e) == "|x", "three spaces go back to the previous tab stop")
        let e5 = make("     |x")
        e5.deleteBackward()
        t.check(render(e5) == "    |x")
        let f = make("ab |")
        f.deleteBackward()
        t.check(render(f) == "ab|")
        let g = make("é|")
        g.deleteBackward()
        t.check(render(g) == "|" && g.text == "")
        let h = make("|é")
        h.deleteForward()
        t.check(h.text == "")
    }
    t.test("doc.movement") {
        let d = make("héllo wörld\nsecond line\n|x")
        d.moveUp()
        t.check(render(d) == "héllo wörld\n|second line\nx", render(d))
        d.moveToLineEnd()
        t.check(render(d) == "héllo wörld\nsecond line|\nx")
        d.moveUp()
        t.check(render(d) == "héllo wörld|\nsecond line\nx", render(d))   // clamped to the shorter line
        d.moveDown()
        t.check(render(d) == "héllo wörld\nsecond line|\nx", "goal column is remembered: \(render(d))")
        d.moveToDocumentStart()
        d.moveRight(); d.moveRight()
        t.check(render(d) == "hé|llo wörld\nsecond line\nx", "moves by character, not byte: \(render(d))")
        d.moveWordRight()
        t.check(render(d) == "héllo| wörld\nsecond line\nx", render(d))
        d.moveWordRight()
        t.check(render(d) == "héllo wörld|\nsecond line\nx", render(d))
        d.moveWordLeft()
        t.check(render(d) == "héllo |wörld\nsecond line\nx", render(d))
        d.moveToDocumentEnd()
        d.moveDown()
        t.check(render(d) == "héllo wörld\nsecond line\nx|")
        d.moveToDocumentStart()
        d.moveUp()
        t.check(render(d) == "|héllo wörld\nsecond line\nx")
    }
    t.test("doc.selectionMovement") {
        let d = make("abc|def")
        d.moveRight(extend: true); d.moveRight(extend: true)
        t.check(render(d) == "abc⟨de⟩f", render(d))
        d.moveLeft()
        t.check(render(d) == "abc|def", "left collapses to the start: \(render(d))")
        d.moveRight(extend: true)
        d.moveRight()
        t.check(render(d) == "abcd|ef")
        d.moveLeft(extend: true); d.moveLeft(extend: true)
        t.check(render(d) == "ab⟨cd⟩ef")
        t.check(d.selections[0].isReversed)
        d.selectAll()
        t.check(render(d) == "⟨abcdef⟩")
        let h = make("   |foo")
        h.moveToLineStart()
        t.check(render(h) == "|   foo")
        h.moveToLineStart()
        t.check(render(h) == "   |foo")
        let w = make("foo.bar|")
        w.moveWordLeft()
        t.check(render(w) == "foo.|bar")
        w.moveWordLeft()
        t.check(render(w) == "foo|.bar")
    }
    t.test("doc.addCursors") {
        let d = make("abc|\nabcdef\nab")
        d.addCursorBelow()
        d.addCursorBelow()
        t.check(render(d) == "abc|\nabc|def\nab|", render(d))
        d.insertText("!")
        t.check(d.text == "abc!\nabc!def\nab!")
        d.collapseToLast()
        t.check(d.selections.count == 1)
        let e = make("x\ny\nz|")
        e.addCursorAbove()
        t.check(render(e) == "x\ny|\nz|", render(e))
        let f = make("|a")
        f.addCursor(at: 1)
        f.addCursor(at: 1)
        t.check(f.selections.count == 2)
    }
    t.test("doc.words") {
        let d = make("foo ba|r baz")
        t.check(d.wordRange(at: 6) == 4..<7)
        d.selectWord(at: 5)
        t.check(render(d) == "foo ⟨bar⟩ baz")
        t.check(d.wordRange(at: 3) == 0..<3)       // at the end of a word
        let e = make("a  b")
        t.check(e.wordRange(at: 2) == nil)
        let l = make("one\ntw|o\nthree")
        l.selectLine(at: 5)
        t.check(render(l) == "one\n⟨two\n⟩three", render(l))
    }
    t.test("doc.selectNextOccurrence") {
        let d = make("foo bar foo baz foo|")
        d.setSelections([Selection(caret: 1)])
        d.selectNextOccurrence()
        t.check(render(d) == "⟨foo⟩ bar foo baz foo", render(d))
        d.selectNextOccurrence()
        t.check(render(d) == "⟨foo⟩ bar ⟨foo⟩ baz foo", render(d))
        d.selectNextOccurrence()
        d.selectNextOccurrence()                 // wraps, nothing new to add
        t.check(d.selections.count == 3, "\(d.selections.count)")
        d.insertText("qux")
        t.check(d.text == "qux bar qux baz qux", d.text)
    }
    t.test("doc.clipboard") {
        let d = make("⟨ab⟩c⟨de⟩")
        t.check(d.selectedText() == "ab\nde")
        let cut = d.cut()
        t.check(cut == "ab\nde" && d.text == "c")
        let p = make("|x|y|")
        p.paste("1\n2\n3")
        t.check(p.text == "1x2y3", p.text)
        let q = make("|x|")
        q.paste("a\nb\nc")
        t.check(q.text == "a\nb\ncxa\nb\nc", q.text)
        let c = make("|")
        c.paste("a\r\nb")
        t.check(c.text == "a\nb")
        let nl = Document("one\r\ntwo\rthree")
        t.check(nl.text == "one\ntwo\nthree")
    }
    t.test("doc.indent") {
        let d = make("|ab")
        d.insertText("xy")
        d.indent()
        t.check(d.text == "xy  ab", d.text)
        let m = make("⟨one\ntwo\n\nfour⟩")
        m.indent()
        t.check(m.text == "    one\n    two\n\n    four", m.text)
        t.check(render(m) == "⟨    one\n    two\n\n    four⟩", render(m))
        m.outdent()
        t.check(m.text == "one\ntwo\n\nfour")
        m.undoStep()
        t.check(m.text == "    one\n    two\n\n    four")
        let o = make("  x|\n\ty\n      z")
        o.selectAll()
        o.outdent()
        t.check(o.text == "x\ny\n  z", o.text)
        let end = make("a\n⟨b\n⟩c")
        end.indent()
        t.check(end.text == "a\n    b\nc", "a selection ending at a line start leaves that line alone")
    }
    t.test("doc.comment") {
        let d = make("⟨a\n  b\n\nc⟩")
        d.toggleLineComment()
        t.check(d.text == "// a\n//   b\n\n// c", d.text)
        d.toggleLineComment()
        t.check(d.text == "a\n  b\n\nc", d.text)
        let e = make("  x|\n    y")
        e.selectAll()
        e.toggleLineComment()
        t.check(e.text == "  // x\n  //   y", e.text)
        let f = make("//x|")
        f.toggleLineComment()
        t.check(f.text == "x")
        let g = make("|\n")
        g.toggleLineComment()
        t.check(g.text == "\n" && !g.isModified)
    }
    t.test("doc.moveLines") {
        let d = make("a\nb|\nc\nd")
        d.moveLinesUp()
        t.check(render(d) == "b|\na\nc\nd", render(d))
        d.moveLinesUp()
        t.check(render(d) == "b|\na\nc\nd")
        d.moveLinesDown()
        d.moveLinesDown()
        t.check(render(d) == "a\nc\nb|\nd", render(d))
        d.moveLinesDown()
        d.moveLinesDown()
        t.check(render(d) == "a\nc\nd\nb|", render(d))
        d.undoStep()
        t.check(render(d) == "a\nc\nb|\nd", render(d))
        let m = make("1\n⟨2\n3⟩\n4")
        m.moveLinesUp()
        t.check(render(m) == "⟨2\n3⟩\n1\n4", render(m))
    }
    t.test("doc.duplicateDelete") {
        let d = make("a\nb|\nc")
        d.duplicateLines()
        t.check(render(d) == "a\nb\nb|\nc", render(d))
        d.deleteLines()
        t.check(render(d) == "a\nb\n|c", render(d))
        let e = make("a\nb\nc|")
        e.deleteLines()
        t.check(render(e) == "a\nb|", render(e))
        let f = make("only|")
        f.deleteLines()
        t.check(f.text == "")
        let g = make("a\n|b\n")
        g.deleteLines()
        t.check(g.text == "a\n", g.text)
    }
    t.test("doc.changeEvents") {
        let d = make("one\ntwo|")
        var lines = d.buffer.lineCount
        var count = 0
        d.onChange = { c in lines += c.insertedLines - c.removedLines; count += 1 }
        d.insertText("\nthree\nfour")
        t.check(lines == d.buffer.lineCount && count == 1)
        d.undoStep()
        t.check(lines == d.buffer.lineCount && d.buffer.lineCount == 2)
        d.selectAll()
        d.deleteBackward()
        t.check(lines == d.buffer.lineCount && d.buffer.lineCount == 1)
        t.check(d.version == 3)
    }
    t.test("doc.randomCommands") {
        // Random command sequences: undoing everything restores the start, redoing restores the end,
        // selections stay valid, and change events track the line count.
        for seed in 1...60 {
            var rng = TestRNG(UInt64(seed) &+ 900)
            let startText = "fn main() {\n    let x = 1\n    if x > 0 {\n        x += 2\n    }\n}\n"
            let d = Document(startText)
            d.setCaret(rng.below(d.length + 1))
            var lines = d.buffer.lineCount
            d.onChange = { c in lines += c.insertedLines - c.removedLines }
            var ok = true
            var lastEditSel = d.selections, lastVersion = d.version
            for step in 0..<120 {
                let cmd = rng.below(26)
                switch cmd {
                case 0, 1, 2: d.insertText(["a", "é", "{", "}", " ", "xy", "\n", "foo bar"][rng.below(8)])
                case 3: d.insertNewline()
                case 4, 5: d.deleteBackward()
                case 6: d.deleteForward()
                case 7: d.deleteWordBackward()
                case 8: d.deleteWordForward()
                case 9: d.moveLeft(extend: rng.below(2) == 0)
                case 10: d.moveRight(extend: rng.below(2) == 0)
                case 11: d.moveUp(extend: rng.below(2) == 0)
                case 12: d.moveDown(extend: rng.below(2) == 0)
                case 13: d.moveWordLeft(extend: rng.below(2) == 0)
                case 14: d.moveWordRight(extend: rng.below(2) == 0)
                case 15: d.addCursorBelow()
                case 16: d.addCursorAbove()
                case 17: d.indent()
                case 18: d.outdent()
                case 19: d.toggleLineComment()
                case 20: d.moveLinesUp()
                case 21: d.moveLinesDown()
                case 22: d.duplicateLines()
                case 23: d.selectNextOccurrence()
                case 24: d.setSelections([Selection(anchor: rng.below(d.length + 1), head: rng.below(d.length + 1))])
                default: d.paste(["q", "a\nb", "{\n}"][rng.below(3)])
                }
                if d.version != lastVersion { lastVersion = d.version; lastEditSel = d.selections }
                // invariants
                if lines != d.buffer.lineCount { ok = false; t.check(false, "seed \(seed) step \(step): line count drifted") ; break }
                var prevUpper = -1
                for s in d.selections {
                    if s.anchor < 0 || s.head > d.length || s.anchor > d.length || s.lower < prevUpper || d.snap(s.head) != s.head {
                        ok = false; t.check(false, "seed \(seed) step \(step): bad selections \(d.selections) after command \(cmd) text \(d.text.debugDescription)"); break
                    }
                    prevUpper = s.upper
                }
                if !ok { break }
                if !String(decoding: d.buffer.bytes(in: 0..<d.length), as: UTF8.self).utf8.elementsEqual(d.buffer.bytes(in: 0..<d.length)) {
                    ok = false; t.check(false, "seed \(seed): text is not valid UTF-8"); break
                }
            }
            if !ok { continue }
            let final = d.text, finalSel = lastEditSel
            while d.undoStep() {}
            t.check(d.text == startText, "seed \(seed): undo did not restore the start")
            while d.redoStep() {}
            t.check(d.text == final, "seed \(seed): redo did not restore the end")
            t.check(d.selections == finalSel, "seed \(seed): redo selections differ")
            t.check(lines == d.buffer.lineCount)
        }
    }
}
