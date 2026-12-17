import Foundation

enum TokenKind: Equatable { case int, float, string, ident, keyword, punct, eof, error }

struct Token {
    var kind: TokenKind
    var text: String
    var range: SourceRange
    var newlineBefore: Bool
    var intValue: Int64 = 0
    var floatValue: Double = 0
    var stringValue: String = ""

    func isPunct(_ s: String) -> Bool { kind == .punct && text == s }
    func isKeyword(_ s: String) -> Bool { kind == .keyword && text == s }
}

let forgeKeywords: Set<String> = [
    "fn", "let", "var", "struct", "enum", "match", "if", "else", "while", "for", "in",
    "return", "break", "continue", "true", "false", "as",
]

private let twoCharPuncts: Set<String> = [
    "==", "!=", "<=", ">=", "&&", "||", "<<", ">>", "->", "=>", "..",
    "+=", "-=", "*=", "/=", "%=",
]
private let oneCharPuncts = Set("+-*/%<>=!&|^()[]{},;:.".map { String($0) })

struct Lexer {
    private let b: [UInt8]
    private var i = 0
    private(set) var diagnostics: [Diagnostic] = []

    init(_ source: SourceFile) { b = source.bytes }

    private static let twoTable: [String?] = {
        var t = [String?](repeating: nil, count: 128 * 128)
        for s in twoCharPuncts { let u = Array(s.utf8); t[Int(u[0]) * 128 + Int(u[1])] = s }
        return t
    }()
    private static let oneTable: [String?] = {
        var t = [String?](repeating: nil, count: 128)
        for s in oneCharPuncts { t[Int(s.utf8.first!)] = s }
        return t
    }()

