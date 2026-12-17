import Foundation

struct ParseError: Error {}

/// Recursive-descent parser. Errors are recorded as diagnostics, the parser
/// resynchronises at statement and declaration boundaries, and always returns
/// a (possibly partial) module.
final class Parser {
    var toks: [Token]
    var p = 0
    var diags: [Diagnostic] = []

    init(_ tokens: [Token]) {
        toks = tokens
        if toks.isEmpty || toks[toks.count - 1].kind != .eof {
            toks.append(Token(kind: .eof, text: "", range: .none, newlineBefore: false))
        }
    }

    // MARK: token helpers

    var cur: Token { toks[p] }
    func peekTok(_ n: Int) -> Token { toks[min(p + n, toks.count - 1)] }

    @discardableResult
    func advance() -> Token {
        let t = toks[p]
        if p < toks.count - 1 { p += 1 }
        return t
    }

    func report(_ msg: String, _ range: SourceRange, hint: String? = nil) {
        if let last = diags.last, last.range.start == range.start { return }
        diags.append(Diagnostic(range: range, message: msg, hint: hint))
    }

    func fail(_ msg: String, hint: String? = nil) -> ParseError {
        report(msg, cur.range, hint: hint)
        return ParseError()
    }

    func acceptPunct(_ s: String) -> Bool {
        if cur.isPunct(s) { advance(); return true }
        return false
    }

    @discardableResult
    func expectPunct(_ s: String) throws -> Token {
        if cur.isPunct(s) { return advance() }
        throw fail("expected '\(s)'")
    }

    @discardableResult
    func expectKeyword(_ s: String) throws -> Token {
        if cur.isKeyword(s) { return advance() }
        throw fail("expected '\(s)'")
    }

    func expectIdent(_ what: String = "a name") throws -> Token {
        if cur.kind == .ident && cur.text != "_" { return advance() }
        throw fail("expected \(what)")
    }

    /// Accepts '>' and splits '>>' so nested generics like `A<B<C>>` parse.
    func expectCloseAngle() throws {
        if cur.isPunct(">") { advance(); return }
        if cur.isPunct(">>") {
            toks[p].text = ">"
            toks[p].range.start += 1
            return
        }
        throw fail("expected '>'")
    }

    // MARK: module and items

    func parseModule() -> Module {
        let m = Module()
        while cur.kind != .eof {
            let start = p
            do {
                m.items.append(try parseItem())
            } catch {
                syncToItem()
                if p == start { advance() }
            }
        }
        m.diagnostics = diags
        return m
    }

    private static let itemKeywords: Set<String> = ["fn", "struct", "enum", "let", "var"]

    func syncToItem() {
        var depth = 0
        var first = true
        while cur.kind != .eof {
            if cur.isPunct("{") { depth += 1 }
            else if cur.isPunct("}") { if depth > 0 { depth -= 1 } }
            else if depth == 0 && !first && cur.kind == .keyword && Parser.itemKeywords.contains(cur.text) { return }
            first = false
            advance()
        }
    }

    func parseItem() throws -> Item {
        if cur.kind == .keyword {
            switch cur.text {
            case "fn": return .fn(try parseFn())
            case "struct": return .structDecl(try parseStruct())
            case "enum": return .enumDecl(try parseEnum())
            case "let", "var": return .global(try parseGlobal())
            default: break
            }
        }
        throw fail("expected a declaration (fn, struct, enum, let or var)")
    }

    func parseTypeParams() throws -> [String] {
        var out: [String] = []
        if cur.isPunct("<") {
            advance()
            repeat { out.append(try expectIdent("a type parameter name").text) } while acceptPunct(",")
            try expectCloseAngle()
        }
        return out
    }

    func parseFn() throws -> FnDecl {
        let start = advance().range
        let nameTok = try expectIdent("a function name")
        let tps = try parseTypeParams()
        try expectPunct("(")
        var params: [Param] = []
        if !cur.isPunct(")") {
            repeat {
                if cur.isPunct(")") { break }
                let n = try expectIdent("a parameter name")
                try expectPunct(":")
                let ty = try parseType()
                params.append(Param(name: n.text, type: ty, range: n.range.union(ty.range)))
            } while acceptPunct(",")
        }
        try expectPunct(")")
        var ret: TypeExpr?
        if acceptPunct("->") { ret = try parseType() }
        let body = try parseBlock()
        return FnDecl(name: nameTok.text, typeParams: tps, params: params, ret: ret, body: body,
                      range: start.union(body.range), nameRange: nameTok.range)
    }

    func parseStruct() throws -> StructDecl {
        let start = advance().range
        let nameTok = try expectIdent("a struct name")
        let tps = try parseTypeParams()
        try expectPunct("{")
        var fields: [FieldDecl] = []
        while !cur.isPunct("}") && cur.kind != .eof {
            if acceptPunct(";") || acceptPunct(",") { continue }
            var mutable = false
            let fstart = cur.range
            if cur.isKeyword("var") { mutable = true; advance() }
            else if cur.isKeyword("let") { advance() }
            let n = try expectIdent("a field name")
            try expectPunct(":")
            let ty = try parseType()
            fields.append(FieldDecl(name: n.text, mutable: mutable, type: ty, range: fstart.union(ty.range)))
        }
        let close = try expectPunct("}")
        return StructDecl(name: nameTok.text, typeParams: tps, fields: fields,
                          range: start.union(close.range), nameRange: nameTok.range)
    }

