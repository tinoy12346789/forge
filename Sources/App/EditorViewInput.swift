import AppKit

// Keyboard, input methods, menu commands and the mouse for the editor view.

extension EditorView {
    /// Runs an edit or a movement, then brings the caret into view and restarts its blinking.
    func run(_ body: () -> Void) {
        body()
        afterCommand()
    }

    func afterCommand() {
        startBlinkingIfFocused()
        scrollCaretToVisible()
        needsDisplay = true
        onSelectionChanged?()
    }

    private func startBlinkingIfFocused() {
        if window?.firstResponder === self { startBlinking() }
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), event.charactersIgnoringModifiers == " " {
            showCompletions(nil)
            return
        }
        interpretKeyEvents([event])
    }

    // MARK: commands from the key bindings (arrows, delete, return...)

    func doCommandSelector(_ selector: Selector) {
        var name = NSStringFromSelector(selector)
        let extend = name.hasSuffix("AndModifySelection:")
        if extend { name = name.replacingOccurrences(of: "AndModifySelection:", with: ":") }

        if popup != nil {
            switch name {
            case "moveUp:": popup?.move(by: -1); return
            case "moveDown:": popup?.move(by: 1); return
            case "insertNewline:", "insertTab:": acceptCompletion(); return
            case "cancelOperation:": hideCompletion(); return
            default: break
            }
        }

        switch name {
        case "moveLeft:", "moveBackward:": run { doc.moveLeft(extend: extend) }
        case "moveRight:", "moveForward:": run { doc.moveRight(extend: extend) }
        case "moveUp:": run { doc.moveUp(extend: extend) }
        case "moveDown:": run { doc.moveDown(extend: extend) }
        case "moveWordLeft:", "moveWordBackward:": run { doc.moveWordLeft(extend: extend) }
        case "moveWordRight:", "moveWordForward:": run { doc.moveWordRight(extend: extend) }
        case "moveToBeginningOfLine:", "moveToLeftEndOfLine:", "moveToBeginningOfParagraph:": run { doc.moveToLineStart(extend: extend) }
        case "moveToEndOfLine:", "moveToRightEndOfLine:", "moveToEndOfParagraph:": run { doc.moveToLineEnd(extend: extend) }
        case "moveToBeginningOfDocument:": run { doc.moveToDocumentStart(extend: extend) }
        case "moveToEndOfDocument:": run { doc.moveToDocumentEnd(extend: extend) }
        case "pageUp:": run { doc.movePage(lines: -pageLines, extend: extend) }
        case "pageDown:": run { doc.movePage(lines: pageLines, extend: extend) }
        case "scrollPageUp:": enclosingScrollView?.pageUp(nil)
        case "scrollPageDown:": enclosingScrollView?.pageDown(nil)
        case "deleteBackward:", "deleteBackwardByDecomposingPreviousCharacter:": run { doc.deleteBackward() }; afterDeleting()
        case "deleteForward:": run { doc.deleteForward() }; hideCompletion()
        case "deleteWordBackward:": run { doc.deleteWordBackward() }; hideCompletion()
        case "deleteWordForward:": run { doc.deleteWordForward() }; hideCompletion()
        case "deleteToBeginningOfLine:":
            run { doc.moveToLineStart(extend: true, smart: false); doc.deleteBackward() }
            hideCompletion()
        case "insertNewline:", "insertNewlineIgnoringFieldEditor:": run { doc.insertNewline() }; hideCompletion()
        case "insertTab:": run { insertTabOrIndent() }; hideCompletion()
        case "insertBacktab:": run { doc.outdent() }
        case "cancelOperation:": run { doc.collapseToLast() }
        case "selectAll:": run { doc.selectAll() }
        case "complete:": showCompletions(nil)
        default: break
        }
    }

    var pageLines: Int { max(1, Int(visibleRect.height / metrics.lineHeight) - 1) }

    private func insertTabOrIndent() {
        let multiline = doc.selections.contains { !$0.isEmpty && doc.buffer.line(of: $0.lower) != doc.buffer.line(of: $0.upper) }
        if multiline { doc.indent(); return }
        let col = doc.column(of: doc.selections.last?.head ?? 0)
        doc.insertText(String(repeating: " ", count: doc.tabWidth - col % doc.tabWidth))
    }

    // MARK: menu actions

    @objc func undo(_ sender: Any?) { run { _ = doc.undoStep() }; hideCompletion() }
    @objc func redo(_ sender: Any?) { run { _ = doc.redoStep() }; hideCompletion() }

    @objc func copy(_ sender: Any?) {
        let s = doc.selectedText()
        guard !s.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    @objc func cut(_ sender: Any?) {
        var s = ""
        run { s = doc.cut() }
        guard !s.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        guard let s = NSPasteboard.general.string(forType: .string), !s.isEmpty else { return }
        run { doc.paste(s) }
        hideCompletion()
    }

    override func selectAll(_ sender: Any?) { run { doc.selectAll() } }
    @objc func toggleComment(_ sender: Any?) { run { doc.toggleLineComment() } }
    @objc func indentSelection(_ sender: Any?) { run { doc.indent() } }
    @objc func outdentSelection(_ sender: Any?) { run { doc.outdent() } }
    @objc func duplicateLine(_ sender: Any?) { run { doc.duplicateLines() } }
    @objc func deleteLine(_ sender: Any?) { run { doc.deleteLines() } }
    @objc func moveLineUp(_ sender: Any?) { run { doc.moveLinesUp() } }
    @objc func moveLineDown(_ sender: Any?) { run { doc.moveLinesDown() } }
    @objc func addCursorAbove(_ sender: Any?) { run { doc.addCursorAbove() } }
    @objc func addCursorBelow(_ sender: Any?) { run { doc.addCursorBelow() } }
    @objc func selectNextOccurrence(_ sender: Any?) { run { doc.selectNextOccurrence() } }
    @objc func biggerText(_ sender: Any?) { fontSize += 1 }
    @objc func smallerText(_ sender: Any?) { fontSize -= 1 }
    @objc func normalText(_ sender: Any?) { fontSize = 13 }

    @objc func nextProblem(_ sender: Any?) {
        analyzeNow()
        guard let d = analyzer.nextDiagnostic(after: doc.selections.last?.head ?? 0) else { NSSound.beep(); return }
        run { doc.setSelections([Selection(anchor: d.range.lowerBound, head: d.range.upperBound)]) }
    }

    /// Moves the caret to the start of a line (counted from 1) and shows it.
    func goTo(line: Int, column: Int = 0) {
        let l = min(max(line - 1, 0), doc.buffer.lineCount - 1)
        run { doc.setCaret(doc.offset(line: l, column: column)) }
    }

    // MARK: completion

    @objc func showCompletions(_ sender: Any?) {
        analyzeNow()
        refreshCompletion(force: true)
    }

    func refreshCompletion(force: Bool = false) {
        guard let r = completion.complete(), !r.items.isEmpty else { hideCompletion(); return }
        // A lone suggestion that is exactly what has been typed is not worth showing.
        if !force && r.items.count == 1 && r.items[0].label == r.prefix { hideCompletion(); return }
        completionResult = r
        let p = popup ?? CompletionPopup()
        p.theme = theme
        p.font = font
        p.items = Array(r.items.prefix(40))
        p.selected = 0
        p.onAccept = { [weak self] in self?.acceptCompletion() }
        if p.superview == nil { addSubview(p) }
        popup = p
        let size = p.preferredSize(charWidth: metrics.charWidth, lineHeight: metrics.lineHeight)
        let anchor = point(forOffset: r.replace.lowerBound)
        var origin = NSPoint(x: anchor.x, y: anchor.y + metrics.lineHeight)
        if origin.y + size.height > visibleRect.maxY, anchor.y - size.height >= visibleRect.minY { origin.y = anchor.y - size.height }
        p.frame = NSRect(origin: origin, size: size)
        p.needsDisplay = true
    }

    func hideCompletion() {
        popup?.removeFromSuperview()
        popup = nil
        completionResult = nil
    }

    func acceptCompletion() {
        guard let p = popup, let r = completionResult, p.selected < p.items.count else { hideCompletion(); return }
        let item = p.items[p.selected]
        hideCompletion()
        run { completion.apply(item, to: r) }
    }

    private func afterDeleting() {
        if popup != nil { refreshCompletion() }
    }

    // MARK: mouse

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(e.locationInWindow, from: nil)
        hideCompletion()
        if p.x < gutterX + metrics.gutterWidth {
            toggleBreakpoint(line: metrics.line(atY: p.y, lineCount: doc.buffer.lineCount) + 1)
            return
        }
        let off = offset(at: p)
        run {
            switch e.clickCount {
            case 1:
                if e.modifierFlags.contains(.option) {
                    doc.addCursor(at: off)
                } else if e.modifierFlags.contains(.shift), let last = doc.selections.last {
                    doc.setSelections([Selection(anchor: last.anchor, head: off)])
                } else {
                    doc.setCaret(off)
                }
            case 2: doc.selectWord(at: off)
            default: doc.selectLine(at: off)
            }
            dragAnchor = doc.selections.last?.anchor ?? off
        }
    }

    override func mouseDragged(with e: NSEvent) {
        autoscroll(with: e)
        let p = convert(e.locationInWindow, from: nil)
        let off = offset(at: p)
        var s = doc.selections
        if s.isEmpty { return }
        s[s.count - 1] = Selection(anchor: dragAnchor, head: off)
        run { doc.setSelections(s) }
    }

    override func mouseMoved(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if p.x < gutterX + metrics.gutterWidth { toolTip = nil; return }
        toolTip = diagnosticMessage(at: offset(at: p))
    }

    override func resetCursorRects() {
        addCursorRect(NSRect(x: gutterX + metrics.gutterWidth, y: visibleRect.minY, width: visibleRect.width, height: visibleRect.height), cursor: .iBeam)
        addCursorRect(NSRect(x: gutterX, y: visibleRect.minY, width: metrics.gutterWidth, height: visibleRect.height), cursor: .arrow)
    }
}

