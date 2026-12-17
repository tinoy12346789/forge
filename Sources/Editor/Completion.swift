import Foundation

enum CompletionKind: Int {
    case variable = 0, parameter, field, enumCase, global, function, type, builtin, keyword, word
}

struct CompletionItem {
    var label: String
    var kind: CompletionKind
    var detail: String
    var insert: String
    /// Characters between the end of the inserted text and the caret (1 puts it inside added parentheses).
    var caretBack: Int
    /// For items that take arguments: parentheses are added unless the text already has some.
    var wantsParens: Bool
}

struct CompletionResult {
    /// The identifier being completed (the whole word around the caret).
    var replace: Range<Int>
    /// What was typed before the caret.
    var prefix: String
    var items: [CompletionItem]
    var isMember: Bool
}

/// Suggests names at the caret. It re-checks a copy of the text with the word under the caret replaced by a
/// placeholder, so the surrounding code still parses and the checker can tell the type of whatever comes
/// before a dot, and which names are in scope.
final class CompletionEngine {
    let doc: Document
    private let hl: Highlighter
    static let placeholder = "__c"
    static let typeNames = ["Int", "Float", "Bool", "String", "Unit"]

    init(_ doc: Document, highlighter: Highlighter? = nil) {
        self.doc = doc
        hl = highlighter ?? Highlighter(doc)
    }

    private func isIdentPart(_ b: UInt8) -> Bool { HLScanner.isIdentPart(b) }

    /// Completions at `offset` (default: the last caret), or nil when there is nothing sensible to offer
    /// (inside a string or comment, in a number, or where a new name is being introduced).
    func complete(at offset: Int? = nil) -> CompletionResult? {
        let caret = offset ?? doc.selections.last?.head ?? 0
        let buf = doc.buffer
        let line = buf.line(of: caret)
        let ls = buf.lineStart(line)
        if caret > ls {
            let k = hl.kind(atLine: line, column: caret - ls - 1)
            if k == .comment || k == .string || k == .escape { return nil }
        }
        // the word around the caret
        var start = caret
        while start > ls && isIdentPart(doc.byteAt(start - 1)) { start -= 1 }
        var end = caret
        let le = buf.lineEnd(line)
        while end < le && isIdentPart(doc.byteAt(end)) { end += 1 }
        if start < caret && HLScanner.isDigit(doc.byteAt(start)) { return nil }
        let prefix = String(decoding: buf.bytes(in: start..<caret), as: UTF8.self)
        let before = buf.bytes(in: ls..<start)

        // member access: `expr.` followed by the word
        var isMember = false
        if let last = before.last, last == 46 {
            if before.count >= 2 && before[before.count - 2] == 46 { return nil }   // a range, not a member
            var j = before.count - 2
            var run = 0, digits = 0
            while j >= 0 && isIdentPart(before[j]) { run += 1; if HLScanner.isDigit(before[j]) { digits += 1 }; j -= 1 }
            if run > 0 && run == digits { return nil }                              // a number like 12.
            isMember = true
        }

        let trimmed = Array(before.reversed().drop { $0 == 32 || $0 == 9 }.reversed())
        let prevWord = Self.lastWord(trimmed)
        if !isMember, ["fn", "let", "var", "struct", "enum", "for"].contains(prevWord) { return nil }

        var q = start
        while q > 0 && (doc.byteAt(q - 1) == 32 || doc.byteAt(q - 1) == 9 || doc.byteAt(q - 1) == 10) { q -= 1 }
        let prevByte: UInt8? = q > 0 ? doc.byteAt(q - 1) : nil
        let full = buf.bytes(in: 0..<doc.length)
        var repaired = Array(full[0..<start])
        repaired += Array(Self.placeholder.utf8)
        repaired += full[end...]
        // other functions' bodies cannot matter here: cut them so large files check quickly
        let stub = Self.stubBodies(repaired, keepAt: start, threshold: Self.stubThreshold)
        repaired = stub.bytes
        let cs = start - stub.shift
        let prog = checkSource(String(decoding: repaired, as: UTF8.self), skipEmptyBodies: Self.stubThreshold < Int.max)
        let phEnd = cs + Self.placeholder.utf8.count

        var items: [CompletionItem] = []
        if isMember {
            items = memberItems(prog, placeholderEnd: phEnd, before: before)
            if items.isEmpty { return nil }
        } else if Self.isTypeContext(trimmed, prevWord: prevWord, lineText: buf.lineBytes(line)) {
            items = typeItems(prog, at: cs + 1)
        } else {
            items = valueItems(prog, at: cs + 1, trimmed: trimmed, prevByte: prevByte, prevWord: prevWord, repaired: repaired)
        }
        let ranked = Self.rank(items, prefix: prefix, keepOrder: isMember)
        if ranked.isEmpty { return nil }
        return CompletionResult(replace: start..<end, prefix: prefix, items: ranked, isMember: isMember)
    }

