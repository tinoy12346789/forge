import AppKit

private let noRange = NSRange(location: NSNotFound, length: 0)

private func makeView(_ text: String) -> EditorView {
    let v = EditorView(document: Document(text))
    v.frame = NSRect(x: 0, y: 0, width: 640, height: 320)
    v.theme = .dark
    return v
}

func appPaneTests(_ t: TestRunner) {
    t.test("app.view.completion") {
        let v = makeView("fn main() {\n    let count = 1\n    let other = 2\n    ")
        v.doc.setCaret(v.doc.length)
        v.insertText("c", replacementRange: noRange)
        v.insertText("o", replacementRange: noRange)
        t.check(v.popup != nil, "typing a name opens suggestions")
        t.check(v.popup?.items.contains { $0.label == "count" } == true, "\(v.popup?.items.map { $0.label } ?? [])")
        t.check(v.popup?.superview === v)
        v.doCommandSelector(NSSelectorFromString("moveDown:"))
        v.doCommandSelector(NSSelectorFromString("moveUp:"))
        v.doCommandSelector(NSSelectorFromString("cancelOperation:"))
        t.check(v.popup == nil, "escape closes the list")
        v.showCompletions(nil)
        guard let p = v.popup, let idx = p.items.firstIndex(where: { $0.label == "count" }) else { t.check(false, "no list to pick from"); return }
        p.selected = idx
        v.doCommandSelector(NSSelectorFromString("insertNewline:"))
        t.check(v.popup == nil && v.doc.text.hasSuffix("    count"), "return accepts the choice: \(v.doc.text.debugDescription)")
        v.insertText(" ", replacementRange: noRange)
        t.check(v.popup == nil, "a space closes it")
        // not offered inside a comment
        v.insertText("// co", replacementRange: noRange)
        t.check(v.popup == nil, "no suggestions in comments")
    }

    t.test("app.view.problemsAreMarked") {
        let v = makeView("fn main() {\n    let x: Int = \"no\"\n}\n")
        v.analyzeNow()
        t.check(!v.analyzer.diagnostics.isEmpty, "the checker found the mistake")
        t.check(!v.allSquiggles(forLine: 1).isEmpty && v.allSquiggles(forLine: 0).isEmpty, "underline on line 2 only")
        let off = v.doc.buffer.lineStart(1) + 18
        t.check(v.diagnosticMessage(at: off) != nil, "hover text at the mistake")
        t.check(v.diagnosticMessage(at: 0) == nil)
        // runtime problems are marked too, and clear on the next edit
        v.extraDiagnostics = [EditorDiagnostic(range: 0..<2, message: "from the GPU", hint: nil)]
        t.check(!v.allSquiggles(forLine: 0).isEmpty && v.diagnosticMessage(at: 1) == "from the GPU")
        v.doc.setCaret(v.doc.length)
        v.insertText(" ", replacementRange: noRange)
        t.check(v.extraDiagnostics.isEmpty, "editing clears them")
        var analysed = 0
        v.onAnalysis = { analysed += 1 }
        v.insertText("x", replacementRange: noRange)
        v.analyzeNow()
        t.check(analysed == 1, "analysis reports once")
        v.nextProblem(nil)
        t.check(v.doc.selections.last?.isEmpty == false, "next problem selects it")
    }

    t.test("app.view.inputMethods") {
        let v = makeView("ab")
        v.doc.setCaret(2)
        t.check(!v.hasMarkedText() && v.markedRange().location == NSNotFound)
        v.setMarkedText("e\u{301}", selectedRange: NSRange(location: 0, length: 1), replacementRange: noRange)
        t.check(v.hasMarkedText() && v.markedRange().location == 2, "composing text is not in the document yet")
        t.check(v.doc.text == "ab")
        v.insertText("\u{e9}", replacementRange: noRange)
        t.check(!v.hasMarkedText() && v.doc.text == "ab\u{e9}", "committed: \(v.doc.text)")
        let r = v.selectedRange()
        t.check(r.location == 3 && r.length == 0, "positions count UTF-16 units: \(r)")
        v.doCommandSelector(NSSelectorFromString("moveLeftAndModifySelection:"))
        t.check(v.selectedRange().length == 1, "a two-byte character is one unit")
        v.unmarkText()
        t.check(v.attributedSubstring(forProposedRange: NSRange(location: 0, length: 1), actualRange: nil) == nil)
        t.check(v.validAttributesForMarkedText().contains(.underlineStyle))
        t.check(v.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil).height > 0)
    }

    t.test("app.panes.output") {
        let o = OutputPane(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        o.set("one\n")
        o.append("two\n")
        o.append("")
        t.check(o.text == "one\ntwo\n", o.text)
        o.set("")
        t.check(o.text.isEmpty)
        o.append(String(repeating: "0123456789\n", count: 60_000))
        t.check(o.text.utf8.count < 450_000 && o.text.hasPrefix("[earlier output cut]"), "huge output is cut: \(o.text.utf8.count)")
    }

    t.test("app.panes.debugTree") {
        let p1 = DebugVariable(name: "p", type: "P", value: .structure(name: "P", fields: [StateField(name: "x", value: .int(3)), StateField(name: "tags", value: .array([.int(1), .int(2)]))]), text: "P(...)", truncated: false)
        let n = DebugVariable(name: "n", type: "Int", value: .int(7), text: "7", truncated: false)
        let big = DebugVariable(name: "xs", type: "[Int]", value: .array((0..<250).map { .int(Int64($0)) }), text: "...", truncated: true)
        let g = DebugVariable(name: "total", type: "Float", value: .float(2.5), text: "2.5", truncated: false)
        let pause = DebugPause(reason: .step, line: 4,
                               frames: [DebugStackFrame(function: "inner", line: 4, variables: [n, p1]), DebugStackFrame(function: "main", line: 9, variables: [big])],
                               globals: [g], output: "")
        let tree = debugTree(pause)
        t.check(tree.map { $0.title } == ["Call stack", "Globals"])
        let stack = tree[0].children
        t.check(stack.map { $0.title } == ["inner", "main"] && stack.map { $0.line } == [4, 9] && stack[0].detail == "line 4")
        t.check(stack[0].children.map { $0.title } == ["n", "p"] && stack[0].children[0].detail == "7")
        let pNode = stack[0].children[1]
        t.check(pNode.children.map { $0.title } == ["x", "tags"] && pNode.children[0].detail == "3" && pNode.children[1].detail == "2 items")
        t.check(pNode.children[1].children.map { $0.title } == ["[0]", "[1]"])
        let xs = stack[1].children[0]
        t.check(xs.children.count == 100 && xs.detail.contains("cut short"), "long arrays show a part: \(xs.children.count)")
        t.check(tree[1].children[0].detail == "2.5")
        var noGlobals = pause; noGlobals.globals = []
        t.check(debugTree(noGlobals).count == 1)

        let panel = DebugPanel(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var picked: (Int, Int)?
        panel.onSelectFrame = { picked = ($0, $1) }
        panel.show(pause)
        t.check(panel.outline.numberOfRows > 4, "rows: \(panel.outline.numberOfRows)")
        let row = panel.outline.row(forItem: panel.roots[0].children[1])
        t.check(row >= 0, "the second frame is listed")
        if row >= 0 { panel.outline.selectRowIndexes([row], byExtendingSelection: false) }
        t.check(picked?.0 == 1 && picked?.1 == 9, "choosing a frame reports its line: \(String(describing: picked))")
        panel.show(nil)
        t.check(panel.outline.numberOfRows == 0)
    }

    t.test("app.panes.preview") {
        let v = PreviewView(frame: NSRect(x: 0, y: 0, width: 200, height: 150))
        var img = ShaderImage(width: 4, height: 2)
        for i in 0..<8 { img.pixels[i * 4] = 1; img.pixels[i * 4 + 3] = 1 }
        t.check(v.layer?.contents == nil)
        v.show(img)
        t.check(v.layer?.contents != nil && v.lastSize == (4, 2))
        v.clear()
        t.check(v.layer?.contents == nil)
        img.pixels[0] = .nan
        v.show(img)       // not a number is drawn as black, not a crash
        t.check(v.layer?.contents != nil)
    }
}
