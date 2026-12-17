import Foundation

private func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

/// A valid Forge program of roughly `lines` lines.
func generateBigProgram(lines: Int) -> String {
    var out = "struct Pt { let x: Int; var y: Float }\n\n"
    let per = 12
    let n = max(1, lines / per)
    out.reserveCapacity(n * 260)
    for i in 0..<n {
        out += "fn f\(i)(a: Int, b: Int) -> Int {\n"
        out += "    let t = a * 2 + b\n"
        out += "    var s = 0\n"
        out += "    for i in 0..4 {\n"
        out += "        s += t + i\n"
        out += "    }\n"
        out += "    if s > 10 { s = s - 1 } else { s = s + 1 }\n"
        out += "    // adjust \(i)\n"
        out += i == 0 ? "    return s\n" : "    return s + f\(i - 1)(a, b)\n"
        out += "}\n\n"
        out += "let g\(i) = \"value \(i)\"\n"
    }
    out += "\nfn main() -> Int { f0(1, 2) }\n"
    return out
}

/// Times the editor on a large document and prints one line per operation.
func runEditorBench(lines: Int) {
    var rows: [(String, Double, String)] = []
    func time<T>(_ name: String, _ note: String = "", _ body: () -> T) -> T {
        let t0 = now()
        let r = body()
        rows.append((name, now() - t0, note))
        return r
    }
    let src = time("generate program") { generateBigProgram(lines: lines) }
    let doc = time("open (build text buffer)", "\(src.utf8.count / 1000) KB") { Document(src) }
    let nLines = doc.buffer.lineCount
    rows[rows.count - 1].2 += ", \(nLines) lines"
    let hl = Highlighter(doc)
    let visible = 60
    func paint(_ top: Int) -> Int {
        var n = 0
        for l in max(0, top)..<min(max(0, top) + visible, doc.buffer.lineCount) { n += hl.spans(forLine: l).count }
        return n
    }
    _ = time("highlight first screen") { paint(0) }
    _ = time("highlight screen at the middle", "needs states of all lines above") { paint(nLines / 2) }
    _ = time("highlight screen at the end") { paint(nLines - visible) }
    _ = time("highlight everything once", "all lines") {
        var n = 0
        for l in 0..<doc.buffer.lineCount { n += hl.spans(forLine: l).count }
        return n
    }

    // analysis and completion on the untouched program (it has no errors)
    let pristine = Document(src)
    let an0 = Analyzer(pristine)
    _ = time("analyze whole file (parse + check)") { an0.refresh() }
    rows[rows.count - 1].2 = "\(an0.diagnostics.count) diagnostics"
    let eng0 = CompletionEngine(pristine)
    let midLine = nLines / 2
    pristine.setCaret(pristine.buffer.lineEnd(midLine - 3))
    pristine.insertText("\n    s")
    var n0 = 0
    _ = time("completion in the middle of a function") { n0 = eng0.complete()?.items.count ?? -1; return n0 }
    rows[rows.count - 1].2 = "\(n0) items"
    pristine.insertText("\n    t.")
    _ = time("completion after a dot") { n0 = eng0.complete()?.items.count ?? -1; return n0 }
    rows[rows.count - 1].2 = "\(n0) items"
    CompletionEngine.stubThreshold = Int.max
    _ = time("completion without cutting other bodies", "for comparison") { eng0.complete()?.items.count ?? -1 }
    CompletionEngine.stubThreshold = 40

    // typing in the middle, repainting the screen after each key
    let mid = doc.buffer.lineStart(nLines / 2) + 4
    doc.setCaret(mid)
    let keys = 2000
    var worst = 0.0
    let tType = now()
    for k in 0..<keys {
        let t0 = now()
        doc.insertText(k % 40 == 39 ? " " : "x")
        _ = paint(nLines / 2 - 30)
        worst = max(worst, now() - t0)
    }
    rows.append(("type \(keys) keys + repaint", now() - tType, String(format: "%.3f ms per key, worst %.2f ms", (now() - tType) / Double(keys), worst)))

    let tNL = now()
    for _ in 0..<300 { doc.insertNewline(); _ = paint(nLines / 2 - 30) }
    rows.append(("300 newlines + repaint", now() - tNL, String(format: "%.3f ms each", (now() - tNL) / 300)))

    let tBS = now()
    for _ in 0..<500 { doc.deleteBackward(); _ = paint(nLines / 2 - 30) }
    rows.append(("500 backspaces + repaint", now() - tBS, String(format: "%.3f ms each", (now() - tBS) / 500)))

    // undo and redo of everything just typed
    var undone = 0
    _ = time("undo all steps") { while doc.undoStep() { undone += 1 }; return undone }
    rows[rows.count - 1].2 = "\(undone) steps"
    var redone = 0
    _ = time("redo all steps") { while doc.redoStep() { redone += 1 }; return redone }
    rows[rows.count - 1].2 = "\(redone) steps"
    _ = paint(nLines / 2 - 30)

    // random access
    var rng = TestRNG(99)
    _ = time("100,000 line lookups", "line(of:) + lineStart") {
        var s = 0
        for _ in 0..<100_000 {
            let o = rng.below(doc.length)
            let l = doc.buffer.line(of: o)
            s &+= doc.buffer.lineStart(l)
        }
        return s
    }
    _ = time("move caret down 1,000 lines") {
        doc.setCaret(0)
        for _ in 0..<1000 { doc.moveDown() }
    }
    _ = time("add 500 cursors below + type") {
        doc.setCaret(doc.buffer.lineStart(1000))
        for _ in 0..<500 { doc.addCursorBelow() }
        doc.insertText("z")
    }
    doc.collapseToLast()
    _ = time("toggle comment on 10,000 lines") {
        doc.setSelections([Selection(anchor: doc.buffer.lineStart(2000), head: doc.buffer.lineStart(12000))])
        doc.toggleLineComment()
    }
    _ = paint(2000)
    _ = time("indent 10,000 lines") { doc.indent() }
    _ = paint(2000)
    _ = time("move 1 line down, 20 times") {
        doc.setCaret(doc.buffer.lineStart(5000))
        for _ in 0..<20 { doc.moveLinesDown() }
    }
    _ = time("select all + copy text") { doc.selectAll(); return doc.selectedText().utf8.count }
    _ = time("select all + replace with one char") { doc.insertText("q") }
    _ = time("undo the replace") { doc.undoStep() }
    _ = time("full text as String") { doc.text.utf8.count }

    // typing `/*` at the top turns every line below into a comment
    doc.setCaret(0)
    _ = time("type /* at the top + repaint") { doc.insertText("/*"); return paint(0) }
    _ = time("repaint a screen at the end", "state of all lines above must be recomputed") { paint(doc.buffer.lineCount - visible) }
    doc.undoStep()

    // analysis
    doc.setCaret(doc.buffer.lineStart(doc.buffer.lineCount / 2) + 4)
    doc.insertText("x")
    let engine = CompletionEngine(doc, highlighter: hl)
    var items = 0
    _ = time("completion in the middle") { items = engine.complete()?.items.count ?? -1; return items }
    rows[rows.count - 1].2 = "\(items) items"
    doc.setCaret(doc.length)
    _ = time("completion at the very end") { engine.complete()?.items.count ?? -1 }

    let w = rows.map { $0.0.count }.max() ?? 20
    print("editor timing on \(nLines) lines")
    for (n, ms, note) in rows {
        print(n.padding(toLength: w + 2, withPad: " ", startingAt: 0), String(format: "%10.2f ms", ms), "  ", note)
    }
}
