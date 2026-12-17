import AppKit

/// One editor window: the code, the panes beside it, the toolbar and the status bar, plus the running program.
final class EditorWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation {
    let doc: Document
    let editor: EditorView
    let session: SessionController
    var fileURL: URL?

    let editorScroll = NSScrollView()
    let output = OutputPane()
    let debugPanel = DebugPanel()
    let preview = PreviewView()
    let statusLabel = TextLabel()
    let positionLabel = TextLabel()
    let mainSplit = NSSplitView()
    let sideSplit = NSSplitView()
    var onClose: ((EditorWindowController) -> Void)?
    private var liveTimer: Timer?

    init(text: String, url: URL? = nil, executable: String) {
        doc = Document(text)
        editor = EditorView(document: doc)
        session = SessionController(executable: executable)
        fileURL = url
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 720),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        super.init(window: w)
        w.delegate = self
        w.minSize = NSSize(width: 640, height: 400)
        w.isReleasedWhenClosed = false
        buildContent()
        wireSession()
        wireEditor()
        buildToolbar()
        updateTitle()
        w.center()
        showPanes(for: .idle)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: layout

    private func buildContent() {
        guard let w = window else { return }
        editorScroll.documentView = editor
        editorScroll.hasVerticalScroller = true
        editorScroll.hasHorizontalScroller = true
        editorScroll.drawsBackground = false
        editorScroll.autohidesScrollers = true

        sideSplit.isVertical = false
        sideSplit.dividerStyle = .thin
        sideSplit.addArrangedSubview(preview)
        sideSplit.addArrangedSubview(debugPanel)
        sideSplit.addArrangedSubview(output)

        mainSplit.isVertical = true
        mainSplit.dividerStyle = .thin
        mainSplit.addArrangedSubview(editorScroll)
        mainSplit.addArrangedSubview(sideSplit)
        mainSplit.setHoldingPriority(.defaultLow + 1, forSubviewAt: 0)

        let bar = NSView()
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        for l in [statusLabel, positionLabel] {
            l.font = .systemFont(ofSize: 11)
            l.textColor = .secondaryLabelColor
            l.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(l)
        }
        positionLabel.alignment = .right
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let content = NSView()
        for v in [mainSplit, bar] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        NSLayoutConstraint.activate([
            mainSplit.topAnchor.constraint(equalTo: content.topAnchor),
            mainSplit.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            mainSplit.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            mainSplit.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: 22),
            statusLabel.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            statusLabel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: positionLabel.leadingAnchor, constant: -10),
            positionLabel.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            positionLabel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            positionLabel.widthAnchor.constraint(equalToConstant: 130),
        ])
        w.contentView = content
        w.setFrameAutosaveName("ForgeEditorWindow")
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.mainSplit.setPosition(max(500, self.mainSplit.bounds.width - 400), ofDividerAt: 0)
            w.makeFirstResponder(self.editor)
        }
    }

    var isShowingPreview: Bool { preview.superview === sideSplit }
    var isShowingVariables: Bool { debugPanel.superview === sideSplit }

    /// Shows the panes that belong to what is happening: the picture for a shader, the call stack and variables
    /// for a stopped program, and always the output. Panes are added and removed, not hidden, because a split
    /// view brings hidden panes back when a divider moves.
    func showPanes(for s: SessionState) {
        var wanted: [NSView] = []
        if s == .shader { wanted.append(preview) }
        if s == .paused || s == .debugging { wanted.append(debugPanel) }
        wanted.append(output)
        let current = sideSplit.arrangedSubviews
        guard current.count != wanted.count || zip(current, wanted).contains(where: { $0 !== $1 }) else { return }
        for v in current where !wanted.contains(where: { $0 === v }) {
            sideSplit.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        for (i, v) in wanted.enumerated() where !current.contains(where: { $0 === v }) { sideSplit.insertArrangedSubview(v, at: i) }
        sideSplit.adjustSubviews()
        let h = sideSplit.bounds.height
        if h > 0 && wanted.count > 1 { sideSplit.setPosition(wanted[0] === preview ? min(300, h * 0.6) : h * 0.55, ofDividerAt: 0) }
    }

    // MARK: wiring

    private func wireSession() {
        session.onState = { [weak self] s in
            self?.showPanes(for: s)
            self?.window?.toolbar?.validateVisibleItems()
            if s != .shader { self?.preview.clear() }
        }
        session.onStatus = { [weak self] s in self?.statusLabel.stringValue = s }
        session.onOutputSet = { [weak self] s in self?.output.set(s) }
        session.onOutputAppend = { [weak self] s in self?.output.append(s) }
        session.onProblems = { [weak self] ps in
            guard let self = self else { return }
            self.editor.extraDiagnostics = ps.compactMap { p in p.range.map { EditorDiagnostic(range: $0, message: p.message, hint: nil) } }
            if let first = ps.first?.range { self.editor.reveal(line: self.doc.buffer.line(of: min(first.lowerBound, self.doc.length))) }
        }
        session.onPause = { [weak self] p in
            guard let self = self else { return }
            self.editor.stoppedLine = p?.line
            self.debugPanel.show(p)
        }
        session.onShaderFrame = { [weak self] img, _ in self?.preview.show(img) }
        debugPanel.onSelectFrame = { [weak self] _, line in self?.editor.stoppedLine = line }
    }

    private func wireEditor() {
        editor.onEdited = { [weak self] in
            guard let self = self else { return }
            self.updateTitle()
            self.updatePosition()
            self.liveTimer?.invalidate()
            self.liveTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
                guard let self = self else { return }
                self.session.sourceChanged(self.doc.text)
            }
        }
        editor.onSelectionChanged = { [weak self] in self?.updatePosition() }
        editor.onAnalysis = { [weak self] in self?.updatePosition() }
        updatePosition()
    }

    func updatePosition() {
        updateTitle()      // the document's saved-or-not state is only right once an edit has finished
        guard let h = doc.selections.last?.head else { return }
        let line = doc.buffer.line(of: h)
        var text = "Line \(line + 1), column \(doc.column(of: h) + 1)"
        if doc.selections.count > 1 { text = "\(doc.selections.count) cursors" }
        let n = editor.analyzer.diagnostics.count
        if n > 0 { text += "  ·  \(n) \(n == 1 ? "problem" : "problems")" }
        positionLabel.stringValue = text
    }

    func updateTitle() {
        window?.title = fileURL?.lastPathComponent ?? "Untitled"
        window?.representedURL = fileURL
        window?.isDocumentEdited = doc.isModified
    }

    // MARK: toolbar

    private static let toolbarIDs: [(id: String, label: String, symbol: String, action: Selector)] = [
        ("run", "Run", "play.fill", #selector(runProgram(_:))),
        ("debug", "Debug", "ladybug", #selector(debugProgram(_:))),
        ("stop", "Stop", "stop.fill", #selector(stopProgram(_:))),
        ("continue", "Continue", "forward.end.fill", #selector(continueProgram(_:))),
        ("stepOver", "Step Over", "arrow.turn.down.right", #selector(stepOver(_:))),
        ("stepIn", "Step In", "arrow.down.to.line", #selector(stepIn(_:))),
        ("stepOut", "Step Out", "arrow.up.to.line", #selector(stepOut(_:))),
    ]

    private func buildToolbar() {
        let tb = NSToolbar(identifier: "ForgeToolbar")
        tb.delegate = self
        tb.displayMode = .iconAndLabel
        tb.allowsUserCustomization = false
        window?.toolbar = tb
    }

    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        let ids = Self.toolbarIDs.map { NSToolbarItem.Identifier($0.id) }
        return Array(ids[0..<3]) + [.flexibleSpace] + Array(ids[3...])
    }
    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(t) }

    func toolbar(_ t: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let spec = Self.toolbarIDs.first(where: { $0.id == id.rawValue }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = spec.label
        item.toolTip = spec.label
        item.image = NSImage(systemSymbolName: spec.symbol, accessibilityDescription: spec.label)
        item.target = self
        item.action = spec.action
        return item
    }

    // MARK: running

    @objc func runProgram(_ sender: Any?) {
        editor.analyzeNow()
        session.runAutomatically(source: doc.text)
    }

    @objc func debugProgram(_ sender: Any?) {
        editor.analyzeNow()
        session.debug(source: doc.text, breakpoints: editor.breakpoints, stopOnEntry: editor.breakpoints.isEmpty)
    }

    @objc func stopProgram(_ sender: Any?) {
        session.stop()
        editor.stoppedLine = nil
        statusLabel.stringValue = "Stopped."
    }

    @objc func continueProgram(_ sender: Any?) { session.command(.resume, breakpoints: editor.breakpoints) }
    @objc func stepOver(_ sender: Any?) { session.command(.stepOver, breakpoints: editor.breakpoints) }
    @objc func stepIn(_ sender: Any?) { session.command(.stepIn, breakpoints: editor.breakpoints) }
    @objc func stepOut(_ sender: Any?) { session.command(.stepOut, breakpoints: editor.breakpoints) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool { validate(item.action) }
    @objc func validateToolbarItem(_ item: NSToolbarItem) -> Bool { validate(item.action) }

    private func validate(_ a: Selector?) -> Bool {
        let s = session.state
        switch a {
        case #selector(runProgram(_:)), #selector(debugProgram(_:)): return s != .paused && s != .debugging
        case #selector(stopProgram(_:)): return s != .idle
        case #selector(continueProgram(_:)), #selector(stepOver(_:)), #selector(stepIn(_:)), #selector(stepOut(_:)): return s == .paused
        default: return true
        }
    }

    // MARK: files

    /// Saves to the current file, or asks where. Returns false if the user cancelled or saving failed.
    @discardableResult
    @objc func saveDocument(_ sender: Any?) -> Bool {
        if let u = fileURL { return write(to: u) }
        return saveDocumentAs(sender)
    }

    @discardableResult
    @objc func saveDocumentAs(_ sender: Any?) -> Bool {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileURL?.lastPathComponent ?? "program.forge"
        panel.allowedContentTypes = []
        panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK, let u = panel.url else { return false }
        return write(to: u)
    }

    private func write(to url: URL) -> Bool {
        do {
            try doc.text.write(to: url, atomically: true, encoding: .utf8)
            fileURL = url
            doc.markSaved()
            updateTitle()
            statusLabel.stringValue = "Saved."
            return true
        } catch {
            let a = NSAlert(error: error)
            a.beginSheetModal(for: window!, completionHandler: nil)
            return false
        }
    }

    /// Asks what to do with unsaved changes. True means it is fine to close.
    func confirmClose() -> Bool {
        guard doc.isModified else { return true }
        let a = NSAlert()
        a.messageText = "Do you want to save the changes to \(fileURL?.lastPathComponent ?? "Untitled")?"
        a.informativeText = "Your changes will be lost if you don't save them."
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        a.addButton(withTitle: "Don't Save")
        switch a.runModal() {
        case .alertFirstButtonReturn: return saveDocument(nil)
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { confirmClose() }

    func windowWillClose(_ n: Notification) {
        liveTimer?.invalidate()
        session.stopAndWait()
        onClose?(self)
    }
}
