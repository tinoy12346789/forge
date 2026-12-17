import Foundation
import CoreGraphics

// Where text goes on screen. Pure arithmetic, no AppKit, so it can be tested without a window.
//
// The editor uses one monospaced font, so a character's place depends only on its column. Columns count
// characters, with a tab moving to the next tab stop. The document works in bytes; the conversions between
// a byte offset in a line and a screen column live here too.

struct EditorMetrics {
    var charWidth: CGFloat = 8
    var lineHeight: CGFloat = 17
    var gutterWidth: CGFloat = 56
    var textInset: CGFloat = 8
    var topInset: CGFloat = 4
    var tabWidth = 4

    /// Left edge of the text area.
    var textOriginX: CGFloat { gutterWidth + textInset }

    func x(forColumn c: Int) -> CGFloat { textOriginX + CGFloat(c) * charWidth }
    func y(forLine l: Int) -> CGFloat { topInset + CGFloat(l) * lineHeight }

    func line(atY y: CGFloat, lineCount: Int) -> Int {
        let l = Int(floor((y - topInset) / lineHeight))
        return min(max(l, 0), max(lineCount - 1, 0))
    }

    /// The column whose left edge is nearest to `x` (clicking in the right half of a character puts the caret after it).
    func column(atX x: CGFloat) -> Int {
        max(0, Int(((x - textOriginX) / charWidth).rounded()))
    }

    func contentSize(lineCount: Int, longestColumns: Int) -> CGSize {
        CGSize(width: textOriginX + CGFloat(longestColumns + 6) * charWidth,
               height: topInset * 2 + CGFloat(lineCount) * lineHeight)
    }

    /// The screen column of the character at byte `byteOffset` of a line (tabs expanded).
    func visualColumn(of line: [UInt8], byteOffset: Int) -> Int {
        var col = 0, i = 0
        let end = min(byteOffset, line.count)
        while i < end {
            if line[i] == 9 { col += tabWidth - col % tabWidth }
            else if (line[i] & 0xC0) != 0x80 { col += 1 }
            i += 1
        }
        return col
    }

    /// The byte offset in a line whose character starts at (or, inside a tab, nearest to) screen column `column`.
    func byteOffset(of line: [UInt8], visualColumn column: Int) -> Int {
        var col = 0, i = 0
        while i < line.count {
            var next = i + 1
            while next < line.count && (line[next] & 0xC0) == 0x80 { next += 1 }
            let width = line[i] == 9 ? tabWidth - col % tabWidth : 1
            // Past the middle of a wide character the caret goes after it.
            if col + width > column && !(width > 1 && column - col >= (width + 1) / 2) { return i }
            col += width
            i = next
        }
        return line.count
    }

    /// Columns to show for a whole line (its width on screen).
    func width(of line: [UInt8]) -> Int { visualColumn(of: line, byteOffset: line.count) }
}

/// Which lines are on screen for a visible rectangle, with a line of slack either side.
func visibleLines(metrics: EditorMetrics, minY: CGFloat, maxY: CGFloat, lineCount: Int) -> Range<Int> {
    guard lineCount > 0 else { return 0..<0 }
    let first = max(0, Int(floor((minY - metrics.topInset) / metrics.lineHeight)) - 1)
    let last = min(lineCount, Int(ceil((maxY - metrics.topInset) / metrics.lineHeight)) + 1)
    return first..<max(first, last)
}