    private func peek(_ o: Int = 0) -> UInt8 { i + o < b.count ? b[i + o] : 0 }
    private static func isDigit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
    private static func isHex(_ c: UInt8) -> Bool {
        isDigit(c) || (c >= 97 && c <= 102) || (c >= 65 && c <= 70)
    }
    private static func isIdentStart(_ c: UInt8) -> Bool {
        (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95
    }
    private static func isIdentPart(_ c: UInt8) -> Bool { isIdentStart(c) || isDigit(c) }

    private mutating func report(_ s: Int, _ e: Int, _ msg: String) {
        diagnostics.append(Diagnostic(range: SourceRange(start: s, end: e), message: msg))
    }

    /// Skips whitespace and comments. Returns true if a newline was crossed.
    private mutating func skipTrivia() -> Bool {
        var nl = false
        while i < b.count {
            let c = b[i]
            if c == 10 { nl = true; i += 1 }
            else if c == 32 || c == 9 || c == 13 { i += 1 }
            else if c == 47 && peek(1) == 47 {
                while i < b.count && b[i] != 10 { i += 1 }
            } else if c == 47 && peek(1) == 42 {
                let start = i
                var depth = 0
                while i < b.count {
                    if b[i] == 47 && peek(1) == 42 { depth += 1; i += 2 }
                    else if b[i] == 42 && peek(1) == 47 {
                        depth -= 1; i += 2
                        if depth == 0 { break }
                    } else { if b[i] == 10 { nl = true }; i += 1 }
                }
                if depth > 0 { report(start, b.count, "unterminated block comment") }
            } else { break }
        }
        return nl
    }

    mutating func lexAll() -> [Token] {
        var out: [Token] = []
        while true {
            let nl = skipTrivia()
            let start = i
            if i >= b.count {
                out.append(Token(kind: .eof, text: "", range: SourceRange(start: i, end: i), newlineBefore: nl))
                return out
            }
            var t = lexOne()
            t.newlineBefore = nl
            t.range = SourceRange(start: start, end: i)
            out.append(t)
        }
    }

    private mutating func lexOne() -> Token {
        let c = b[i]
        let start = i
        func make(_ k: TokenKind, _ s: String) -> Token {
            Token(kind: k, text: s, range: .none, newlineBefore: false)
        }
        if Lexer.isIdentStart(c) {
            while i < b.count && Lexer.isIdentPart(b[i]) { i += 1 }
            let s = String(decoding: b[start..<i], as: UTF8.self)
            return make(forgeKeywords.contains(s) ? .keyword : .ident, s)
        }
        if Lexer.isDigit(c) { return lexNumber() }
        if c == 34 { return lexString() }
        if c < 128 {
            // table lookups instead of building and hashing a String for every punctuation mark
            if i + 1 < b.count && b[i + 1] < 128, let s = Lexer.twoTable[Int(c) * 128 + Int(b[i + 1])] { i += 2; return make(.punct, s) }
            if let s = Lexer.oneTable[Int(c)] { i += 1; return make(.punct, s) }
        }
        // Unknown character: skip the whole UTF-8 sequence.
        i += 1
        while i < b.count && (b[i] & 0xC0) == 0x80 { i += 1 }
        report(start, i, "unexpected character '\(String(decoding: b[start..<i], as: UTF8.self))'")
        return make(.error, String(decoding: b[start..<i], as: UTF8.self))
    }

    private mutating func lexNumber() -> Token {
        let start = i
        var t = Token(kind: .int, text: "", range: .none, newlineBefore: false)
        if b[i] == 48 && (peek(1) == 120 || peek(1) == 88) {
            i += 2
            var v: UInt64 = 0
            var digits = 0
            var overflow = false
            while i < b.count && (Lexer.isHex(b[i]) || b[i] == 95) {
                if b[i] != 95 {
                    let d = UInt64(Int(String(UnicodeScalar(b[i])), radix: 16)!)
                    if v >> 60 != 0 { overflow = true }
                    v = (v << 4) | d
                    digits += 1
                }
                i += 1
            }
            t.text = String(decoding: b[start..<i], as: UTF8.self)
            if digits == 0 { report(start, i, "hexadecimal literal has no digits") }
            if overflow { report(start, i, "integer literal too large") }
            t.intValue = Int64(bitPattern: v)
            return t
        }
        while i < b.count && (Lexer.isDigit(b[i]) || b[i] == 95) { i += 1 }
        var isFloat = false
        if peek() == 46 && Lexer.isDigit(peek(1)) {
            isFloat = true
            i += 1
            while i < b.count && (Lexer.isDigit(b[i]) || b[i] == 95) { i += 1 }
        }
        if peek() == 101 || peek() == 69 {
            var j = 1
            if peek(j) == 43 || peek(j) == 45 { j += 1 }
            if Lexer.isDigit(peek(j)) {
                isFloat = true
                i += j
                while i < b.count && Lexer.isDigit(b[i]) { i += 1 }
            }
        }
        let raw = String(decoding: b[start..<i], as: UTF8.self)
        t.text = raw
        let clean = raw.replacingOccurrences(of: "_", with: "")
        if isFloat {
            t.kind = .float
            t.floatValue = Double(clean) ?? 0
        } else if let v = Int64(clean) {
            t.intValue = v
        } else {
            report(start, i, "integer literal too large")
        }
        return t
    }

    private mutating func lexString() -> Token {
        let start = i
        i += 1
        var out: [UInt8] = []
        var closed = false
        while i < b.count {
            let c = b[i]
            if c == 34 { i += 1; closed = true; break }
            if c == 10 { break }
            if c == 92 {
                let escStart = i
                i += 1
                let e = peek()
                i += 1
                switch e {
                case 110: out.append(10)
                case 116: out.append(9)
                case 114: out.append(13)
                case 48: out.append(0)
                case 92: out.append(92)
                case 34: out.append(34)
                case 117: // \u{XXXX}
                    if peek() == 123 {
                        i += 1
                        var hex = ""
                        while i < b.count && Lexer.isHex(b[i]) && hex.count < 8 {
                            hex.append(Character(UnicodeScalar(b[i]))); i += 1
                        }
                        if peek() == 125, let v = UInt32(hex, radix: 16), let sc = UnicodeScalar(v) {
                            i += 1
                            out.append(contentsOf: Array(String(Character(sc)).utf8))
                        } else { report(escStart, i, "invalid unicode escape") }
                    } else { report(escStart, i, "invalid unicode escape") }
                default:
                    report(escStart, i, "unknown escape sequence")
                }
                continue
            }
            out.append(c)
            i += 1
        }
        if !closed { report(start, i, "unterminated string literal") }
        var t = Token(kind: .string, text: String(decoding: b[start..<i], as: UTF8.self),
                      range: .none, newlineBefore: false)
        t.stringValue = String(decoding: out, as: UTF8.self)
        return t
    }
}

func lex(_ source: SourceFile) -> (tokens: [Token], diagnostics: [Diagnostic]) {
    var l = Lexer(source)
    let t = l.lexAll()
    return (t, l.diagnostics)
}
