import Foundation

private func toks(_ s: String) -> (tokens: [Token], diags: [Diagnostic]) {
    let r = lex(SourceFile(s))
    return (r.tokens, r.diagnostics)
}
private func kinds(_ s: String) -> [TokenKind] { toks(s).tokens.map { $0.kind } }
private func texts(_ s: String) -> [String] {
    toks(s).tokens.filter { $0.kind != .eof }.map { $0.text }
}

func lexerTests(_ t: TestRunner) {
    t.test("lexer.empty") {
        t.check(kinds("") == [.eof])
        t.check(kinds("   \n\t ") == [.eof])
    }
    t.test("lexer.idents.keywords") {
        t.check(kinds("fn foo") == [.keyword, .ident, .eof])
        t.check(kinds("_ _x x1") == [.ident, .ident, .ident, .eof])
        t.check(kinds("true false as") == [.keyword, .keyword, .keyword, .eof])
        t.check(kinds("matchx") == [.ident, .eof])
    }
    t.test("lexer.int") {
        let r = toks("42 1_000 0xFF 0xFFFF_FFFF_FFFF_FFFF 0")
        t.check(r.diags.isEmpty)
        t.check(r.tokens[0].intValue == 42)
        t.check(r.tokens[1].intValue == 1000)
        t.check(r.tokens[2].intValue == 255)
        t.check(r.tokens[3].intValue == -1)
        t.check(r.tokens[4].intValue == 0)
    }
    t.test("lexer.int.overflow") {
        t.check(toks("9223372036854775807").diags.isEmpty)
        t.check(toks("9223372036854775808").diags.count == 1)
        t.check(toks("0x1FFFFFFFFFFFFFFFF").diags.count == 1)
        t.check(toks("0x").diags.count == 1)
    }
    t.test("lexer.float") {
        let r = toks("3.14 1e-3 2.5e10 1E5 7.0")
        t.check(r.diags.isEmpty)
        t.check(r.tokens.dropLast().allSatisfy { $0.kind == .float })
        t.check(r.tokens[0].floatValue == 3.14)
        t.check(r.tokens[1].floatValue == 0.001)
        t.check(r.tokens[2].floatValue == 2.5e10)
    }
    t.test("lexer.range.not.float") {
        t.check(texts("0..10") == ["0", "..", "10"])
        t.check(kinds("0..10") == [.int, .punct, .int, .eof])
        t.check(texts("1.x") == ["1", ".", "x"])
    }
    t.test("lexer.string") {
        let r = toks("\"hi\" \"a\\nb\" \"q\\\"q\" \"\\u{1F600}\" \"\"")
        t.check(r.diags.isEmpty)
        t.check(r.tokens[0].stringValue == "hi")
        t.check(r.tokens[1].stringValue == "a\nb")
        t.check(r.tokens[2].stringValue == "q\"q")
        t.check(r.tokens[3].stringValue == "\u{1F600}")
        t.check(r.tokens[4].stringValue == "")
    }
    t.test("lexer.string.errors") {
        t.check(toks("\"abc").diags.count == 1)
        t.check(toks("\"a\nb\"").diags.count >= 1)
        t.check(toks("\"\\q\"").diags.count == 1)
        t.check(toks("\"\\u{zz}\"").diags.count == 1)
    }
    t.test("lexer.punct") {
        t.check(texts("== != <= >= && || << >> -> => ..") == ["==", "!=", "<=", ">=", "&&", "||", "<<", ">>", "->", "=>", ".."])
        t.check(texts("+= -= *= /= %=") == ["+=", "-=", "*=", "/=", "%="])
        t.check(texts("a<b>c") == ["a", "<", "b", ">", "c"])
        t.check(texts("(){}[],;:.") == ["(", ")", "{", "}", "[", "]", ",", ";", ":", "."])
    }
    t.test("lexer.comments") {
        t.check(texts("a // c\nb") == ["a", "b"])
        t.check(texts("a /* x */ b") == ["a", "b"])
        t.check(texts("a /* x /* y */ z */ b") == ["a", "b"])
        t.check(toks("a /* x").diags.count == 1)
    }
    t.test("lexer.newline.flag") {
        let r = toks("a b\nc /* \n */ d")
        t.check(r.tokens[0].newlineBefore == false)
        t.check(r.tokens[1].newlineBefore == false)
        t.check(r.tokens[2].newlineBefore == true)
        t.check(r.tokens[3].newlineBefore == true)
    }
    t.test("lexer.unknown.char") {
        let r = toks("a # b")
        t.check(r.diags.count == 1)
        t.check(r.tokens.map { $0.kind } == [.ident, .error, .ident, .eof])
        t.check(toks("é").diags.count == 1)
        t.check(toks("é").tokens.count == 2)
    }
    t.test("lexer.ranges") {
        let r = toks("ab  cd")
        t.check(r.tokens[0].range == SourceRange(start: 0, end: 2))
        t.check(r.tokens[1].range == SourceRange(start: 4, end: 6))
        t.check(r.tokens[2].range == SourceRange(start: 6, end: 6))
    }
    t.test("lexer.linecol") {
        let f = SourceFile("ab\ncd\n\nx")
        t.check(f.lineCol(0) == (1, 1))
        t.check(f.lineCol(3) == (2, 1))
        t.check(f.lineCol(4) == (2, 2))
        t.check(f.lineCol(7) == (4, 1))
    }
    t.test("lexer.program") {
        let src = "fn add(a: Int, b: Int) -> Int { a + b }"
        let r = toks(src)
        t.check(r.diags.isEmpty)
        t.check(r.tokens.count == 19)  // 18 tokens plus end of file
    }
}