    // MARK: shrinking big files

    /// Function bodies longer than this many bytes are cut from the copy that gets checked, unless the caret is in them.
    static var stubThreshold = 40

    /// Empties the bodies of top-level functions that don't contain `caret`. Returns the shortened text and how many
    /// bytes were removed before the caret. Strings and (nested) comments are skipped when matching braces.
    static func stubBodies(_ b: [UInt8], keepAt caret: Int, threshold: Int) -> (bytes: [UInt8], shift: Int) {
        var cuts: [Range<Int>] = []
        let n = b.count
        var i = 0, depth = 0, open = -1
        var pendingFn = false
        while i < n {
            let c = b[i]
            if c == 47 && i + 1 < n && b[i + 1] == 47 {
                while i < n && b[i] != 10 { i += 1 }
            } else if c == 47 && i + 1 < n && b[i + 1] == 42 {
                var d = 1
                i += 2
                while i < n && d > 0 {
                    if b[i] == 47 && i + 1 < n && b[i + 1] == 42 { d += 1; i += 2 }
                    else if b[i] == 42 && i + 1 < n && b[i + 1] == 47 { d -= 1; i += 2 }
                    else { i += 1 }
                }
            } else if c == 34 {
                i += 1
                while i < n && b[i] != 34 && b[i] != 10 { if b[i] == 92 { i += 1 }; i += 1 }
                i += 1
            } else if HLScanner.isIdentStart(c) {
                var j = i
                while j < n && HLScanner.isIdentPart(b[j]) { j += 1 }
                let isFn = j - i == 2 && b[i] == 102 && b[i + 1] == 110
                // a declaration keyword in the first column while braces are still open means an earlier brace was
                // never closed (code being edited): start over so one mistake doesn't hide every later function
                if depth > 0 && (i == 0 || b[i - 1] == 10) && (isFn || b[i..<j].elementsEqual("struct".utf8) || b[i..<j].elementsEqual("enum".utf8)) {
                    depth = 0
                    open = -1
                }
                if depth == 0 && isFn { pendingFn = true }
                i = j
            } else {
                if c == 123 {
                    if depth == 0 && pendingFn { open = i; pendingFn = false }
                    depth += 1
                } else if c == 125 && depth > 0 {
                    depth -= 1
                    if depth == 0 && open >= 0 {
                        let lo = open + 1, hi = i
                        if hi - lo > threshold && !(lo <= caret && caret <= hi) { cuts.append(lo..<hi) }
                        open = -1
                    }
                }
                i += 1
            }
        }
        if cuts.isEmpty { return (b, 0) }
        var out: [UInt8] = []
        out.reserveCapacity(n)
        var pos = 0, shift = 0
        for c in cuts {
            out += b[pos..<c.lowerBound]
            pos = c.upperBound
            if c.upperBound <= caret { shift += c.count }
        }
        out += b[pos...]
        return (out, shift)
    }

    // MARK: context

    static func lastWord(_ b: [UInt8]) -> String {
        var e = b.count
        var s = e
        while s > 0 && HLScanner.isIdentPart(b[s - 1]) { s -= 1 }
        if s == e { return "" }
        e = b.count
        return String(decoding: b[s..<e], as: UTF8.self)
    }

