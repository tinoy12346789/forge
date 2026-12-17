import AppKit

/// The list of suggestions under the caret. It only draws and tracks which row is chosen; accepting is up to
/// the editor view.
final class CompletionPopup: NSView {
    static let maxRows = 8

    var items: [CompletionItem] = [] { didSet { needsDisplay = true } }
    var selected = 0 { didSet { needsDisplay = true } }
    var theme = EditorTheme.dark
    var font: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular)
    var onAccept: (() -> Void)?
    private var firstRow = 0

    override var isFlipped: Bool { true }

    func preferredSize(charWidth: CGFloat, lineHeight: CGFloat) -> NSSize {
        var widest = 12
        for i in items { widest = max(widest, i.label.count + (i.detail.isEmpty ? 0 : i.detail.count + 3) + 4) }
        return NSSize(width: min(CGFloat(widest) * charWidth + 28, 520), height: CGFloat(min(items.count, Self.maxRows)) * lineHeight + 6)
    }

    func move(by d: Int) {
        guard !items.isEmpty else { return }
        selected = (selected + d + items.count) % items.count
        if selected < firstRow { firstRow = selected }
        if selected >= firstRow + Self.maxRows { firstRow = selected - Self.maxRows + 1 }
        needsDisplay = true
    }

    private var rowHeight: CGFloat { max(14, (bounds.height - 6) / CGFloat(max(1, min(items.count, Self.maxRows)))) }

    override func draw(_ dirty: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
        theme.popupBackground.setFill()
        path.fill()
        theme.gutterText.withAlphaComponent(0.5).setStroke()
        path.stroke()
        let rh = rowHeight
        let rows = min(items.count, Self.maxRows)
        for r in 0..<rows {
            let idx = firstRow + r
            guard idx < items.count else { break }
            let y = 3 + CGFloat(r) * rh
            if idx == selected {
                theme.popupSelection.setFill()
                NSBezierPath(roundedRect: NSRect(x: 3, y: y, width: bounds.width - 6, height: rh), xRadius: 3, yRadius: 3).fill()
            }
            let it = items[idx]
            let label = NSAttributedString(string: it.label, attributes: [.font: font, .foregroundColor: color(for: it.kind)])
            label.draw(at: NSPoint(x: 10, y: y + (rh - label.size().height) / 2))
            if !it.detail.isEmpty {
                let d = NSAttributedString(string: it.detail, attributes: [.font: NSFont.systemFont(ofSize: max(10, font.pointSize - 2)), .foregroundColor: theme.gutterText])
                let size = d.size()
                d.draw(at: NSPoint(x: bounds.width - 10 - size.width, y: y + (rh - size.height) / 2))
            }
        }
    }

    private func color(for k: CompletionKind) -> NSColor {
        switch k {
        case .keyword: return theme.color(for: .keyword)
        case .type: return theme.color(for: .type)
        case .function, .builtin: return theme.color(for: .function)
        case .enumCase, .field: return theme.color(for: .builtin)
        default: return theme.text
        }
    }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let row = Int((p.y - 3) / rowHeight)
        let idx = firstRow + row
        if idx >= 0 && idx < items.count { selected = idx; onAccept?() }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.scrollingDeltaY > 0 { move(by: -1) } else if event.scrollingDeltaY < 0 { move(by: 1) }
    }
}