    func parseEnum() throws -> EnumDecl {
        let start = advance().range
        let nameTok = try expectIdent("an enum name")
        let tps = try parseTypeParams()
        try expectPunct("{")
        var cases: [CaseDecl] = []
        while !cur.isPunct("}") && cur.kind != .eof {
            if acceptPunct(";") || acceptPunct(",") { continue }
            let n = try expectIdent("a case name")
            var payload: [TypeExpr] = []
            var end = n.range
            if acceptPunct("(") {
                if !cur.isPunct(")") {
                    repeat { payload.append(try parseType()) } while acceptPunct(",")
                }
                end = try expectPunct(")").range
            }
            cases.append(CaseDecl(name: n.text, payload: payload, range: n.range.union(end)))
        }
        let close = try expectPunct("}")
        return EnumDecl(name: nameTok.text, typeParams: tps, cases: cases,
                        range: start.union(close.range), nameRange: nameTok.range)
    }

    func parseGlobal() throws -> GlobalDecl {
        let kw = advance()
        let n = try expectIdent("a name")
        var ty: TypeExpr?
        if acceptPunct(":") { ty = try parseType() }
        try expectPunct("=")
        let value = try parseExpr()
        return GlobalDecl(name: n.text, mutable: kw.text == "var", type: ty, value: value,
                          range: kw.range.union(value.range), nameRange: n.range)
    }

    // MARK: types

    func parseType() throws -> TypeExpr {
        let t = cur
        if t.isPunct("[") {
            advance()
            let el = try parseType()
            let close = try expectPunct("]")
            return TypeExpr(.array(el), t.range.union(close.range))
        }
        if t.isPunct("(") {
            advance()
            var elems: [TypeExpr] = []
            if !cur.isPunct(")") {
                repeat { elems.append(try parseType()) } while acceptPunct(",")
            }
            let close = try expectPunct(")")
            if acceptPunct("->") {
                let r = try parseType()
                return TypeExpr(.fn(elems, r), t.range.union(r.range))
            }
            if elems.count == 1 { return elems[0] }
            return TypeExpr(.tuple(elems), t.range.union(close.range))
        }
        if t.kind == .ident && t.text != "_" {
            advance()
            var args: [TypeExpr] = []
            var end = t.range
            if cur.isPunct("<") {
                advance()
                repeat { args.append(try parseType()) } while acceptPunct(",")
                end = cur.range
                try expectCloseAngle()
            }
            return TypeExpr(.named(t.text, args), t.range.union(end))
        }
        throw fail("expected a type")
    }

    // MARK: blocks and statements

    func parseBlock() throws -> Block {
        let open = try expectPunct("{")
        return try parseBlockBody(open: open)
    }

    /// Parses statements up to and including the closing brace. The opening brace is already consumed.
    func parseBlockBody(open: Token) throws -> Block {
        var stmts: [Stmt] = []
        var tail: Expr?
        var end = open.range
        loop: while true {
            if acceptPunct(";") { continue }
            if cur.kind == .eof { report("expected '}' to close this block", open.range); break }
            if cur.isPunct("}") { end = advance().range; break }
            if cur.newlineBefore && cur.kind == .keyword && (cur.text == "fn" || cur.text == "struct" || cur.text == "enum") {
                report("expected '}' to close this block", open.range)
                break loop
            }
            let start = p
            do {
                if cur.isKeyword("let") || cur.isKeyword("var") {
                    stmts.append(try parseLet())
                    try endStatement()
                } else {
                    let e = try parseExpr()
                    if acceptPunct(";") {
                        stmts.append(.expr(e))
                    } else if cur.isPunct("}") {
                        tail = e
                        end = advance().range
                        break loop
                    } else if e.isBlockLike || cur.newlineBefore {
                        stmts.append(.expr(e))
                    } else {
                        stmts.append(.expr(e))
                        report("expected ';' or a new line after this expression", cur.range)
                        throw ParseError()
                    }
                }
            } catch {
                let errRange = cur.range
                syncStatement()
                if p == start { advance() }
                stmts.append(.expr(Expr(.error, errRange)))
            }
        }
        return Block(stmts: stmts, tail: tail, range: open.range.union(end))
    }

    func endStatement() throws {
        if acceptPunct(";") { return }
        if cur.isPunct("}") || cur.newlineBefore || cur.kind == .eof { return }
        throw fail("expected ';' or a new line after this statement")
    }

    private static let stmtStarters: Set<String> = [
        "let", "var", "if", "while", "for", "return", "break", "continue", "match", "fn", "struct", "enum",
    ]

    func syncStatement() {
        var depth = 0
        var first = true
        while cur.kind != .eof {
            if cur.isPunct("{") { depth += 1 }
            else if cur.isPunct("}") {
                if depth == 0 { return }
                depth -= 1
            } else if cur.isPunct(";") && depth == 0 { advance(); return }
            else if !first && depth == 0 && cur.newlineBefore && cur.kind == .keyword
                        && Parser.stmtStarters.contains(cur.text) { return }
            first = false
            advance()
        }
    }

    func parseLet() throws -> Stmt {
        let kw = advance()
        let n = try expectIdent("a variable name")
        var ty: TypeExpr?
        if acceptPunct(":") { ty = try parseType() }
        try expectPunct("=")
        let value = try parseExpr()
        return .letStmt(name: n.text, mutable: kw.text == "var", type: ty, value: value,
                        range: kw.range.union(value.range), box: VarInfoBox())
    }
}

/// Lexes and parses a source file. Lexer and parser diagnostics are merged in source order.
func parseSource(_ src: SourceFile) -> Module {
    let (tokens, lexDiags) = lex(src)
    let parser = Parser(tokens)
    let module = parser.parseModule()
    module.diagnostics = (lexDiags + parser.diags).sorted { $0.range.start < $1.range.start }
    return module
}