    /// After `->`, `as`, or the colon of a declaration, a type is expected.
    static func isTypeContext(_ trimmed: [UInt8], prevWord: String, lineText: [UInt8]) -> Bool {
        if prevWord == "as" && !trimmed.isEmpty && HLScanner.isIdentPart(trimmed[trimmed.count - 1]) { return true }
        guard let last = trimmed.last else { return false }
        if last == 62 && trimmed.count >= 2 && trimmed[trimmed.count - 2] == 45 { return true }   // ->
        if last == 60 || last == 44 { return false }
        if last == 58 {
            // `let x:`, `var x:`, a field `name:` on its own, or a parameter inside an `fn` header
            let s = String(decoding: trimmed, as: UTF8.self)
            func split(_ t: String) -> [String] { t.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init) }
            let words = split(s), name = split(String(s.dropLast()))
            if let f = name.first, f == "let" || f == "var" { return name.count == 2 }
            if name.count == 1 && !name[0].contains("(") && !name[0].contains("=") { return true }
            if words.first == "fn" && !s.contains("{") && !s.contains("=") { return true }
        }
        return false
    }

    // MARK: sources of names

    private func show(_ t: Type) -> String { t.description.replacingOccurrences(of: "_", with: "?") }

    private func signature(_ f: FnInfo) -> String {
        let ps: [String]
        if f.isBuiltin { ps = f.params.map { show($0) } }
        else { ps = zip(f.paramNames, f.params).map { "\($0): \(show($1))" } }
        return "(" + ps.joined(separator: ", ") + ") -> " + show(f.ret)
    }

    private func typeItems(_ prog: CheckedProgram, at offset: Int) -> [CompletionItem] {
        var out: [CompletionItem] = []
        for n in Self.typeNames { out.append(item(n, .type, "built-in type")) }
        for (n, s) in prog.structs {
            out.append(item(n, .type, s.typeParams.isEmpty ? "struct" : "struct<\(s.typeParams.joined(separator: ", "))>"))
        }
        for (n, e) in prog.enums { out.append(item(n, .type, e.typeParams.isEmpty ? "enum" : "enum<\(e.typeParams.joined(separator: ", "))>")) }
        if let d = ScopeWalker.enclosingFn(prog.module, offset) {
            for tp in d.typeParams { out.append(item(tp, .type, "type parameter")) }
        }
        for case .structDecl(let d) in prog.module.items where ScopeWalker.contains(d.range, offset) {
            for tp in d.typeParams { out.append(item(tp, .type, "type parameter")) }
        }
        for case .enumDecl(let d) in prog.module.items where ScopeWalker.contains(d.range, offset) {
            for tp in d.typeParams { out.append(item(tp, .type, "type parameter")) }
        }
        return out
    }

    private func item(_ label: String, _ kind: CompletionKind, _ detail: String, parens: Bool = false) -> CompletionItem {
        CompletionItem(label: label, kind: kind, detail: detail, insert: label, caretBack: 0, wantsParens: parens)
    }

    private func valueItems(_ prog: CheckedProgram, at offset: Int, trimmed: [UInt8], prevByte: UInt8?, prevWord: String, repaired: [UInt8]) -> [CompletionItem] {
        var out: [CompletionItem] = []
        var seen = Set<String>()
        func add(_ i: CompletionItem) { if i.label != Self.placeholder && seen.insert(i.label).inserted { out.append(i) } }

        let fn = ScopeWalker.enclosingFn(prog.module, offset)
        if let d = fn {
            var w = ScopeWalker(offset: offset)
            w.walkFn(d, info: prog.fns[d.name])
            // later declarations shadow earlier ones
            for v in w.vars.reversed() {
                add(item(v.name, v.isParam ? .parameter : .variable, v.type.map(show) ?? "", parens: false))
            }
        }
        for (n, g) in prog.globals { add(item(n, .global, show(g.type))) }
        for (n, f) in prog.fns {
            add(item(n, f.isBuiltin ? .builtin : .function, signature(f), parens: true))
        }
        for (n, s) in prog.structs { add(item(n, .type, "struct", parens: !s.fields.isEmpty)) }
        for (n, e) in prog.enums { add(item(n, .type, "enum")) }
        for (en, e) in prog.enums {
            for c in e.cases {
                let d = c.payload.isEmpty ? en : "\(en)(" + c.payload.map(show).joined(separator: ", ") + ")"
                add(item(c.name, .enumCase, d, parens: !c.payload.isEmpty))
            }
        }
        var kws = Set(forgeKeywords)
        kws.subtract(["as", "in", "else"])
        if prevByte == 125 { kws.insert("else") }
        // `as` follows a finished expression, not a keyword such as `return`
        let afterKeyword = forgeKeywords.contains(prevWord) && prevWord != "true" && prevWord != "false"
        if let lb = prevByte, HLScanner.isIdentPart(lb) || lb == 41 || lb == 93, !afterKeyword { kws.insert("as") }
        let lineStr = String(decoding: trimmed, as: UTF8.self)
        if lineStr.contains("for ") && !lineStr.contains(" in ") && Self.lastWord(trimmed) != "for" { kws.insert("in") }
        for k in kws.sorted() { add(item(k, .keyword, "keyword")) }
        if fn == nil {
            // the parser could not place the caret inside a function (unfinished code): fall back to the words in the file
            var i = 0
            while i < repaired.count {
                if HLScanner.isIdentStart(repaired[i]) {
                    var j = i
                    while j < repaired.count && HLScanner.isIdentPart(repaired[j]) { j += 1 }
                    let w = String(decoding: repaired[i..<j], as: UTF8.self)
                    add(item(w, .word, ""))
                    i = j
                } else { i += 1 }
            }
        }
        return out
    }

    private func memberItems(_ prog: CheckedProgram, placeholderEnd: Int, before: [UInt8]) -> [CompletionItem] {
        var base: Expr?
        func visit(_ e: Expr) {
            walkExpr(e) { x in
                if case .field(let b, let n) = x.kind, n == Self.placeholder, x.range.end == placeholderEnd { base = b }
            }
        }
        for item in prog.module.items {
            switch item {
            case .fn(let d): forEachInBlock(d.body, visit)
            case .global(let g): visit(g.value)
            default: break
            }
        }
        guard let b = base else { return [] }
        var out: [CompletionItem] = []
        // `Enum.` lists the cases, unless a variable of that name exists
        if case .ident(let name) = b.kind, let e = prog.enums[name], !isLocalName(prog, name, placeholderEnd) {
            for c in e.cases {
                let d = c.payload.isEmpty ? name : "\(name)(" + c.payload.map(show).joined(separator: ", ") + ")"
                out.append(item(c.name, .enumCase, d, parens: !c.payload.isEmpty))
            }
            return out
        }
        switch b.ty {
        case .adt(let n, let args):
            if let s = prog.structs[n] {
                var m: [String: Type] = [:]
                for (p, a) in zip(s.typeParams, args) { m[p] = a }
                for f in s.fields { out.append(item(f.name, .field, show(f.type.substituting(m)))) }
            }
        case .tuple(let ts):
            for (i, t) in ts.enumerated() { out.append(item("\(i)", .field, show(t))) }
        default: break
        }
        return out
    }

    private func isLocalName(_ prog: CheckedProgram, _ name: String, _ offset: Int) -> Bool {
        if prog.globals[name] != nil { return true }
        guard let d = ScopeWalker.enclosingFn(prog.module, offset) else { return false }
        var w = ScopeWalker(offset: offset)
        w.walkFn(d, info: prog.fns[d.name])
        return w.vars.contains { $0.name == name }
    }

    // MARK: ranking

    /// 4: prefix, same case. 3: prefix, any case. 2: letters at word starts (`gc` for `getCount`). 1: scattered letters.
    static func matchTier(_ label: String, _ prefix: String) -> Int? {
        if prefix.isEmpty { return 0 }
        if label.hasPrefix(prefix) { return 4 }
        let l = Array(label.lowercased()), p = Array(prefix.lowercased())
        if l.starts(with: p) { return 3 }
        let orig = Array(label)
        var boundary = true, li = 0, pi = 0
        var scattered = true
        var bi = 0
        // boundary pass
        while pi < p.count {
            var found = false
            while bi < l.count {
                let isStart = bi == 0 || orig[bi - 1] == "_" || (orig[bi].isUppercase && !orig[bi - 1].isUppercase)
                if l[bi] == p[pi] && isStart { found = true; bi += 1; break }
                bi += 1
            }
            if !found { boundary = false; break }
            pi += 1
        }
        if boundary { return 2 }
        pi = 0
        while li < l.count && pi < p.count { if l[li] == p[pi] { pi += 1 }; li += 1 }
        scattered = pi == p.count
        return scattered ? 1 : nil
    }

    static func rank(_ items: [CompletionItem], prefix: String, keepOrder: Bool = false) -> [CompletionItem] {
        var scored: [(CompletionItem, Int)] = []
        for i in items { if let t = matchTier(i.label, prefix) { scored.append((i, t)) } }
        if keepOrder {
            // members stay in declaration order within each match quality
            let tiers = Set(scored.map { $0.1 }).sorted(by: >)
            return tiers.flatMap { tier in scored.filter { $0.1 == tier }.map { $0.0 } }
        }
        scored.sort { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.0.kind != b.0.kind { return a.0.kind.rawValue < b.0.kind.rawValue }
            if a.0.label.count != b.0.label.count { return a.0.label.count < b.0.label.count }
            return a.0.label < b.0.label
        }
        return Array(scored.prefix(100).map { $0.0 })
    }

    // MARK: applying

    /// Replaces the word with the item; adds parentheses for things that take arguments (unless some follow).
    func apply(_ it: CompletionItem, to r: CompletionResult) {
        var text = it.insert
        var back = it.caretBack
        let nextIsParen = r.replace.upperBound < doc.length && doc.byteAt(r.replace.upperBound) == 40
        if it.wantsParens && !nextIsParen { text += "()"; back = 1 }
        let bytes = Array(text.utf8)
        doc.perform([PlannedEdit(range: r.replace, text: bytes, caret: bytes.count - back)], kind: .other,
                    selectionsAfter: [Selection(caret: r.replace.lowerBound + bytes.count - back)])
    }
}
