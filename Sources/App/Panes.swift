import AppKit

// The panes beside the editor: program output, the debugger's call stack and variables, and the shader preview.

// MARK: output

final class OutputPane: NSScrollView {
    let log = LogView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        drawsBackground = true
        backgroundColor = .textBackgroundColor
        documentView = log
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var text: String { log.text }
    func set(_ s: String) { log.set(s) }
    func append(_ s: String) { if !s.isEmpty { log.append(s) } }
}

// MARK: debugger variables

final class DebugNode {
    var title: String
    var detail: String
    var children: [DebugNode]
    var line: Int?                  // set on call stack frames: the line they are on (counted from 1)
    init(_ title: String, _ detail: String = "", children: [DebugNode] = [], line: Int? = nil) {
        self.title = title; self.detail = detail; self.children = children; self.line = line
    }
}

/// Builds the tree the debug panel shows from what the program told us when it stopped.
func debugTree(_ p: DebugPause) -> [DebugNode] {
    func children(of v: StateValue) -> [DebugNode] {
        switch v {
        case .structure(_, let fs): return fs.map { DebugNode($0.name, summary($0.value), children: children(of: $0.value)) }
        case .array(let xs): return xs.prefix(100).enumerated().map { DebugNode("[\($0.offset)]", summary($0.element), children: children(of: $0.element)) }
        case .tuple(let xs): return xs.enumerated().map { DebugNode(".\($0.offset)", summary($0.element), children: children(of: $0.element)) }
        case .enumCase(_, _, let ps): return ps.enumerated().map { DebugNode(".\($0.offset)", summary($0.element), children: children(of: $0.element)) }
        default: return []
        }
    }
    func summary(_ v: StateValue) -> String {
        switch v {
        case .structure(let n, _): return n
        case .array(let xs): return "\(xs.count) items"
        default: return v.text
        }
    }
    func node(_ d: DebugVariable) -> DebugNode {
        let kids = children(of: d.value)
        let detail: String
        switch d.value {
        case .structure, .array: detail = "\(d.type)" + (d.truncated ? " (cut short)" : "")
        default: detail = d.text
        }
        return DebugNode(d.name, detail, children: kids)
    }
    var out: [DebugNode] = []
    let stack = p.frames.map { f in DebugNode(f.function, "line \(f.line)", children: f.variables.map(node), line: f.line) }
    out.append(DebugNode("Call stack", "", children: stack))
    if !p.globals.isEmpty { out.append(DebugNode("Globals", "", children: p.globals.map(node))) }
    return out
}

final class DebugPanel: NSScrollView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    let outline = NSOutlineView()
    var roots: [DebugNode] = []
    var onSelectFrame: ((Int, Int) -> Void)?       // frame index, line

    override init(frame: NSRect) {
        super.init(frame: frame)
        let name = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        name.title = "Name"; name.width = 160
        let value = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("value"))
        value.title = "Value"; value.width = 220
        outline.addTableColumn(name)
        outline.addTableColumn(value)
        outline.outlineTableColumn = name
        outline.dataSource = self
        outline.delegate = self
        outline.rowHeight = 20
        outline.usesAlternatingRowBackgroundColors = true
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        documentView = outline
        hasVerticalScroller = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ p: DebugPause?) {
        roots = p.map(debugTree) ?? []
        outline.reloadData()
        if let stack = roots.first { outline.expandItem(stack); if let top = stack.children.first { outline.expandItem(top) } }
        if roots.count > 1 { outline.expandItem(roots[1]) }
    }

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? DebugNode)?.children.count ?? roots.count }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { (item as? DebugNode)?.children[index] ?? roots[index] }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { !((item as? DebugNode)?.children.isEmpty ?? true) }

    func outlineView(_ o: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? DebugNode, let id = column?.identifier else { return nil }
        let cell = NSView()
        let field = TextLabel(id.rawValue == "name" ? n.title : n.detail)
        field.font = id.rawValue == "name" ? .systemFont(ofSize: 12, weight: n.children.isEmpty || n.line != nil ? .regular : .medium)
                                            : .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func outlineViewSelectionDidChange(_ n: Notification) {
        guard let node = outline.item(atRow: outline.selectedRow) as? DebugNode, let line = node.line,
              let stack = roots.first, let idx = stack.children.firstIndex(where: { $0 === node }) else { return }
        onSelectFrame?(idx, line)
    }
}

// MARK: shader preview

final class PreviewView: NSView {
    private(set) var lastSize = (width: 0, height: 0)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
        layer?.magnificationFilter = .linear
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ img: ShaderImage) {
        lastSize = (img.width, img.height)
        var bytes = [UInt8](repeating: 255, count: img.width * img.height * 4)
        for i in 0..<(img.width * img.height) {
            let a = img.pixels[i * 4 + 3]
            let alpha = a.isNaN ? 1 : min(max(a, 0), 1)
            for k in 0..<3 {
                let v = img.pixels[i * 4 + k]
                bytes[i * 4 + k] = UInt8((v.isNaN ? 0 : min(max(v, 0), 1)) * alpha * 255 + 0.5)
            }
        }
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(width: img.width, height: img.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: img.width * 4,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return }
        layer?.contents = cg
    }

    func clear() { layer?.contents = nil; lastSize = (0, 0) }
}
