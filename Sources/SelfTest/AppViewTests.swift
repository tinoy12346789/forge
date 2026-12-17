import AppKit

private let noRange = NSRange(location: NSNotFound, length: 0)

private func makeView(_ text: String) -> EditorView {
    let v = EditorView(document: Document(text))
    v.frame = NSRect(x: 0, y: 0, width: 640, height: 320)
    v.updateSize()
    v.theme = .dark
    return v
}

private func render(_ v: EditorView) -> NSBitmapImageRep? {
    guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
    v.cacheDisplay(in: v.bounds, to: rep)
    return rep
}

private func rgb(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
    let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) ?? .black
    return (c.redComponent, c.greenComponent, c.blueComponent)
}

private func near(_ a: (r: CGFloat, g: CGFloat, b: CGFloat), _ c: NSColor, _ tol: CGFloat = 0.04) -> Bool {
    let s = c.usingColorSpace(.sRGB) ?? c
    return abs(a.r - s.redComponent) < tol && abs(a.g - s.greenComponent) < tol && abs(a.b - s.blueComponent) < tol
}

func appViewTests(_ t: TestRunner) {
    t.test("app.view.drawsTextGutterAndBreakpoints") {
        let v = makeView(forgeSamples[1].source)
        v.breakpoints = [3]
        guard let rep = render(v) else { t.check(false, "no bitmap"); return }
        if let path = ProcessInfo.processInfo.environment["FORGE_DUMP_PNG"], let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
        t.check(near(rgb(rep, 630, 310), v.theme.background), "empty area is the background colour")
        t.check(near(rgb(rep, 3, 300), v.theme.gutterBackground), "the gutter has its own colour")
        // colours in the first lines: several different syntax colours, not one
        var seen = Set<Int>()
        for y in 4..<60 { for x in Int(v.metrics.textOriginX)..<500 {
            let c = rgb(rep, x, y)
            seen.insert(Int(c.r * 8) * 100 + Int(c.g * 8) * 10 + Int(c.b * 8))
        } }
        t.check(seen.count >= 5, "text is drawn in several colours (\(seen.count))")
        // the breakpoint on line 3 is a red dot in the gutter
        let cy = Int(v.metrics.y(forLine: 2) + v.metrics.lineHeight / 2), cx = 5 + Int((v.metrics.lineHeight - 5) / 2)
        let dot = rgb(rep, cx, cy)
        t.check(dot.r > 0.6 && dot.g < 0.4 && dot.b < 0.4, "red breakpoint dot at \(cx),\(cy): \(dot); nearby \((0..<8).map { rgb(rep, 2 + $0 * 4, cy).r })")
        let other = rgb(rep, cx, Int(v.metrics.y(forLine: 3) + v.metrics.lineHeight / 2))
        t.check(!(other.r > 0.6 && other.g < 0.4), "no dot on the next line")
        // a stopped line is highlighted in the text area
        v.stoppedLine = 4
        if let rep2 = render(v) {
            let band = rgb(rep2, 600, Int(v.metrics.y(forLine: 3) + 8))
            t.check(!near(band, v.theme.background, 0.02), "the stopped line has a tint")
        }
        v.theme = .light
        if let rep3 = render(v) { t.check(near(rgb(rep3, 630, 310), EditorTheme.light.background), "the light theme draws too") }
    }

    t.test("app.view.growsWithTheText") {
        let v = makeView(String(repeating: "let value = 12345\n", count: 200))
        t.check(v.frame.height >= CGFloat(201) * v.metrics.lineHeight, "tall enough for every line: \(v.frame.height)")
        let before = v.frame.width
        v.insertText(String(repeating: "x", count: 300), replacementRange: noRange)
        t.check(v.frame.width > before, "wider after a long line")
        let g = v.metrics.gutterWidth
        v.doc.setCaret(v.doc.length)
        for _ in 0..<2000 { v.doc.insertText("\n") }
        t.check(v.metrics.gutterWidth > g, "more digits in the line numbers, more gutter")
    }

    t.test("app.view.typingAndCommands") {
        let v = makeView("")
        v.insertText("fn f() {", replacementRange: noRange)
        v.doCommandSelector(NSSelectorFromString("insertNewline:"))
        t.check(v.doc.text == "fn f() {\n    ", "newline indents: \(v.doc.text.debugDescription)")
        v.insertText("1", replacementRange: noRange)
        v.doCommandSelector(NSSelectorFromString("insertNewline:"))
        v.doCommandSelector(NSSelectorFromString("insertBacktab:"))
        t.check(v.doc.text.hasSuffix("1\n"), "back-tab removes the indent: \(v.doc.text.debugDescription)")
        v.doCommandSelector(NSSelectorFromString("insertTab:"))
        t.check(v.doc.text.hasSuffix("\n    "), "tab inserts to the next stop")
        v.doCommandSelector(NSSelectorFromString("deleteBackward:"))
        t.check(v.doc.text.hasSuffix("1\n"), "delete in the indent removes it back to the previous stop: \(v.doc.text.debugDescription)")
        v.doCommandSelector(NSSelectorFromString("moveToBeginningOfDocument:"))
        t.check(v.doc.selections.last?.head == 0)
        v.doCommandSelector(NSSelectorFromString("moveRightAndModifySelection:"))
        t.check(v.doc.selections.last?.range == 0..<1, "shift-right selects")
        v.doCommandSelector(NSSelectorFromString("moveToEndOfDocument:"))
        t.check(v.doc.selections.last?.head == v.doc.length)
        v.doCommandSelector(NSSelectorFromString("selectAll:"))
        t.check(v.doc.selections.last?.range == 0..<v.doc.length)
        v.doCommandSelector(NSSelectorFromString("deleteBackward:"))
        t.check(v.doc.text.isEmpty)
        v.undo(nil)
        t.check(!v.doc.text.isEmpty, "undo brings the text back")
        v.redo(nil)
        t.check(v.doc.text.isEmpty, "redo deletes it again")
        v.doCommandSelector(NSSelectorFromString("noSuchCommand:"))   // unknown commands are ignored
    }

    t.test("app.view.menuActions") {
        let v = makeView("a\nb\nc\n")
        v.doc.setCaret(0)
        v.toggleComment(nil)
        t.check(v.doc.text.hasPrefix("// a"), v.doc.text)
        v.toggleComment(nil)
        t.check(v.doc.text.hasPrefix("a\n"))
        v.duplicateLine(nil)
        t.check(v.doc.text == "a\na\nb\nc\n", v.doc.text.debugDescription)
        v.deleteLine(nil)
        v.moveLineDown(nil)
        t.check(v.doc.text == "a\nc\nb\n", v.doc.text.debugDescription)
        v.goTo(line: 3)
        t.check(v.doc.buffer.line(of: v.doc.selections.last!.head) == 2)
        v.goTo(line: 999)
        t.check(v.doc.buffer.line(of: v.doc.selections.last!.head) == v.doc.buffer.lineCount - 1, "clamped to the last line")
        let size = v.fontSize
        v.biggerText(nil); t.check(v.fontSize == size + 1)
        v.normalText(nil); t.check(v.fontSize == 13)
        for _ in 0..<50 { v.smallerText(nil) }
        t.check(v.fontSize >= 8, "text size has a floor")
    }

    t.test("app.view.pointsAndOffsets") {
        let text = "fn main() {\n    let x = 1\n\tlet y = 2\n}\n"
        let v = makeView(text)
        let n = text.utf8.count
        for off in [0, 3, 11, 12, 16, 22, 24, 25, 30, n - 2] {
            let p = v.point(forOffset: off)
            t.check(v.offset(at: NSPoint(x: p.x + 1, y: p.y + v.metrics.lineHeight / 2)) == off, "round trip \(off)")
        }
        t.check(v.offset(at: NSPoint(x: 5000, y: 0)) == 11, "past the end of a line: its end")
        t.check(v.offset(at: NSPoint(x: 0, y: 99999)) <= n)
    }

    t.test("app.view.breakpointsFollowTheirLines") {
        let v = makeView("a\nb\nc\nd\ne\n")
        var told: [Set<Int>] = []
        v.onBreakpointsChanged = { told.append($0) }
        v.toggleBreakpoint(line: 3)
        v.toggleBreakpoint(line: 5)
        t.check(v.breakpoints == [3, 5] && told.count == 2)
        v.doc.setCaret(0)
        v.doc.insertText("new\n")
        t.check(v.breakpoints == [4, 6], "a line added above pushes them down: \(v.breakpoints)")
        v.doc.setSelections([Selection(anchor: v.doc.buffer.lineStart(3), head: v.doc.buffer.lineStart(4))])
        _ = v.doc.cut()
        t.check(v.breakpoints == [5], "a deleted line takes its breakpoint, the other moves up: \(v.breakpoints)")
        v.toggleBreakpoint(line: 5)
        t.check(v.breakpoints.isEmpty)
        v.doc.setCaret(0)
        v.toggleBreakpointAtCaret(nil)
        t.check(v.breakpoints == [1])
    }
}
