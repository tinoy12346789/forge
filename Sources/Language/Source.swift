import Foundation

/// Byte offsets into the UTF-8 source text.
struct SourceRange: Equatable {
    var start: Int
    var end: Int
    static let none = SourceRange(start: 0, end: 0)
    func union(_ o: SourceRange) -> SourceRange {
        SourceRange(start: min(start, o.start), end: max(end, o.end))
    }
}

struct Diagnostic {
    var range: SourceRange
    var message: String
    var hint: String? = nil
}

final class SourceFile {
    let text: String
    let bytes: [UInt8]
    private(set) var lineStarts: [Int] = [0]

    init(_ text: String) {
        self.text = text
        self.bytes = Array(text.utf8)
        for (i, b) in bytes.enumerated() where b == 10 { lineStarts.append(i + 1) }
    }

    /// 1-based line and column (column counted in bytes).
    func lineCol(_ offset: Int) -> (line: Int, col: Int) {
        var lo = 0, hi = lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lineStarts[mid] <= offset { lo = mid } else { hi = mid - 1 }
        }
        return (lo + 1, offset - lineStarts[lo] + 1)
    }

    func describe(_ d: Diagnostic) -> String {
        let lc = lineCol(d.range.start)
        return "\(lc.line):\(lc.col): \(d.message)"
    }
}
