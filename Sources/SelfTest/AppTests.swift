import AppKit

private func appHostExe() -> String { Bundle.main.executablePath ?? CommandLine.arguments[0] }

func appTests(_ t: TestRunner) {
    appMetricsTests(t)
    appSampleTests(t)
    // Views belong to the main thread; the tests run on a helper thread, so hand these over.
    DispatchQueue.main.sync {
        _ = NSApplication.shared
        appViewTests(t)
        appPaneTests(t)
    }
    appSessionTests(t)
    appWindowTests(t)
}

// MARK: layout arithmetic

private func appMetricsTests(_ t: TestRunner) {
    t.test("app.metrics.columns") {
        var m = EditorMetrics()
        m.charWidth = 8; m.lineHeight = 16; m.gutterWidth = 40; m.textInset = 8; m.topInset = 4; m.tabWidth = 4
        t.check(m.x(forColumn: 0) == 48 && m.x(forColumn: 3) == 72)
        t.check(m.y(forLine: 2) == 36)
        t.check(m.column(atX: 48) == 0 && m.column(atX: 51) == 0 && m.column(atX: 53) == 1 && m.column(atX: 10) == 0)
        t.check(m.line(atY: 4, lineCount: 10) == 0 && m.line(atY: 36, lineCount: 10) == 2 && m.line(atY: 9999, lineCount: 10) == 9 && m.line(atY: -5, lineCount: 10) == 0)
        let line = Array("a\tb\u{e9}c".utf8)            // a, tab, b, e-acute (2 bytes), c
        t.check(m.visualColumn(of: line, byteOffset: 0) == 0)
        t.check(m.visualColumn(of: line, byteOffset: 1) == 1)
        t.check(m.visualColumn(of: line, byteOffset: 2) == 4, "the tab runs to column 4")
        t.check(m.visualColumn(of: line, byteOffset: 3) == 5)
        t.check(m.visualColumn(of: line, byteOffset: 5) == 6, "a two-byte character is one column")
        t.check(m.width(of: line) == 7)
        // and back again
        for off in [0, 1, 2, 3, 5, 6] { t.check(m.byteOffset(of: line, visualColumn: m.visualColumn(of: line, byteOffset: off)) == off, "round trip \(off)") }
        t.check(m.byteOffset(of: line, visualColumn: 2) == 1, "inside a tab, near its start: before it")
        t.check(m.byteOffset(of: line, visualColumn: 3) == 2, "inside a tab, near its end: after it")
        t.check(m.byteOffset(of: line, visualColumn: 99) == line.count)
        t.check(m.byteOffset(of: [], visualColumn: 5) == 0)
    }

    t.test("app.metrics.visibleLines") {
        var m = EditorMetrics()
        m.lineHeight = 10; m.topInset = 0
        t.check(visibleLines(metrics: m, minY: 0, maxY: 50, lineCount: 100) == 0..<6)
        t.check(visibleLines(metrics: m, minY: 100, maxY: 130, lineCount: 100) == 9..<14)
        t.check(visibleLines(metrics: m, minY: 0, maxY: 5000, lineCount: 7) == 0..<7)
        t.check(visibleLines(metrics: m, minY: 0, maxY: 50, lineCount: 0).isEmpty)
        let size = m.contentSize(lineCount: 10, longestColumns: 20)
        t.check(size.height >= 100 && size.width > m.textOriginX, "\(size)")
    }
}

// MARK: the built-in examples

private func appSampleTests(_ t: TestRunner) {
    t.test("app.samples.areValidPrograms") {
        let kinds: [ProgramKind] = [.program, .program, .live, .shader]
        t.check(forgeSamples.count == kinds.count)
        for (i, s) in forgeSamples.enumerated() where i < kinds.count {
            let p = checkSource(s.source)
            t.check(!p.hasErrors, "\(s.name): \(p.diagnostics.map { $0.message })")
            t.check(detectKind(s.source) == kinds[i], "\(s.name) is \(String(describing: detectKind(s.source)))")
        }
        t.check(!checkSource(newDocumentText).hasErrors && detectKind(newDocumentText) == .program)
        t.check(detectKind("fn helper() {}\n") == nil)
        t.check(detectKind("fn main( {") == nil, "broken code has no kind")
    }

    t.test("app.problems.areDescribedWithLines") {
        let src = "fn main() {\n    let x: Int = \"a\"\n}\n"
        let ps = [Problem(range: 16..<17, message: "bad"), Problem(range: nil, message: "other")]
        let text = describe(ps, in: src)
        t.check(text == "line 2, column 5: bad\nother", text)
        let lc = lineAndColumn(of: 0, in: src)
        t.check(lc.line == 1 && lc.column == 1)
        t.check(lineAndColumn(of: src.utf8.count, in: src).line == 4)
    }
}
