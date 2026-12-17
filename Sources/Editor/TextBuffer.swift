import Foundation

// Editor text storage: a piece table over two append-only byte buffers (the original text and everything
// typed since), with the pieces kept in a treap. Every node carries the byte length and the newline count of
// its subtree, so offset <-> line conversion, insert and delete are all O(log n). Each buffer keeps a sorted
// list of its newline positions, which lets a piece find its k-th newline by binary search.
//
// All offsets are UTF-8 byte offsets. Splitting inside a multi-byte character is the caller's business
// (the document layer snaps to scalar boundaries).

private struct ByteBuffer {
    var bytes: [UInt8] = []
    var newlines: [Int] = []

    init() {}
    init(_ b: [UInt8]) {
        bytes = b
        for (i, c) in b.enumerated() where c == 10 { newlines.append(i) }
    }
    mutating func append(_ b: [UInt8]) {
        let base = bytes.count
        bytes.append(contentsOf: b)
        for (i, c) in b.enumerated() where c == 10 { newlines.append(base + i) }
    }
    /// Index of the first newline at or after `pos`.
    func firstNewline(atOrAfter pos: Int) -> Int {
        var lo = 0, hi = newlines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if newlines[mid] < pos { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
    func newlineCount(from start: Int, length: Int) -> Int {
        firstNewline(atOrAfter: start + length) - firstNewline(atOrAfter: start)
    }
}

private final class Node {
    var buf: Int          // 0 original, 1 added
    var start: Int
    var len: Int
    var nls: Int          // newlines inside this piece
    var prio: UInt32
    var left: Node?
    var right: Node?
    var size: Int         // bytes in the subtree
    var lines: Int        // newlines in the subtree
    var count: Int = 1    // nodes in the subtree

    init(buf: Int, start: Int, len: Int, nls: Int, prio: UInt32) {
        self.buf = buf; self.start = start; self.len = len; self.nls = nls; self.prio = prio
        size = len; lines = nls
    }
    func update() {
        size = len + (left?.size ?? 0) + (right?.size ?? 0)
        lines = nls + (left?.lines ?? 0) + (right?.lines ?? 0)
        count = 1 + (left?.count ?? 0) + (right?.count ?? 0)
    }
}

final class TextBuffer {
    private var buffers = [ByteBuffer(), ByteBuffer()]
    private var root: Node?
    private var rng: UInt32 = 0x9E37_79B9

    init(_ text: String = "") { reset(Array(text.utf8)) }
    init(bytes: [UInt8]) { reset(bytes) }

    private func reset(_ b: [UInt8]) {
        buffers = [ByteBuffer(b), ByteBuffer()]
        root = nil
        if !b.isEmpty {
            root = Node(buf: 0, start: 0, len: b.count, nls: buffers[0].newlines.count, prio: nextPrio())
        }
    }

    private func nextPrio() -> UInt32 {
        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5
        return rng
    }

    // MARK: size and pieces

    var length: Int { root?.size ?? 0 }
    var lineCount: Int { (root?.lines ?? 0) + 1 }
    /// Number of pieces (a measure of fragmentation).
    var pieceCount: Int { root?.count ?? 0 }

    // MARK: split and merge

    private func newlines(_ buf: Int, _ start: Int, _ len: Int) -> Int {
        buffers[buf].newlineCount(from: start, length: len)
    }

    /// Splits so that the first `k` bytes go to the left tree.
    private func split(_ n: Node?, _ k: Int) -> (Node?, Node?) {
        guard let n = n else { return (nil, nil) }
        let ls = n.left?.size ?? 0
        if k <= ls {
            let (a, b) = split(n.left, k)
            n.left = b
            n.update()
            return (a, n)
        }
        if k >= ls + n.len {
            let (a, b) = split(n.right, k - ls - n.len)
            n.right = a
            n.update()
            return (n, b)
        }
        // inside this piece: cut it in two
        let cut = k - ls
        let rest = Node(buf: n.buf, start: n.start + cut, len: n.len - cut, nls: 0, prio: n.prio)
        rest.nls = newlines(n.buf, rest.start, rest.len)
        rest.right = n.right
        n.right = nil
        n.len = cut
        n.nls = newlines(n.buf, n.start, cut)
        n.update()
        rest.update()
        return (n, rest)
    }

    private func merge(_ a: Node?, _ b: Node?) -> Node? {
        guard let a = a else { return b }
        guard let b = b else { return a }
        if a.prio >= b.prio {
            a.right = merge(a.right, b)
            a.update()
            return a
        }
        b.left = merge(a, b.left)
        b.update()
        return b
    }

    /// Appends to the rightmost piece when it ends exactly at the end of the add buffer.
    private func extendRightmost(_ n: Node, by bytes: Int, newlines nl: Int) {
        if let r = n.right { extendRightmost(r, by: bytes, newlines: nl) } else { n.len += bytes; n.nls += nl }
        n.update()
    }
    private func rightmost(_ n: Node) -> Node { var c = n; while let r = c.right { c = r }; return c }

    // MARK: editing

    func insert(_ bytes: [UInt8], at offset: Int) {
        precondition(offset >= 0 && offset <= length, "insert offset out of range")
        if bytes.isEmpty { return }
        let addStart = buffers[1].bytes.count
        let nlBefore = buffers[1].newlines.count
        buffers[1].append(bytes)
        let nl = buffers[1].newlines.count - nlBefore
        let (l, r) = split(root, offset)
        if let l = l, case let last = rightmost(l), last.buf == 1, last.start + last.len == addStart {
            extendRightmost(l, by: bytes.count, newlines: nl)
            root = merge(l, r)
        } else {
            let n = Node(buf: 1, start: addStart, len: bytes.count, nls: nl, prio: nextPrio())
            root = merge(merge(l, n), r)
        }
    }

    /// Removes the bytes in `range` and returns them.
    @discardableResult
    func delete(_ range: Range<Int>) -> [UInt8] {
        precondition(range.lowerBound >= 0 && range.upperBound <= length, "delete range out of range")
        if range.isEmpty { return [] }
        let removed = bytes(in: range)
        let (a, rest) = split(root, range.lowerBound)
        let (_, c) = split(rest, range.count)
        root = merge(a, c)
        return removed
    }

    /// Replaces `range` with `bytes`; returns the bytes that were removed.
    @discardableResult
    func replace(_ range: Range<Int>, with bytes: [UInt8]) -> [UInt8] {
        let removed = delete(range)
        insert(bytes, at: range.lowerBound)
        return removed
    }

    // MARK: reading

    func bytes(in range: Range<Int>) -> [UInt8] {
        precondition(range.lowerBound >= 0 && range.upperBound <= length, "read range out of range")
        var out: [UInt8] = []
        out.reserveCapacity(range.count)
        func walk(_ n: Node?, _ base: Int) {
            guard let n = n, base < range.upperBound, base + n.size > range.lowerBound else { return }
            let ls = n.left?.size ?? 0
            walk(n.left, base)
            let ps = base + ls
            let lo = max(range.lowerBound, ps), hi = min(range.upperBound, ps + n.len)
            if lo < hi {
                let b = buffers[n.buf].bytes
                out.append(contentsOf: b[(n.start + lo - ps)..<(n.start + hi - ps)])
            }
            walk(n.right, ps + n.len)
        }
        walk(root, 0)
        return out
    }

    func byte(at offset: Int) -> UInt8 {
        precondition(offset >= 0 && offset < length, "byte offset out of range")
        var n = root, k = offset
        while let c = n {
            let ls = c.left?.size ?? 0
            if k < ls { n = c.left }
            else if k < ls + c.len { return buffers[c.buf].bytes[c.start + k - ls] }
            else { k -= ls + c.len; n = c.right }
        }
        preconditionFailure("unreachable")
    }

    func string(in range: Range<Int>? = nil) -> String {
        String(decoding: bytes(in: range ?? 0..<length), as: UTF8.self)
    }

    // MARK: lines (0-based)

    /// Offset of the first byte of `line`. A line past the end clamps to the end of the text.
    func lineStart(_ line: Int) -> Int {
        if line <= 0 { return 0 }
        if line >= lineCount { return length }
        var n = root, k = line, base = 0
        while let c = n {
            let ll = c.left?.lines ?? 0
            if k <= ll { n = c.left; continue }
            k -= ll
            base += c.left?.size ?? 0
            if k <= c.nls {
                let buf = buffers[c.buf]
                let idx = buf.firstNewline(atOrAfter: c.start) + k - 1
                return base + (buf.newlines[idx] - c.start) + 1
            }
            k -= c.nls
            base += c.len
            n = c.right
        }
        return length
    }

    /// Offset just past the last character of `line`, before its newline.
    func lineEnd(_ line: Int) -> Int {
        line + 1 >= lineCount ? length : lineStart(line + 1) - 1
    }

    /// The line containing `offset` (an offset at a newline belongs to the line that newline ends).
    func line(of offset: Int) -> Int {
        precondition(offset >= 0 && offset <= length, "offset out of range")
        var n = root, k = offset, count = 0
        while let c = n {
            let ls = c.left?.size ?? 0
            if k < ls { n = c.left; continue }
            count += c.left?.lines ?? 0
            k -= ls
            if k <= c.len { return count + newlines(c.buf, c.start, k) }
            count += c.nls
            k -= c.len
            n = c.right
        }
        return count
    }

    func lineText(_ line: Int) -> String {
        string(in: lineStart(line)..<lineEnd(line))
    }
    func lineBytes(_ line: Int) -> [UInt8] {
        bytes(in: lineStart(line)..<lineEnd(line))
    }

    func position(of offset: Int) -> (line: Int, column: Int) {
        let l = line(of: offset)
        return (l, offset - lineStart(l))
    }
    func offset(line: Int, column: Int) -> Int {
        let l = min(max(0, line), lineCount - 1)
        return min(lineStart(l) + max(0, column), lineEnd(l))
    }
}