// MARK: input methods

extension EditorView: NSTextInputClient {
    override func doCommand(by selector: Selector) { doCommandSelector(selector) }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let s = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        markedText = nil
        guard !s.isEmpty else { needsDisplay = true; return }
        run { doc.insertText(s) }
        if s.unicodeScalars.count == 1, let c = s.utf8.first, HLScanner.isIdentPart(c) || c == 46 { refreshCompletion() }
        else { hideCompletion() }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let s = (string as? NSAttributedString) ?? NSAttributedString(string: (string as? String) ?? "")
        markedText = s.length == 0 ? nil : s
        hideCompletion()
        needsDisplay = true
    }

    func unmarkText() { markedText = nil; needsDisplay = true }
    func hasMarkedText() -> Bool { markedText != nil }

    func markedRange() -> NSRange {
        guard let m = markedText, let head = doc.selections.last?.head else { return NSRange(location: NSNotFound, length: 0) }
        return NSRange(location: doc.buffer.string(in: 0..<head).utf16.count, length: m.length)
    }

    func selectedRange() -> NSRange {
        guard let s = doc.selections.last else { return NSRange(location: 0, length: 0) }
        let loc = doc.buffer.string(in: 0..<s.lower).utf16.count
        return NSRange(location: loc, length: doc.buffer.string(in: s.lower..<s.upper).utf16.count)
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [.underlineStyle] }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let head = doc.selections.last?.head ?? 0
        let p = point(forOffset: head)
        let r = NSRect(x: p.x, y: p.y, width: metrics.charWidth, height: metrics.lineHeight)
        guard let w = window else { return r }
        return w.convertToScreen(convert(r, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int {
        guard let w = window else { return 0 }
        let local = convert(w.convertFromScreen(NSRect(origin: point, size: .zero)).origin, from: nil)
        return doc.buffer.string(in: 0..<offset(at: local)).utf16.count
    }
}
