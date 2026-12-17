import AppKit

// Drives real window controllers. The test thread waits and polls; every touch of a view goes through the main
// thread, which keeps running its run loop meanwhile (see onBigStack).

private func onMain<T>(_ body: () -> T) -> T {
    if Thread.isMainThread { return body() }
    return DispatchQueue.main.sync(execute: body)
}

private func waitUntil(_ seconds: Double = 15, _ cond: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if onMain(cond) { return true }; Thread.sleep(forTimeInterval: 0.03) }
    return onMain(cond)
}

func appWindowTests(_ t: TestRunner) {
    let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
    onMain { _ = NSApplication.shared }

    t.test("app.window.runsAndDebugs") {
        let c = onMain { EditorWindowController(text: forgeSamples[0].source, executable: exe) }
        t.check(onMain { c.window?.title == "Untitled" && c.window?.toolbar != nil && c.window?.contentView != nil })
        onMain { c.runProgram(nil) }
        t.check(waitUntil { c.output.text.contains("Fibonacci numbers") && c.statusLabel.stringValue.hasPrefix("Finished") }, "run: \(onMain { c.statusLabel.stringValue })")
        t.check(onMain { c.output.text.contains("34\n") && c.statusLabel.stringValue.contains("6765") })
        t.check(onMain { !c.isShowingPreview && !c.isShowingVariables }, "no preview or variables for a plain run")

        // debug: breakpoint in fib (line 3), the variables panel shows up
        onMain { c.editor.toggleBreakpoint(line: 3); c.debugProgram(nil) }
        t.check(waitUntil { c.session.state == .paused && c.editor.stoppedLine == 3 }, "stopped: \(onMain { c.statusLabel.stringValue })")
        t.check(onMain { c.isShowingVariables && !c.isShowingPreview && c.debugPanel.outline.numberOfRows >= 3 })
        t.check(onMain { c.validateMenuItem(NSMenuItem(title: "", action: #selector(EditorWindowController.stepOver(_:)), keyEquivalent: "")) }, "stepping allowed while stopped")
        t.check(onMain { !c.validateMenuItem(NSMenuItem(title: "", action: #selector(EditorWindowController.runProgram(_:)), keyEquivalent: "")) }, "run is off while stopped")
        onMain { c.stepOut(nil) }
        t.check(waitUntil { c.session.state == .paused && c.statusLabel.stringValue.hasPrefix("Stepped") }, "step out: \(onMain { c.statusLabel.stringValue })")
        onMain { c.editor.toggleBreakpoint(line: 3); c.continueProgram(nil) }
        t.check(waitUntil { c.session.state == .idle && c.statusLabel.stringValue.hasPrefix("Finished") }, "continue: \(onMain { c.statusLabel.stringValue })")
        t.check(onMain { c.editor.stoppedLine == nil && !c.isShowingVariables }, "the stop marker and the panel go away")
        t.check(onMain { c.validateMenuItem(NSMenuItem(title: "", action: #selector(EditorWindowController.runProgram(_:)), keyEquivalent: "")) && !c.validateMenuItem(NSMenuItem(title: "", action: #selector(EditorWindowController.stopProgram(_:)), keyEquivalent: "")) })
        onMain { c.window?.close() }
    }

    t.test("app.window.shaderPreviewAndStop") {
        let c = onMain { EditorWindowController(text: forgeSamples[3].source, executable: exe) }
        onMain { c.session.shaderSize = (80, 60); c.runProgram(nil) }
        if !waitUntil(10, { c.session.state == .shader }) {
            t.check(onMain { c.statusLabel.stringValue.contains("GPU") || c.statusLabel.stringValue.contains("problem") }, "no GPU: \(onMain { c.statusLabel.stringValue })")
            onMain { c.window?.close() }
            return
        }
        t.check(waitUntil { c.preview.lastSize == (80, 60) && c.preview.layer?.contents != nil }, "the picture arrived")
        t.check(onMain { c.isShowingPreview && !c.isShowingVariables })
        // breaking the shader marks the problem in the editor and keeps the picture
        onMain {
            c.editor.doc.setCaret(c.editor.doc.length)
            c.editor.insertText("fn extra(x: Float) -> Float { let a = [x]\n a[0] }\nfn shade2() {}\n", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        onMain { c.editor.doc.setCaret(0); c.editor.insertText("// edited\n", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        t.check(waitUntil { c.statusLabel.stringValue.contains("Showing") || c.statusLabel.stringValue.contains("Not updated") }, onMain { c.statusLabel.stringValue })
        onMain { c.stopProgram(nil) }
        t.check(waitUntil { c.session.state == .idle && !c.isShowingPreview && c.preview.layer?.contents == nil }, "stopping hides the preview")
        onMain { c.window?.close() }
    }

    t.test("app.window.liveEditsFollow") {
        let c = onMain { EditorWindowController(text: forgeSamples[2].source, executable: exe) }
        onMain { c.runProgram(nil) }
        t.check(waitUntil(20) { c.output.text.contains("60\n") }, "live frames print: \(onMain { c.output.text.debugDescription })")
        onMain {
            let at = c.editor.doc.text.range(of: "print(ticks)")!
            let off = c.editor.doc.text.utf8.distance(from: c.editor.doc.text.utf8.startIndex, to: at.lowerBound.samePosition(in: c.editor.doc.text.utf8)!)
            c.editor.doc.setSelections([Selection(anchor: off, head: off + 12)])
            c.editor.insertText("print(ticks + 5000)", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        t.check(waitUntil(20) { c.output.text.contains("5120\n") || c.output.text.contains("5180\n") || c.output.text.contains("5240\n") }, "the edit reached the running program (after 0.35 s): \(onMain { c.output.text.debugDescription })")
        t.check(onMain { c.statusLabel.stringValue.hasPrefix("Updated") || c.statusLabel.stringValue.hasPrefix("Live") }, onMain { c.statusLabel.stringValue })
        onMain { c.window?.close() }
        t.check(onMain { c.session.state == .idle }, "closing the window ends the program")
    }

    t.test("app.window.titleSavingAndPosition") {
        let c = onMain { EditorWindowController(text: "fn main() {\n    print(1)\n}\n", executable: exe) }
        t.check(onMain { c.window?.isDocumentEdited == false })
        onMain {
            c.editor.doc.setCaret(c.editor.doc.length)
            c.editor.insertText("// more\n", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        t.check(onMain { c.window?.isDocumentEdited == true && c.positionLabel.stringValue.hasPrefix("Line 5, column 1") }, onMain { c.positionLabel.stringValue })
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("forge-window-test-\(getpid()).forge")
        defer { try? FileManager.default.removeItem(at: url) }
        onMain { c.fileURL = url }
        t.check(onMain { c.saveDocument(nil) }, "saved")
        t.check((try? String(contentsOf: url, encoding: .utf8)) == "fn main() {\n    print(1)\n}\n// more\n")
        t.check(onMain { c.window?.isDocumentEdited == false && c.window?.title == url.lastPathComponent && c.confirmClose() })
        onMain { c.editor.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        t.check(onMain { c.window?.isDocumentEdited == true })
        onMain { c.doc.markSaved(); c.window?.close() }
    }

    t.test("app.window.layoutSettlesWhenShown") {
        let text = (1...300).map { "// line \($0) with some text to make the line a little longer than nothing" }.joined(separator: "\n") + "\nfn main() {}\n"
        let c = onMain { EditorWindowController(text: text, executable: exe) }
        onMain { c.showWindow(nil) }
        Thread.sleep(forTimeInterval: 0.5)
        func snapshot() -> [CGFloat] {
            onMain {
                c.window?.contentView?.layoutSubtreeIfNeeded()
                return [c.editor.frame.width, c.editor.frame.height, c.editorScroll.frame.width, c.editorScroll.frame.height]
            }
        }
        var snaps: [[CGFloat]] = []
        for _ in 0..<6 { snaps.append(snapshot()); Thread.sleep(forTimeInterval: 0.1) }
        t.check(Set(snaps.map { "\($0)" }).count == 1, "the layout stays put: \(snaps)")
        let s = snaps[0]
        t.check(s[2] > 300 && s[3] > 200, "the editor area has a size: \(s)")
        t.check(s[1] >= 301 * onMain { c.editor.metrics.lineHeight }, "tall enough for every line")
        t.check(s[0] >= s[2] - 1, "at least as wide as the area it is shown in")
        // jumping far down scrolls
        onMain { c.editor.goTo(line: 280) }
        Thread.sleep(forTimeInterval: 0.2)
        let y = onMain { c.editorScroll.contentView.bounds.origin.y }
        t.check(y > 1000, "scrolled to the caret: \(y)")
        // resizing the window keeps everything consistent and settled
        onMain { c.window?.setContentSize(NSSize(width: 900, height: 520)) }
        Thread.sleep(forTimeInterval: 0.3)
        let a = snapshot()
        Thread.sleep(forTimeInterval: 0.2)
        t.check(a == snapshot(), "settled after a resize: \(a)")
        // typing makes the document wider when a line gets long
        let w0 = a[0]
        onMain { c.editor.doc.setCaret(c.editor.doc.length); c.editor.insertText(String(repeating: "x", count: 400), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        Thread.sleep(forTimeInterval: 0.3)
        let b = snapshot()
        t.check(b[0] > w0, "wider for a long line: \(w0) -> \(b[0])")
        Thread.sleep(forTimeInterval: 0.2)
        t.check(b == snapshot(), "settled with a horizontal scroller")
        onMain { c.doc.markSaved(); c.window?.close() }
    }

    t.test("app.log.keepsTheTextAndTheEnd") {
        onMain {
            let p = OutputPane(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
            p.set("a\nb")
            p.append("c\nd\n")
            t.check(p.text == "a\nbc\nd\n", "\(p.text.debugDescription)")
            p.append("")
            t.check(p.text == "a\nbc\nd\n", "an empty append changes nothing")
            for i in 0..<30_000 { p.append("line number \(i) with a few more characters\n") }
            t.check(p.text.utf8.count <= LogView.limit && p.text.hasPrefix("[earlier output cut]\n"), "old output is cut: \(p.text.utf8.count) bytes")
            t.check(p.text.hasSuffix("line number 29999 with a few more characters\n"), "the newest output is kept")
            p.set("")
            t.check(p.text == "" && p.log.lines == [""])
        }
    }

    t.test("app.log.andLabelDrawTheirText") {
        onMain {
            func inked(_ v: NSView, background: NSColor?) -> Int {
                v.layoutSubtreeIfNeeded()
                guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return -1 }
                v.cacheDisplay(in: v.bounds, to: rep)
                var n = 0
                let bg = background?.usingColorSpace(.deviceRGB)
                for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    if let b = bg { if abs(c.redComponent - b.redComponent) + abs(c.greenComponent - b.greenComponent) + abs(c.blueComponent - b.blueComponent) > 0.3 { n += 1 } }
                    else if c.alphaComponent > 0.3 { n += 1 }
                } }
                return n
            }
            let pane = OutputPane(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
            pane.layoutSubtreeIfNeeded()
            let empty = inked(pane, background: .textBackgroundColor)
            pane.set("Hello\nWorld")
            t.check(inked(pane, background: .textBackgroundColor) > empty + 30, "the log shows its text")
            let label = TextLabel("Finished in 3 ms")
            label.frame = NSRect(x: 0, y: 0, width: 200, height: 20)
            t.check(inked(label, background: nil) > 30, "the label shows its text")
            let narrow = TextLabel(String(repeating: "wide ", count: 40))
            narrow.frame = NSRect(x: 0, y: 0, width: 80, height: 20)
            t.check(inked(narrow, background: nil) > 30, "a long label is cut, not dropped")
            t.check(label.intrinsicContentSize.width > 40 && label.intrinsicContentSize.height > 8)
        }
    }

    t.test("app.menu.isComplete") {
        let (menu, titles, issues): (NSMenu, [String], [String]) = onMain {
            let d = ForgeAppDelegate(files: [])
            let m = d.buildMenu()
            var problems: [String] = []
            var keys = Set<String>()
            let responders: [AnyClass] = [EditorView.self, EditorWindowController.self, ForgeAppDelegate.self, NSApplication.self, NSWindow.self, NSResponder.self]
            func visit(_ menu: NSMenu) {
                for item in menu.items where !item.isSeparatorItem {
                    if let sub = item.submenu { visit(sub); continue }
                    guard let a = item.action else { problems.append("\(item.title) has no action"); continue }
                    if item.target == nil, !responders.contains(where: { $0.instancesRespond(to: a) }) { problems.append("\(item.title): nobody answers \(a)") }
                    if item.target != nil, !(item.target!.responds(to: a)) { problems.append("\(item.title): its target does not answer \(a)") }
                    if !item.keyEquivalent.isEmpty {
                        let k = "\(item.keyEquivalentModifierMask.rawValue)-\(item.keyEquivalent)"
                        if !keys.insert(k).inserted { problems.append("\(item.title): key \(k) is used twice") }
                    }
                }
            }
            visit(m)
            return (m, m.items.map { $0.title }, problems)
        }
        t.check(titles == ["Forge", "File", "Edit", "Run", "View", "Window"], "\(titles)")
        t.check(issues.isEmpty, issues.joined(separator: "; "))
        let run = menu.item(withTitle: "Run")?.submenu
        t.check(run?.items.contains { $0.title == "Step Over" && !$0.keyEquivalent.isEmpty } == true)
        let examples = menu.item(withTitle: "File")?.submenu?.item(withTitle: "Examples")?.submenu
        t.check(examples?.items.count == forgeSamples.count)
    }
}
