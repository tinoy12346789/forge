import Foundation

// Text helpers and editing commands. Characters are Unicode scalars (UTF-8 sequences); there is no grapheme
// clustering, so a base letter plus a combining mark takes two cursor steps.

enum CharClass { case space, word, punct }

extension Document {
    func byteAt(_ o: Int) -> UInt8 { buffer.byte(at: o) }

    func prevScalar(_ o: Int) -> Int {
        var p = o - 1
        while p > 0 && (byteAt(p) & 0xC0) == 0x80 { p -= 1 }
        return max(p, 0)
    }
    func nextScalar(_ o: Int) -> Int {
        var p = o + 1
        while p < length && (byteAt(p) & 0xC0) == 0x80 { p += 1 }
        return min(p, length)
    }

    static func charClass(_ b: UInt8) -> CharClass {
        if b == 32 || b == 9 || b == 10 || b == 13 { return .space }
        if (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 || b >= 0x80 { return .word }
        return .punct
    }

    /// Column of `offset` in characters, counted from the start of its line.
    func column(of offset: Int) -> Int {
        let ls = buffer.lineStart(buffer.line(of: offset))
        var n = 0
        for b in buffer.bytes(in: ls..<offset) where (b & 0xC0) != 0x80 { n += 1 }
        return n
    }

    /// Offset of the given character column on a line, clamped to the end of the line.
    func offset(line: Int, column: Int) -> Int {
        let l = min(max(line, 0), buffer.lineCount - 1)
        let bytes = buffer.lineBytes(l)
        var i = 0, c = 0
        while i < bytes.count && c < column {
            i += 1
            while i < bytes.count && (bytes[i] & 0xC0) == 0x80 { i += 1 }
            c += 1
        }
        return buffer.lineStart(l) + i
    }

    /// The leading spaces and tabs of a line.
    func indentation(of line: Int) -> [UInt8] {
        let bytes = buffer.lineBytes(line)
        return Array(bytes.prefix { $0 == 32 || $0 == 9 })
    }

    var indentUnit: [UInt8] { [UInt8](repeating: 32, count: tabWidth) }

    // MARK: typing and deleting

    func insertText(_ s: String) {
        let text = Array(Document.normalizeNewlines(s).utf8)
        if text == [10] { insertNewline(); return }
        let single = text.count > 0 && text.count < 5 && !text.contains(10) && String(decoding: text, as: UTF8.self).unicodeScalars.count == 1
        var plan: [PlannedEdit] = []
        for sel in selections {
            // typing a closing brace on an otherwise blank line steps it back one indent level
            if text == [125], sel.isEmpty, let back = outdentForBrace(at: sel.head) {
                plan.append(PlannedEdit(range: (sel.head - back)..<sel.head, text: text))
            } else {
                plan.append(PlannedEdit(range: sel.range, text: text))
            }
        }
        perform(plan, kind: single ? .typing : .other)
    }

    /// Number of spaces to remove before a `}` typed at `offset`, or nil.
    private func outdentForBrace(at offset: Int) -> Int? {
        let line = buffer.line(of: offset)
        let prefix = buffer.bytes(in: buffer.lineStart(line)..<offset)
        guard !prefix.isEmpty, prefix.allSatisfy({ $0 == 32 }), prefix.count >= tabWidth else { return nil }
        return tabWidth
    }

    func insertNewline() {
        var plan: [PlannedEdit] = []
        for sel in selections {
            let line = buffer.line(of: sel.lower)
            var indent = indentation(of: line)
            let lineStart = buffer.lineStart(line)
            if indent.count > sel.lower - lineStart { indent = Array(indent.prefix(sel.lower - lineStart)) }
            let before = buffer.bytes(in: lineStart..<sel.lower)
            let opener = before.last { $0 != 32 && $0 != 9 }
            let opens = opener == 123 || opener == 40 || opener == 91
            let next: UInt8? = sel.upper < length ? byteAt(sel.upper) : nil
            let closes = next == 125 || next == 41 || next == 93
            var text: [UInt8] = [10] + indent
            var caret = text.count
            if opens {
                text += indentUnit
                caret = text.count
                if closes { text += [10] + indent }
            }
            plan.append(PlannedEdit(range: sel.range, text: text, caret: caret))
        }
        perform(plan, kind: .other)
    }

    func deleteBackward() {
        var plan: [PlannedEdit] = []
        var onlyCarets = true
        for sel in selections {
            if !sel.isEmpty { plan.append(PlannedEdit(range: sel.range, text: [])); onlyCarets = false; continue }
            if sel.head == 0 { continue }
            let line = buffer.line(of: sel.head)
            let ls = buffer.lineStart(line)
            let prefix = buffer.bytes(in: ls..<sel.head)
            if !prefix.isEmpty && prefix.allSatisfy({ $0 == 32 }) {
                let col = prefix.count
                let n = col % tabWidth == 0 ? tabWidth : col % tabWidth
                plan.append(PlannedEdit(range: (sel.head - n)..<sel.head, text: []))
            } else {
                plan.append(PlannedEdit(range: prevScalar(sel.head)..<sel.head, text: []))
            }
        }
        perform(plan, kind: onlyCarets ? .deleteBackward : .other)
    }

    func deleteForward() {
        var plan: [PlannedEdit] = []
        var onlyCarets = true
        for sel in selections {
            if !sel.isEmpty { plan.append(PlannedEdit(range: sel.range, text: [])); onlyCarets = false; continue }
            if sel.head >= length { continue }
            plan.append(PlannedEdit(range: sel.head..<nextScalar(sel.head), text: []))
        }
        perform(plan, kind: onlyCarets ? .deleteForward : .other)
    }

    func deleteWordBackward() {
        var plan: [PlannedEdit] = []
        for sel in selections {
            if !sel.isEmpty { plan.append(PlannedEdit(range: sel.range, text: [])); continue }
            let to = wordLeft(from: sel.head)
            if to < sel.head { plan.append(PlannedEdit(range: to..<sel.head, text: [])) }
        }
        perform(plan, kind: .other)
    }

    func deleteWordForward() {
        var plan: [PlannedEdit] = []
        for sel in selections {
            if !sel.isEmpty { plan.append(PlannedEdit(range: sel.range, text: [])); continue }
            let to = wordRight(from: sel.head)
            if to > sel.head { plan.append(PlannedEdit(range: sel.head..<to, text: []))}
        }
        perform(plan, kind: .other)
    }

    /// Start of the previous word (skipping spaces first, then one run of the same kind of character).
    func wordLeft(from o: Int) -> Int {
        var p = o
        while p > 0 && Document.charClass(byteAt(p - 1)) == .space { p -= 1 }
        if p == 0 { return 0 }
        let c = Document.charClass(byteAt(p - 1))
        while p > 0 && Document.charClass(byteAt(p - 1)) == c { p -= 1 }
        return p
    }
    func wordRight(from o: Int) -> Int {
        var p = o
        while p < length && Document.charClass(byteAt(p)) == .space { p += 1 }
        if p >= length { return length }
        let c = Document.charClass(byteAt(p))
        while p < length && Document.charClass(byteAt(p)) == c { p += 1 }
        return p
    }
}
