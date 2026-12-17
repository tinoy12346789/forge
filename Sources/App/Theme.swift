import AppKit

struct EditorTheme {
    var background: NSColor
    var text: NSColor
    var gutterBackground: NSColor
    var gutterText: NSColor
    var gutterTextCurrent: NSColor
    var currentLine: NSColor
    var selection: NSColor
    var caret: NSColor
    var error: NSColor
    var breakpoint: NSColor
    var stoppedLine: NSColor
    var popupBackground: NSColor
    var popupSelection: NSColor
    var kinds: [HLKind: NSColor]

    func color(for k: HLKind) -> NSColor { kinds[k] ?? text }

    private static func rgb(_ r: Int, _ g: Int, _ b: Int, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: a)
    }

    static let dark = EditorTheme(
        background: rgb(30, 31, 36), text: rgb(214, 218, 226),
        gutterBackground: rgb(36, 37, 43), gutterText: rgb(105, 110, 124), gutterTextCurrent: rgb(190, 195, 208),
        currentLine: rgb(255, 255, 255, 0.05), selection: rgb(70, 110, 190, 0.55), caret: rgb(240, 240, 245),
        error: rgb(255, 95, 95), breakpoint: rgb(232, 70, 70), stoppedLine: rgb(240, 200, 60, 0.22),
        popupBackground: rgb(44, 46, 54), popupSelection: rgb(62, 92, 160),
        kinds: [.keyword: rgb(255, 123, 168), .type: rgb(120, 214, 224), .function: rgb(130, 170, 255),
                .builtin: rgb(190, 160, 255), .number: rgb(245, 170, 100), .string: rgb(160, 210, 120),
                .escape: rgb(120, 220, 170), .comment: rgb(112, 120, 138), .punct: rgb(170, 176, 192),
                .error: rgb(255, 95, 95)])

    static let light = EditorTheme(
        background: rgb(252, 252, 250), text: rgb(40, 42, 50),
        gutterBackground: rgb(240, 240, 237), gutterText: rgb(150, 152, 160), gutterTextCurrent: rgb(70, 72, 82),
        currentLine: rgb(0, 0, 0, 0.045), selection: rgb(120, 170, 240, 0.45), caret: rgb(20, 20, 28),
        error: rgb(210, 40, 40), breakpoint: rgb(210, 50, 50), stoppedLine: rgb(250, 210, 60, 0.35),
        popupBackground: rgb(246, 246, 244), popupSelection: rgb(190, 214, 250),
        kinds: [.keyword: rgb(190, 30, 100), .type: rgb(0, 120, 140), .function: rgb(30, 80, 190),
                .builtin: rgb(110, 60, 190), .number: rgb(190, 100, 20), .string: rgb(60, 130, 30),
                .escape: rgb(20, 140, 90), .comment: rgb(130, 136, 150), .punct: rgb(100, 106, 120),
                .error: rgb(210, 40, 40)])

    /// The theme for a view's current appearance.
    static func current(for view: NSView) -> EditorTheme {
        view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
    }
}
