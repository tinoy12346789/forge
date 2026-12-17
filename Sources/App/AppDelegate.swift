import AppKit

/// The path of this program, which is also what runs the worker processes (it is started again with `--worker`).
func forgeExecutablePath() -> String { Bundle.main.executablePath ?? CommandLine.arguments[0] }

/// `FORGE_TRACE=1` prints the steps of starting up, to find out where a launch stops.
private func trace(_ s: String) {
    if ProcessInfo.processInfo.environment["FORGE_TRACE"] != nil { fputs("[forge] \(s)\n", stderr) }
}

final class ForgeAppDelegate: NSObject, NSApplicationDelegate {
    private var controllers: [EditorWindowController] = []
    private let initialFiles: [String]

    init(files: [String]) { initialFiles = files }

    func applicationDidFinishLaunching(_ n: Notification) {
        trace("launching")
        NSApp.mainMenu = buildMenu()
        trace("menu built")
        if initialFiles.isEmpty {
            openWindow(text: forgeSamples[0].source, url: nil)
        } else {
            for f in initialFiles { openFile(URL(fileURLWithPath: f)) }
        }
        trace("windows open")
        NSApp.activate(ignoringOtherApps: true)
        trace("activated")
        if let s = ProcessInfo.processInfo.environment["FORGE_SMOKE"], let seconds = Double(s) { smokeTest(after: seconds) }
    }

