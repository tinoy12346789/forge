import AppKit

/// The text editor: draws a `Document` with colours, squiggles, carets and a gutter with breakpoints, and turns
/// keys and the mouse into document edits. All the editing rules live in `Document`; this class only shows them.
/// Put it in an NSScrollView as the document view.
final class EditorView: NSView {
    let doc: Document
    let highlighter: Highlighter
    let analyzer: Analyzer
    let completion: CompletionEngine

    var metrics = EditorMetrics()
    private(set) var font: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular)
    var fontSize: CGFloat = 13 { didSet { fontSize = min(max(fontSize, 8), 40); applyFont() } }
    var theme = EditorTheme.dark { didSet { needsDisplay = true } }

    /// Lines with a breakpoint, counted from 1 like the debugger does.
    var breakpoints = Set<Int>() { didSet { if oldValue != breakpoints { needsDisplay = true } } }
    /// The line the debugger is stopped on (counted from 1).
    var stoppedLine: Int? { didSet { if oldValue != stoppedLine { needsDisplay = true; if let l = stoppedLine { reveal(line: l - 1) } } } }

    /// Problems found when running (a shader the GPU cannot take, a live update that failed). They go away when the text changes.
    var extraDiagnostics: [EditorDiagnostic] = [] { didSet { needsDisplay = true } }

    var onBreakpointsChanged: ((Set<Int>) -> Void)?
    var onEdited: (() -> Void)?
    var onAnalysis: (() -> Void)?
    var onSelectionChanged: (() -> Void)?

    var longestColumns = 0
    var caretVisible = true
    var blinkTimer: Timer?
    var analyzeTimer: Timer?
    var dragAnchor = 0

    // completion popup
    var popup: CompletionPopup?
    var completionResult: CompletionResult?

    // text being composed by an input method (not part of the document until it is committed)
    var markedText: NSAttributedString?

    init(document: Document) {
        doc = document
        highlighter = Highlighter(document)
        analyzer = Analyzer(document)
        completion = CompletionEngine(document, highlighter: highlighter)
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        document.observe { [weak self] c in self?.textChanged(c) }
        applyFont()
        recomputeLongest()
        updateSize()
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
        theme = EditorTheme.current(for: self)
        analyzer.refresh()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    deinit { blinkTimer?.invalidate(); analyzeTimer?.invalidate() }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        theme = EditorTheme.current(for: self)
    }

    // MARK: font and size

    private func applyFont() {
        font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let advance = ("M" as NSString).size(withAttributes: [.font: font]).width
        metrics.charWidth = advance
        metrics.lineHeight = ceil(font.ascender - font.descender + font.leading) + 3
        metrics.tabWidth = doc.tabWidth
        let digits = max(3, String(doc.buffer.lineCount).count)
        metrics.gutterWidth = ceil(advance * CGFloat(digits)) + 34
        needsDisplay = true
        updateSize()
    }

    func recomputeLongest() {
        var m = 0
        for l in 0..<doc.buffer.lineCount { m = max(m, metrics.width(of: doc.buffer.lineBytes(l))) }
        longestColumns = m
    }

    private var sizing = false

    /// Makes the view as big as its text, and at least as big as the area it is shown in. The area comes from the
    /// scroll view's frame, worked out as if no scrollers were showing, so showing a scroller cannot change the answer
    /// (it used to: scroller appears, area shrinks, size changes, scroller disappears...).
    func updateSize() {
        if sizing { return }
        sizing = true
        defer { sizing = false }
        let content = metrics.contentSize(lineCount: doc.buffer.lineCount, longestColumns: longestColumns)
        var area = CGSize.zero
        if let sv = enclosingScrollView {
            area = NSScrollView.contentSize(forFrameSize: sv.frame.size, horizontalScrollerClass: nil, verticalScrollerClass: nil,
                                            borderType: sv.borderType, controlSize: .regular, scrollerStyle: sv.scrollerStyle)
        }
        let size = CGSize(width: ceil(max(content.width, area.width)), height: ceil(max(content.height, area.height)))
        if abs(frame.width - size.width) > 0.5 || abs(frame.height - size.height) > 0.5 { setFrameSize(size) }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
        if let sv = enclosingScrollView {
            sv.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(areaResized), name: NSView.frameDidChangeNotification, object: sv)
            updateSize()
        }
    }

    @objc private func areaResized(_ n: Notification) { updateSize() }

    // MARK: blinking caret

    override func becomeFirstResponder() -> Bool {
        startBlinking()
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        blinkTimer?.invalidate(); blinkTimer = nil
        caretVisible = true
        hideCompletion()
        needsDisplay = true
        return true
    }

    func startBlinking() {
        blinkTimer?.invalidate()
        caretVisible = true
        blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.caretVisible.toggle()
            self.needsDisplay = true
        }
    }

    // MARK: changes to the document

    private func textChanged(_ c: TextChange) {
        // Breakpoints follow their lines when lines are added or removed above them.
        if (c.removedLines != 0 || c.insertedLines != 0) && !breakpoints.isEmpty {
            // A breakpoint belongs to the text of its line. An edit that starts at the beginning of a line
            // leaves that line's text after the edit, so breakpoints on lines it removes go, and the one on the
            // line it started in follows its text. An edit that starts in the middle of a line keeps that line.
            let first = c.startLine + 1
            let atLineStart = c.offset == doc.buffer.lineStart(c.startLine)
            var moved = Set<Int>()
            for b in breakpoints {
                if atLineStart {
                    if b < first { moved.insert(b) }
                    else if b < first + c.removedLines { continue }
                    else { moved.insert(b - c.removedLines + c.insertedLines) }
                } else {
                    if b <= first { moved.insert(b) }
                    else if b <= first + c.removedLines { continue }
                    else { moved.insert(b - c.removedLines + c.insertedLines) }
                }
            }
            if moved != breakpoints {
                breakpoints = moved
                onBreakpointsChanged?(moved)
            }
        }
        let last = min(doc.buffer.lineCount - 1, c.startLine + c.insertedLines)
        if c.startLine <= last { for l in c.startLine...last { longestColumns = max(longestColumns, metrics.width(of: doc.buffer.lineBytes(l))) } }
        let digits = max(3, String(doc.buffer.lineCount).count)
        let g = ceil(metrics.charWidth * CGFloat(digits)) + 34
        if g != metrics.gutterWidth { metrics.gutterWidth = g }
        updateSize()
        if !extraDiagnostics.isEmpty { extraDiagnostics = [] }
        needsDisplay = true
        scheduleAnalysis()
        onEdited?()
    }

    func scheduleAnalysis() {
        analyzeTimer?.invalidate()
        analyzeTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in self?.analyzeNow() }
    }

    /// Checks the text now (otherwise it happens a moment after the last edit).
    func analyzeNow() {
        analyzeTimer?.invalidate(); analyzeTimer = nil
        if analyzer.refresh() { needsDisplay = true; onAnalysis?() }
    }

    // MARK: geometry helpers

    func lineBytes(_ l: Int) -> [UInt8] { doc.buffer.lineBytes(l) }

    /// Where the gutter starts: the left edge of what is showing, so it stays put while the text scrolls sideways.
    /// A view that is not on screen has no visible area; then it is simply at 0.
    var gutterX: CGFloat {
        let r = visibleRect
        return r.isNull || r.isInfinite || r.isEmpty ? 0 : r.minX
    }

    /// The screen position of a byte offset: the left edge of the character and the top of its line.
    func point(forOffset o: Int) -> NSPoint {
        let line = doc.buffer.line(of: o)
        let ls = doc.buffer.lineStart(line)
        let col = metrics.visualColumn(of: lineBytes(line), byteOffset: o - ls)
        return NSPoint(x: metrics.x(forColumn: col), y: metrics.y(forLine: line))
    }

    func offset(at p: NSPoint) -> Int {
        let line = metrics.line(atY: p.y, lineCount: doc.buffer.lineCount)
        let col = metrics.column(atX: p.x)
        let bytes = lineBytes(line)
        return doc.buffer.lineStart(line) + metrics.byteOffset(of: bytes, visualColumn: col)
    }

    func reveal(line: Int) {
        let y = metrics.y(forLine: max(0, line))
        scrollToVisible(NSRect(x: gutterX, y: y - metrics.lineHeight * 3, width: 1, height: metrics.lineHeight * 7))
    }

    func scrollCaretToVisible() {
        guard let head = doc.selections.last?.head else { return }
        let p = point(forOffset: head)
        scrollToVisible(NSRect(x: p.x - metrics.charWidth * 2, y: p.y - metrics.lineHeight, width: metrics.charWidth * 8, height: metrics.lineHeight * 3))
    }

    // MARK: drawing

    private func attributedLine(_ line: Int, _ bytes: [UInt8]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var col = 0
        let tab = metrics.tabWidth
        func add(_ lo: Int, _ hi: Int, _ color: NSColor) {
            guard hi > lo else { return }
            var s = ""
            for ch in String(decoding: bytes[lo..<hi], as: UTF8.self).unicodeScalars {
                if ch == "\t" { let n = tab - col % tab; s += String(repeating: " ", count: n); col += n }
                else { s.unicodeScalars.append(ch); col += 1 }
            }
            out.append(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color]))
        }
        var pos = 0
        for sp in highlighter.spans(forLine: line) where sp.start >= pos && sp.end <= bytes.count {
            add(pos, sp.start, theme.text)
            add(sp.start, sp.end, theme.color(for: sp.kind))
            pos = sp.end
        }
        add(pos, bytes.count, theme.text)
        return out
    }

    override func draw(_ dirty: NSRect) {
        theme.background.setFill()
        dirty.fill()
        let count = doc.buffer.lineCount
        let lines = visibleLines(metrics: metrics, minY: dirty.minY, maxY: dirty.maxY, lineCount: count)
        let lh = metrics.lineHeight
        let focused = window?.firstResponder === self && window?.isKeyWindow == true
        let caretLine: Int? = doc.selections.count == 1 && doc.selections[0].isEmpty ? doc.buffer.line(of: doc.selections[0].head) : nil
        let wide = bounds.width

        for line in lines {
            let y = metrics.y(forLine: line)
            if let s = stoppedLine, s - 1 == line {
                theme.stoppedLine.setFill()
                NSRect(x: 0, y: y, width: wide, height: lh).fill()
            } else if caretLine == line && focused {
                theme.currentLine.setFill()
                NSRect(x: 0, y: y, width: wide, height: lh).fill()
            }
        }

        // selections
        theme.selection.setFill()
        for sel in doc.selections where !sel.isEmpty {
            for line in lines {
                let ls = doc.buffer.lineStart(line), le = doc.buffer.lineEnd(line)
                guard sel.lower <= le && sel.upper > ls else { continue }
                let bytes = lineBytes(line)
                let c0 = metrics.visualColumn(of: bytes, byteOffset: max(sel.lower, ls) - ls)
                var c1 = metrics.visualColumn(of: bytes, byteOffset: min(sel.upper, le) - ls)
                if sel.upper > le { c1 += 1 }                // the line break is selected too
                NSRect(x: metrics.x(forColumn: c0), y: metrics.y(forLine: line), width: CGFloat(c1 - c0) * metrics.charWidth, height: lh).fill()
            }
        }

        // text, squiggles
        for line in lines {
            let y = metrics.y(forLine: line)
            let bytes = lineBytes(line)
            attributedLine(line, bytes).draw(at: NSPoint(x: metrics.textOriginX, y: y + 1))
            for sq in allSquiggles(forLine: line) {
                let c0 = metrics.visualColumn(of: bytes, byteOffset: sq.start)
                let c1 = max(c0 + 1, metrics.visualColumn(of: bytes, byteOffset: min(sq.end, bytes.count)))
                drawSquiggle(x0: metrics.x(forColumn: c0), x1: metrics.x(forColumn: c1), baseY: y + lh - 2)
            }
        }

        // text being composed
        if let m = markedText, let head = doc.selections.last?.head {
            let p = point(forOffset: head)
            let s = NSMutableAttributedString(attributedString: m)
            s.addAttributes([.font: font, .foregroundColor: theme.text, .underlineStyle: NSUnderlineStyle.single.rawValue], range: NSRange(location: 0, length: s.length))
            theme.background.setFill()
            NSRect(x: p.x, y: p.y, width: CGFloat(s.length) * metrics.charWidth, height: lh).fill()
            s.draw(at: NSPoint(x: p.x, y: p.y + 1))
        }

        // carets
        if focused && caretVisible {
            theme.caret.setFill()
            for sel in doc.selections {
                let p = point(forOffset: sel.head)
                NSRect(x: p.x - 1, y: p.y, width: 2, height: lh).fill()
            }
        }

        drawGutter(dirty: dirty, lines: lines, caretLine: caretLine)
    }

    func allSquiggles(forLine line: Int) -> [Squiggle] {
        var out = analyzer.squiggles(forLine: line)
        if !extraDiagnostics.isEmpty {
            let ls = doc.buffer.lineStart(line), le = doc.buffer.lineEnd(line)
            for d in extraDiagnostics where d.range.lowerBound <= le && d.range.upperBound > ls {
                let s = max(d.range.lowerBound, ls), e = min(d.range.upperBound, le)
                if e > s { out.append(Squiggle(start: s - ls, end: e - ls, message: d.message)) }
            }
        }
        return out
    }

    func diagnosticMessage(at offset: Int) -> String? {
        analyzer.diagnostic(at: offset)?.message ?? extraDiagnostics.first { $0.range.contains(offset) }?.message
    }

    private func drawSquiggle(x0: CGFloat, x1: CGFloat, baseY: CGFloat) {
        let path = NSBezierPath()
        var x = x0
        var up = false
        path.move(to: NSPoint(x: x, y: baseY))
        while x < x1 {
            x = min(x + 2, x1)
            up.toggle()
            path.line(to: NSPoint(x: x, y: baseY + (up ? -2 : 0)))
        }
        theme.error.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    private func drawGutter(dirty: NSRect, lines: Range<Int>, caretLine: Int?) {
        let gx = gutterX
        let w = metrics.gutterWidth
        theme.gutterBackground.setFill()
        NSRect(x: gx, y: dirty.minY, width: w, height: dirty.height).fill()
        let numFont = NSFont.monospacedDigitSystemFont(ofSize: max(9, fontSize - 2), weight: .regular)
        for line in lines {
            let y = metrics.y(forLine: line)
            let selected = caretLine == line
            let s = NSAttributedString(string: "\(line + 1)", attributes: [.font: numFont, .foregroundColor: selected ? theme.gutterTextCurrent : theme.gutterText])
            let size = s.size()
            s.draw(at: NSPoint(x: gx + w - 8 - size.width, y: y + (metrics.lineHeight - size.height) / 2))
            if breakpoints.contains(line + 1) {
                theme.breakpoint.setFill()
                let d = metrics.lineHeight - 5
                NSBezierPath(ovalIn: NSRect(x: gx + 5, y: y + 2.5, width: d, height: d)).fill()
            }
            if stoppedLine == line + 1 {
                let path = NSBezierPath()
                let cy = y + metrics.lineHeight / 2
                path.move(to: NSPoint(x: gx + 6, y: cy - 4))
                path.line(to: NSPoint(x: gx + 15, y: cy))
                path.line(to: NSPoint(x: gx + 6, y: cy + 4))
                path.close()
                NSColor.systemYellow.setFill()
                path.fill()
            }
        }
    }

    // MARK: breakpoints

    func toggleBreakpoint(line: Int) {
        if breakpoints.contains(line) { breakpoints.remove(line) } else { breakpoints.insert(line) }
        onBreakpointsChanged?(breakpoints)
    }

    @objc func toggleBreakpointAtCaret(_ sender: Any?) {
        guard let head = doc.selections.last?.head else { return }
        toggleBreakpoint(line: doc.buffer.line(of: head) + 1)
    }
}
