import Foundation

enum HLKind: UInt8 {
    case text, keyword, type, function, builtin, number, string, escape, comment, punct, error
}

/// A coloured run inside one line. Offsets are bytes from the start of the line.
struct HLSpan: Equatable {
    var start: Int
    var end: Int
    var kind: HLKind
}

let forgeBuiltins: Set<String> = ["print", "sqrt", "sin", "cos", "floor", "fract", "abs", "min", "max", "mix", "clamp"]

/// Line scanner. The only thing that carries from one line to the next is how deeply a block comment is
/// nested, so that number is the whole per-line state.
enum HLScanner {
    private static let keywordBytes: Set<[UInt8]> = Set(forgeKeywords.map { Array($0.utf8) })
    private static let builtinBytes: Set<[UInt8]> = Set(forgeBuiltins.map { Array($0.utf8) })

    @inline(__always) static func isDigit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
    @inline(__always) static func isIdentStart(_ c: UInt8) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 }
    @inline(__always) static func isIdentPart(_ c: UInt8) -> Bool { isIdentStart(c) || isDigit(c) }
    @inline(__always) static func isHex(_ c: UInt8) -> Bool { isDigit(c) || (c >= 97 && c <= 102) || (c >= 65 && c <= 70) }

    /// Scans `b[lo..<hi]` (one line, no newline) starting inside `depth` levels of block comment. Returns the
    /// depth at the end of the line. Spans are only produced when `spans` is non-nil.
    static func scan(_ b: [UInt8], _ lo: Int, _ hi: Int, depth startDepth: Int, spans: UnsafeMutablePointer<[HLSpan]>?) -> Int {
        var depth = startDepth
        var i = lo
        var afterFn = false
        @inline(__always) func emit(_ s: Int, _ e: Int, _ k: HLKind) {
            if let sp = spans, e > s { sp.pointee.append(HLSpan(start: s - lo, end: e - lo, kind: k)) }
        }
        while i < hi {
            if depth > 0 {
                let s = i
                while i < hi {
                    if b[i] == 47 && i + 1 < hi && b[i + 1] == 42 { depth += 1; i += 2 }
                    else if b[i] == 42 && i + 1 < hi && b[i + 1] == 47 { depth -= 1; i += 2; if depth == 0 { break } }
                    else { i += 1 }
                }
                emit(s, i, .comment)
                continue
            }
            let c = b[i]
            if c == 32 || c == 9 || c == 13 { i += 1; continue }
            if c == 47 && i + 1 < hi && b[i + 1] == 47 { emit(i, hi, .comment); i = hi; continue }
            if c == 47 && i + 1 < hi && b[i + 1] == 42 {
                let s = i
                depth = 1
                i += 2
                while i < hi && depth > 0 {
                    if b[i] == 47 && i + 1 < hi && b[i + 1] == 42 { depth += 1; i += 2 }
                    else if b[i] == 42 && i + 1 < hi && b[i + 1] == 47 { depth -= 1; i += 2 }
                    else { i += 1 }
                }
                emit(s, i, .comment)
                continue
            }
            if isDigit(c) {
                let s = i
                var kind = HLKind.number
                if c == 48 && i + 1 < hi && (b[i + 1] == 120 || b[i + 1] == 88) {
                    i += 2
                    while i < hi && (isHex(b[i]) || b[i] == 95) { i += 1 }
                } else {
                    while i < hi && (isDigit(b[i]) || b[i] == 95) { i += 1 }
                    if i + 1 < hi && b[i] == 46 && isDigit(b[i + 1]) {
                        i += 1
                        while i < hi && (isDigit(b[i]) || b[i] == 95) { i += 1 }
                    }
                    if i < hi && (b[i] == 101 || b[i] == 69) {
                        var j = i + 1
                        if j < hi && (b[j] == 43 || b[j] == 45) { j += 1 }
                        if j < hi && isDigit(b[j]) {
                            while j < hi && isDigit(b[j]) { j += 1 }
                            i = j
                        }
                    }
                }
                if i < hi && isIdentStart(b[i]) { while i < hi && isIdentPart(b[i]) { i += 1 }; kind = .error }
                emit(s, i, kind)
                continue
            }
            if c == 34 {
                var s = i
                i += 1
                while i < hi {
                    if b[i] == 34 { i += 1; break }
                    if b[i] == 92 {
                        emit(s, i, .string)
                        let es = i
                        i += 1
                        if i < hi {
                            if b[i] == 117 && i + 1 < hi && b[i + 1] == 123 {
                                i += 2
                                while i < hi && isHex(b[i]) { i += 1 }
                                if i < hi && b[i] == 125 { i += 1 }
                            } else { i += 1 }
                        }
                        emit(es, i, .escape)
                        s = i
                        continue
                    }
                    i += 1
                }
                emit(s, i, .string)
                continue
            }
            if isIdentStart(c) {
                let s = i
                while i < hi && isIdentPart(b[i]) { i += 1 }
                var j = i
                while j < hi && (b[j] == 32 || b[j] == 9) { j += 1 }
                let word = Array(b[s..<i])
                var kind: HLKind
                if keywordBytes.contains(word) { kind = .keyword }
                else if afterFn { kind = .function }
                else if builtinBytes.contains(word) && j < hi && b[j] == 40 { kind = .builtin }
                else if c >= 65 && c <= 90 { kind = .type }
                else if j < hi && b[j] == 40 { kind = .function }
                else { kind = .text }
                afterFn = kind == .keyword && word == [102, 110]
                emit(s, i, kind)
                continue
            }
            afterFn = false
            if c >= 0x80 || c == 64 || c == 35 || c == 36 || c == 126 || c == 92 || c == 96 || c == 63 {
                // anything the language has no use for, taken as a whole character
                let s = i
                i += 1
                while i < hi && (b[i] & 0xC0) == 0x80 { i += 1 }
                emit(s, i, .error)
                continue
            }
            if i + 1 < hi {
                let d = b[i + 1]
                let two: Bool
                switch c {
                case 61: two = d == 61 || d == 62                       // == =>
                case 33, 60, 62: two = d == 61 || (c == 60 && d == 60) || (c == 62 && d == 62)   // != <= >= << >>
                case 38: two = d == 38                                  // &&
                case 124: two = d == 124                                // ||
                case 45: two = d == 62 || d == 61                       // -> -=
                case 46: two = d == 46                                  // ..
                case 43, 42, 47, 37: two = d == 61                      // += *= /= %=
                default: two = false
                }
                if two { emit(i, i + 2, .punct); i += 2; continue }
            }
            emit(i, i + 1, .punct)
            i += 1
        }
        return depth
    }
}

