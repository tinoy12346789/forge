import AppKit

// Small text views drawn by hand, like the editor, so that nothing in Forge's window is a ready-made text component
// (no NSTextView, no NSTextField).

/// One line of text that is cut with "…" when it does not fit. Used for the status bar and the variable panel.
final class TextLabel: NSView {
    var stringValue = "" { didSet { if stringValue != oldValue { invalidateIntrinsicContentSize(); needsDisplay = true } } }
    var font: NSFont = .systemFont(ofSize: 11) { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var textColor: NSColor = .labelColor { didSet { needsDisplay = true } }
    var alignment: NSTextAlignment = .left { didSet { needsDisplay = true } }

    convenience init(_ text: String = "") { self.init(frame: .zero); stringValue = text }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }     // labels never take the mouse

    private var attributes: [NSAttributedString.Key: Any] { [.font: font, .foregroundColor: textColor] }
    private var lineHeight: CGFloat { ceil(font.ascender - font.descender + font.leading) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil((stringValue as NSString).size(withAttributes: [.font: font]).width), height: lineHeight)
    }

    override func draw(_ dirty: NSRect) {
        guard !stringValue.isEmpty else { return }
        let available = bounds.width
        var s = stringValue
        var width = (s as NSString).size(withAttributes: [.font: font]).width
        if width > available {
            // drop characters from the end until the text and the ellipsis fit
            var chars = Array(s)
            while !chars.isEmpty, (String(chars) + "…" as NSString).size(withAttributes: [.font: font]).width > available { chars.removeLast() }
            s = String(chars) + "…"
            width = (s as NSString).size(withAttributes: [.font: font]).width
        }
        var x: CGFloat = 0
        switch alignment {
        case .right: x = max(0, available - width)
        case .center: x = max(0, (available - width) / 2)
        default: break
        }
        (s as NSString).draw(at: NSPoint(x: x, y: (bounds.height - lineHeight) / 2), withAttributes: attributes)
    }
}

/// The program's output: a read-only, scrolling log. It keeps its lines, draws only the ones in view, and follows the
/// end while text arrives. Select All and Copy work on the whole log.
final class LogView: NSView {
    private(set) var lines: [String] = [""]
    private var byteCount = 0
    static let limit = 400_000
    private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private let inset = NSSize(width: 8, height: 6)
    private var longest = 0                       // the longest line, in characters

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    var text: String { lines.joined(separator: "\n") }
    private var lineHeight: CGFloat { ceil(font.ascender - font.descender + font.leading) + 1 }
    private var charWidth: CGFloat { ("M" as NSString).size(withAttributes: [.font: font]).width }

    func set(_ s: String) {
        lines = s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        byteCount = s.utf8.count
        longest = lines.reduce(0) { max($0, $1.count) }
        didChange()
    }

    func append(_ s: String) {
        let parts = s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = parts.first else { return }
        lines[lines.count - 1] += first
        longest = max(longest, lines[lines.count - 1].count)
        for p in parts.dropFirst() { lines.append(p); longest = max(longest, p.count) }
        byteCount += s.utf8.count
        if byteCount > Self.limit {
            // keep the newest half
            var keep = 0, bytes = 0
            for l in lines.reversed() { bytes += l.utf8.count + 1; if bytes > Self.limit / 2 { break }; keep += 1 }
            lines = ["[earlier output cut]"] + lines.suffix(keep)
            byteCount = lines.reduce(0) { $0 + $1.utf8.count + 1 }
            longest = lines.reduce(0) { max($0, $1.count) }
        }
        didChange()
    }

    private func didChange() {
        resize()
        needsDisplay = true
        scrollToEnd()
    }

    private func resize() {
        let area = enclosingScrollView.map { NSScrollView.contentSize(forFrameSize: $0.frame.size, horizontalScrollerClass: nil, verticalScrollerClass: nil, borderType: $0.borderType, controlSize: .regular, scrollerStyle: $0.scrollerStyle) } ?? .zero
        let w = max(area.width, ceil(CGFloat(longest) * charWidth + 2 * inset.width))
        let h = max(area.height, ceil(CGFloat(lines.count) * lineHeight + 2 * inset.height))
        if abs(frame.width - w) > 0.5 || abs(frame.height - h) > 0.5 { setFrameSize(NSSize(width: w, height: h)) }
    }

    func scrollToEnd() {
        guard let sv = enclosingScrollView else { return }
        let y = max(0, frame.height - sv.contentSize.height)
        sv.contentView.scroll(to: NSPoint(x: 0, y: y))
        sv.reflectScrolledClipView(sv.contentView)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
        if let sv = enclosingScrollView {
            sv.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(areaResized), name: NSView.frameDidChangeNotification, object: sv)
            resize()
        }
    }

    @objc private func areaResized(_ n: Notification) { resize() }

    override func draw(_ dirty: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirty.fill()
        let lh = lineHeight
        let first = max(0, Int((dirty.minY - inset.height) / lh))
        let last = min(lines.count - 1, Int((dirty.maxY - inset.height) / lh))
        guard first <= last else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        for i in first...last where !lines[i].isEmpty {
            (lines[i] as NSString).draw(at: NSPoint(x: inset.width, y: inset.height + CGFloat(i) * lh), withAttributes: attributes)
        }
    }

    @objc func copy(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    override func selectAll(_ sender: Any?) { copy(sender) }     // there is no selection; "select all" and copy are one step here
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }
}