    /// `FORGE_SMOKE=<seconds> Forge` opens the app as usual, runs the program in the first window, prints what the
    /// window shows, and quits. It lets a build be checked for launching without anybody clicking.
    private func smokeTest(after seconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.controllers.first?.runProgram(nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if let c = self?.controllers.first {
                let visible = c.window?.isVisible ?? false
                print("Forge launched: windows=\(self?.controllers.count ?? 0) visible=\(visible) title=\(c.window?.title ?? "") " +
                      "lines=\(c.doc.buffer.lineCount) status=\"\(c.statusLabel.stringValue)\" output=\"\(c.output.text.replacingOccurrences(of: "\n", with: "|"))\"")
            } else {
                print("Forge launched: no window")
            }
            fflush(stdout)
            for c in self?.controllers ?? [] { c.doc.markSaved() }
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        for c in controllers where !c.confirmClose() { return .terminateCancel }
        return .terminateNow
    }

    func applicationWillTerminate(_ n: Notification) {
        for c in controllers { c.session.stopAndWait() }
    }

    func application(_ app: NSApplication, openFile filename: String) -> Bool {
        openFile(URL(fileURLWithPath: filename))
        return true
    }

    // MARK: windows

    @discardableResult
    func openWindow(text: String, url: URL?) -> EditorWindowController {
        trace("creating window")
        let c = EditorWindowController(text: text, url: url, executable: forgeExecutablePath())
        trace("window created")
        c.onClose = { [weak self] closed in self?.controllers.removeAll { $0 === closed } }
        controllers.append(c)
        c.showWindow(nil)
        trace("window shown")
        return c
    }

    func openFile(_ url: URL) {
        if let existing = controllers.first(where: { $0.fileURL == url }) { existing.showWindow(nil); return }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            openWindow(text: text, url: url)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc func newDocument(_ sender: Any?) { openWindow(text: newDocumentText, url: nil) }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { for u in panel.urls { openFile(u) } }
    }

    @objc func openSample(_ sender: NSMenuItem) {
        guard sender.tag >= 0 && sender.tag < forgeSamples.count else { return }
        openWindow(text: forgeSamples[sender.tag].source, url: nil)
    }

    @objc func showAbout(_ sender: Any?) {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Forge",
            .credits: NSAttributedString(string: "A small language with a fast compiler, live editing, a debugger and GPU shaders."),
        ])
    }

    // MARK: menu

    private func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = [.command], target: AnyObject? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = key.isEmpty ? [] : mods
        i.target = target
        return i
    }

    private func fkey(_ n: Int) -> String { String(UnicodeScalar(UInt32(NSF1FunctionKey + n - 1))!) }

    func buildMenu() -> NSMenu {
        let bar = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let m = NSMenu(title: title)
            for i in items { m.addItem(i) }
            top.submenu = m
            bar.addItem(top)
        }
        let sep = { NSMenuItem.separator() }

        add("Forge", [
            item("About Forge", #selector(showAbout(_:)), target: self),
            sep(),
            item("Hide Forge", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            sep(),
            item("Quit Forge", #selector(NSApplication.terminate(_:)), "q"),
        ])

        let samples = NSMenu(title: "Examples")
        for (i, s) in forgeSamples.enumerated() {
            let m = item(s.name, #selector(openSample(_:)), target: self)
            m.tag = i
            samples.addItem(m)
        }
        let examples = NSMenuItem(title: "Examples", action: nil, keyEquivalent: "")
        examples.submenu = samples
        add("File", [
            item("New", #selector(newDocument(_:)), "n", target: self),
            item("Open…", #selector(openDocument(_:)), "o", target: self),
            examples,
            sep(),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
            item("Save", #selector(EditorWindowController.saveDocument(_:)), "s"),
            item("Save As…", #selector(EditorWindowController.saveDocumentAs(_:)), "s", [.command, .shift]),
        ])

        add("Edit", [
            item("Undo", #selector(EditorView.undo(_:)), "z"),
            item("Redo", #selector(EditorView.redo(_:)), "z", [.command, .shift]),
            sep(),
            item("Cut", #selector(EditorView.cut(_:)), "x"),
            item("Copy", #selector(EditorView.copy(_:)), "c"),
            item("Paste", #selector(EditorView.paste(_:)), "v"),
            item("Select All", #selector(NSResponder.selectAll(_:)), "a"),
            sep(),
            item("Toggle Comment", #selector(EditorView.toggleComment(_:)), "/"),
            item("Indent", #selector(EditorView.indentSelection(_:)), "]"),
            item("Outdent", #selector(EditorView.outdentSelection(_:)), "["),
            item("Duplicate Line", #selector(EditorView.duplicateLine(_:)), "d", [.command, .shift]),
            item("Delete Line", #selector(EditorView.deleteLine(_:)), "k", [.control, .shift]),
            item("Move Line Up", #selector(EditorView.moveLineUp(_:)), String(UnicodeScalar(UInt32(NSUpArrowFunctionKey))!), [.option]),
            item("Move Line Down", #selector(EditorView.moveLineDown(_:)), String(UnicodeScalar(UInt32(NSDownArrowFunctionKey))!), [.option]),
            sep(),
            item("Select Next Occurrence", #selector(EditorView.selectNextOccurrence(_:)), "d"),
            item("Add Cursor Above", #selector(EditorView.addCursorAbove(_:)), String(UnicodeScalar(UInt32(NSUpArrowFunctionKey))!), [.command, .option]),
            item("Add Cursor Below", #selector(EditorView.addCursorBelow(_:)), String(UnicodeScalar(UInt32(NSDownArrowFunctionKey))!), [.command, .option]),
            sep(),
            item("Show Completions", #selector(EditorView.showCompletions(_:)), " ", [.control]),
            item("Next Problem", #selector(EditorView.nextProblem(_:)), fkey(8), []),
        ])

        add("Run", [
            item("Run", #selector(EditorWindowController.runProgram(_:)), "r"),
            item("Debug", #selector(EditorWindowController.debugProgram(_:)), "r", [.command, .shift]),
            item("Stop", #selector(EditorWindowController.stopProgram(_:)), ".", [.command]),
            sep(),
            item("Continue", #selector(EditorWindowController.continueProgram(_:)), fkey(5), []),
            item("Step Over", #selector(EditorWindowController.stepOver(_:)), fkey(6), []),
            item("Step In", #selector(EditorWindowController.stepIn(_:)), fkey(7), []),
            item("Step Out", #selector(EditorWindowController.stepOut(_:)), fkey(7), [.shift]),
            sep(),
            item("Toggle Breakpoint", #selector(EditorView.toggleBreakpointAtCaret(_:)), "b"),
        ])

        add("View", [
            item("Bigger Text", #selector(EditorView.biggerText(_:)), "+"),
            item("Smaller Text", #selector(EditorView.smallerText(_:)), "-"),
            item("Normal Text Size", #selector(EditorView.normalText(_:)), "0"),
            sep(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])

        add("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
        ])
        NSApp.windowsMenu = bar.items.last?.submenu
        return bar
    }
}

private var appDelegateHolder: ForgeAppDelegate?

/// Starts the app and never returns.
func runApp(files: [String]) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let d = ForgeAppDelegate(files: files)
    appDelegateHolder = d
    app.delegate = d
    app.run()
    exit(0)
}