/// Incremental highlighter. It remembers, for every line, the block-comment depth at the line's start.
/// After an edit only the lines up to the point where the recomputed state agrees with the old one are
/// scanned again, and only when somebody asks for a line's colours.
final class Highlighter {
    let doc: Document
    private var states: [Int]
    /// Start states for lines 0...validThrough are correct. Later entries are what they were before the edits.
    private var validThrough = 0
    /// The last line touched by an edit since the states were last fully valid; the old tail can only be
    /// trusted after this line.
    private var dirtyMax: Int
    private var cache: [Int: [HLSpan]] = [:]
    /// Number of lines scanned for state (for tests and timing).
    private(set) var linesScanned = 0

    init(_ doc: Document) {
        self.doc = doc
        states = [Int](repeating: 0, count: doc.buffer.lineCount)
        dirtyMax = doc.buffer.lineCount - 1
        doc.observe { [unowned self] c in self.changed(c) }
    }

    private func changed(_ c: TextChange) {
        cache.removeAll(keepingCapacity: true)
        let at = c.startLine + 1
        if c.removedLines > 0 || c.insertedLines > 0 {
            states.replaceSubrange(at..<(at + c.removedLines), with: [Int](repeating: 0, count: c.insertedLines))
        }
        if dirtyMax > c.startLine { dirtyMax = max(c.startLine, dirtyMax + c.insertedLines - c.removedLines) }
        dirtyMax = max(dirtyMax, c.startLine + c.insertedLines)
        validThrough = min(validThrough, c.startLine)
    }

    /// Block-comment depth at the start of `line`.
    func startState(of line: Int) -> Int {
        if line <= validThrough { return states[line] }
        let buf = doc.buffer
        var l = validThrough
        var depth = states[l]
        while l < line {
            let chunkEnd = min(line, l + 2048)
            let from = buf.lineStart(l)
            let bytes = buf.bytes(in: from..<buf.lineStart(chunkEnd))
            var p = 0
            while l < chunkEnd {
                var e = p
                while bytes[e] != 10 { e += 1 }
                depth = HLScanner.scan(bytes, p, e, depth: depth, spans: nil)
                linesScanned += 1
                p = e + 1
                l += 1
                if l > dirtyMax && states[l] == depth {
                    // everything after this line is as it was before the edits
                    validThrough = states.count - 1
                    dirtyMax = -1
                    return states[line]
                }
                states[l] = depth
                validThrough = l
                if l > dirtyMax { dirtyMax = l }   // everything written so far counts as touched
            }
        }
        if validThrough == states.count - 1 { dirtyMax = -1 }
        return depth
    }

    /// The coloured spans of one line (byte offsets from the line start), in order, without overlaps.
    func spans(forLine line: Int) -> [HLSpan] {
        if let c = cache[line] { return c }
        let depth = startState(of: line)
        let bytes = doc.buffer.lineBytes(line)
        var out: [HLSpan] = []
        _ = HLScanner.scan(bytes, 0, bytes.count, depth: depth, spans: &out)
        if cache.count > 2048 { cache.removeAll(keepingCapacity: true) }
        cache[line] = out
        return out
    }

    /// The kind of the character at a byte position of a line (.text between spans).
    func kind(atLine line: Int, column: Int) -> HLKind {
        for s in spans(forLine: line) where column >= s.start && column < s.end { return s.kind }
        return .text
    }
}
