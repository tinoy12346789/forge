import Foundation

private func dump(_ h: Highlighter, _ line: Int) -> String {
    let bytes = h.doc.buffer.lineBytes(line)
    return h.spans(forLine: line).map { s in
        "\(String(decoding: bytes[s.start..<s.end], as: UTF8.self)):\(s.kind)"
    }.joined(separator: " ")
}

private func hl(_ text: String) -> Highlighter { Highlighter(Document(text)) }

func highlighterTests(_ t: TestRunner) {
    t.test("hl.basicKinds") {
        let h = hl("fn add(a: Int, b: Int) -> Int { return a + 1 }")
        t.check(dump(h, 0) == "fn:keyword add:function (:punct a:text ::punct Int:type ,:punct b:text ::punct Int:type ):punct ->:punct Int:type {:punct return:keyword a:text +:punct 1:number }:punct", dump(h, 0))
        let spans = h.spans(forLine: 0)
        t.check(spans.first == HLSpan(start: 0, end: 2, kind: .keyword))
        t.check(h.kind(atLine: 0, column: 3) == .function)
        t.check(h.kind(atLine: 0, column: 7) == .text)
        t.check(h.kind(atLine: 0, column: 3 + 100) == .text)
        let b = hl("let x = sqrt(2.0) + foo(3) + sqrt")
        t.check(b.kind(atLine: 0, column: 8) == .builtin)
        t.check(b.kind(atLine: 0, column: 21) == .function)
        t.check(b.kind(atLine: 0, column: 29) == .text, "a builtin name without a call is a plain name")
        let k = hl("true false match Shape.Circle")
        t.check(k.kind(atLine: 0, column: 0) == .keyword && k.kind(atLine: 0, column: 11) == .keyword)
        t.check(k.kind(atLine: 0, column: 17) == .type && k.kind(atLine: 0, column: 23) == .type)
        let g = hl("fn  id<T>(x: T) -> T")
        t.check(g.kind(atLine: 0, column: 5) == .function, "name after fn, even before <T>")
    }
    t.test("hl.numbers") {
        t.check(dump(hl("0xFF_ff"), 0) == "0xFF_ff:number")
        t.check(dump(hl("1_000 3.25 1e5 2.5E-3"), 0) == "1_000:number 3.25:number 1e5:number 2.5E-3:number", dump(hl("1_000 3.25 1e5 2.5E-3"), 0))
        t.check(dump(hl("1..5"), 0) == "1:number ..:punct 5:number", dump(hl("1..5"), 0))
        t.check(dump(hl("12abc"), 0) == "12abc:error")
        t.check(dump(hl("x.y"), 0) == "x:text .:punct y:text")
        t.check(dump(hl("1e"), 0) == "1e:error", dump(hl("1e"), 0))
    }
    t.test("hl.strings") {
        let s = hl("let s = \"a\\nb\\u{1F600}c\" // done")
        t.check(dump(s, 0) == "let:keyword s:text =:punct \"a:string \\n:escape b:string \\u{1F600}:escape c\":string // done:comment", dump(s, 0))
        let u = hl("\"open")
        t.check(dump(u, 0) == "\"open:string")
        let e = hl("\"a\\\"b\" x")
        t.check(dump(e, 0) == "\"a:string \\\":escape b\":string x:text", dump(e, 0))
        t.check(dump(hl("\"// not a comment\""), 0) == "\"// not a comment\":string")
    }
    t.test("hl.comments") {
        let h = hl("a /* b\nc */ d\n/* x /* y */ z */ w\nlast")
        t.check(dump(h, 0) == "a:text /* b:comment", dump(h, 0))
        t.check(h.startState(of: 1) == 1)
        t.check(dump(h, 1) == "c */:comment d:text", dump(h, 1))
        t.check(dump(h, 2) == "/* x /* y */ z */:comment w:text", dump(h, 2))
        t.check(h.startState(of: 3) == 0)
        let u = hl("/* never ends\nstill\n\nx")
        t.check(u.startState(of: 3) == 1 && dump(u, 3) == "x:comment")
        t.check(dump(hl("// a /* b\nc"), 1) == "c:text", "a line comment hides a block opener")
        t.check(dump(hl("/* a // b */ c"), 0) == "/* a // b */:comment c:text")
        t.check(dump(hl("x @ é"), 0) == "x:text @:error é:error", dump(hl("x @ é"), 0))
    }
    t.test("hl.incrementalBasic") {
        let d = Document((0..<20000).map { "let v\($0) = \($0) // line" }.joined(separator: "\n"))
        let h = Highlighter(d)
        _ = h.spans(forLine: 19999)
        let first = h.linesScanned
        t.check(first >= 19999, "initial scan covers the file: \(first)")
        // an ordinary edit near the top: nothing below needs scanning
        d.setCaret(d.buffer.lineStart(100) + 3)
        d.insertText("xyz")
        _ = h.spans(forLine: 19999)
        t.check(h.linesScanned - first <= 3, "edit rescanned \(h.linesScanned - first) lines")
        // opening a comment turns everything below into comment text
        let s1 = h.linesScanned
        d.setCaret(d.buffer.lineStart(200))
        d.insertText("/* ")
        t.check(h.startState(of: 19999) == 1)
        t.check(h.linesScanned - s1 >= 19000)
        t.check(h.kind(atLine: 19999, column: 2) == .comment)
        // closing it again changes every state below, but only the lines somebody looks at get rescanned
        d.setCaret(d.buffer.lineStart(210))
        d.insertText("*/ ")
        let s2 = h.linesScanned
        for l in 205..<260 { _ = h.spans(forLine: l) }
        t.check(h.startState(of: 211) == 0 && h.kind(atLine: 250, column: 2) == .keyword)
        t.check(h.linesScanned - s2 <= 60, "visible lines rescanned \(h.linesScanned - s2)")
        t.check(h.startState(of: 19999) == 0)
        t.check(h.kind(atLine: 19999, column: 2) == .keyword)
        // an edit that leaves the states alone stops rescanning at once
        let s3 = h.linesScanned
        d.setCaret(d.buffer.lineStart(300))
        d.insertText("/* inline */ ")
        t.check(h.startState(of: 19999) == 0)
        t.check(h.linesScanned - s3 <= 3, "inline comment rescanned \(h.linesScanned - s3) lines")
        // undo restores the old states as well
        d.undoStep(); d.undoStep(); d.undoStep()
        t.check(h.startState(of: 19999) == 0 && h.kind(atLine: 150, column: 0) == .keyword)
    }
    t.test("hl.lineCountChanges") {
        let d = Document("a\n/* c\nd\ne */ f\ng")
        let h = Highlighter(d)
        t.check(h.startState(of: 4) == 0 && h.startState(of: 2) == 1)
        d.setCaret(d.buffer.lineStart(2))
        d.insertText("more\nlines\n")
        t.check(h.startState(of: 4) == 1 && h.startState(of: 6) == 0, "\(h.startState(of: 4)) \(h.startState(of: 6))")
        d.selectAll()
        d.deleteBackward()
        t.check(h.startState(of: 0) == 0 && dump(h, 0) == "")
        d.insertText("/*\n\n\n")
        t.check(h.startState(of: 3) == 1)
    }
    t.test("hl.randomIncremental") {
        // after random edits, a long-lived highlighter must agree with one built from scratch
        let pieces = ["/*", "*/", "\"", "//", "\n", "x", " ", "let ", "1.5", "\\", "(", "fn f", "é", "*", "/", "\n\n"]
        for seed in 1...80 {
            var rng = TestRNG(UInt64(seed) &+ 5000)
            let base = (0..<40).map { _ in pieces[rng.below(pieces.count)] }.joined()
            let d = Document(base)
            let h = Highlighter(d)
            for step in 0..<60 {
                switch rng.below(6) {
                case 0, 1, 2:
                    d.setCaret(d.snap(rng.below(d.length + 1)))
                    d.insertText(pieces[rng.below(pieces.count)])
                case 3:
                    d.setCaret(d.snap(rng.below(d.length + 1)))
                    d.deleteBackward()
                case 4: d.undoStep()
                default:
                    let a = rng.below(d.length + 1), b = rng.below(d.length + 1)
                    d.setSelections([Selection(anchor: a, head: b)])
                    d.deleteBackward()
                }
                if rng.below(3) == 0 { _ = h.spans(forLine: rng.below(d.buffer.lineCount)) }   // partial queries in between
                if step % 7 == 0 || step == 59 {
                    let fresh = Highlighter(Document(d.text))
                    var bad = false
                    for l in 0..<d.buffer.lineCount where h.spans(forLine: l) != fresh.spans(forLine: l) || h.startState(of: l) != fresh.startState(of: l) {
                        t.check(false, "seed \(seed) step \(step) line \(l): \(dump(h, l)) vs \(dump(fresh, l))")
                        bad = true
                        break
                    }
                    if bad { break }
                }
            }
        }
    }
}
