import Foundation

private func binaryInfo(_ t: Token) -> (prec: Int, op: BinaryOp?)? {
    guard t.kind == .punct else { return nil }
    switch t.text {
    case "||": return (1, .or)
    case "&&": return (2, .and)
    case "==": return (3, .eq)
    case "!=": return (3, .ne)
    case "<": return (3, .lt)
    case "<=": return (3, .le)
    case ">": return (3, .gt)
    case ">=": return (3, .ge)
    case "..": return (4, nil)
    case "|": return (5, .bitOr)
    case "^": return (6, .bitXor)
    case "&": return (7, .bitAnd)
    case "<<": return (8, .shl)
    case ">>": return (8, .shr)
    case "+": return (9, .add)
    case "-": return (9, .sub)
    case "*": return (10, .mul)
    case "/": return (10, .div)
    case "%": return (10, .rem)
    default: return nil
    }
}

private func assignInfo(_ t: Token) -> (isAssign: Bool, op: BinaryOp?) {
    guard t.kind == .punct else { return (false, nil) }
    switch t.text {
    case "=": return (true, nil)
    case "+=": return (true, .add)
    case "-=": return (true, .sub)
    case "*=": return (true, .mul)
    case "/=": return (true, .div)
    case "%=": return (true, .rem)
    default: return (false, nil)
    }
}

extension Parser {
    // MARK: expressions

    func parseExpr() throws -> Expr { try parseAssignment() }

    func parseAssignment() throws -> Expr {
        let lhs = try parseBinary(1)
        let a = assignInfo(cur)
        if a.isAssign {
            advance()
            let rhs = try parseAssignment()
            return Expr(.assign(target: lhs, op: a.op, value: rhs), lhs.range.union(rhs.range))
        }
        return lhs
    }

    func parseBinary(_ minPrec: Int) throws -> Expr {
        var lhs = try parseUnary()
        while let info = binaryInfo(cur), info.prec >= minPrec {
            // A '-' at the start of a new line begins a new statement.
            if cur.text == "-" && cur.newlineBefore { break }
            advance()
            let rhs = try parseBinary(info.prec + 1)
            let r = lhs.range.union(rhs.range)
            if let op = info.op { lhs = Expr(.binary(op, lhs, rhs), r) }
            else { lhs = Expr(.range(lhs, rhs), r) }
        }
        return lhs
    }

    func parseUnary() throws -> Expr {
        if cur.isPunct("-") {
            let t = advance()
            let e = try parseUnary()
            return Expr(.unary(.neg, e), t.range.union(e.range))
        }
        if cur.isPunct("!") {
            let t = advance()
            let e = try parseUnary()
            return Expr(.unary(.not, e), t.range.union(e.range))
        }
        return try parsePostfix()
    }

    func parsePostfix() throws -> Expr {
        var e = try parsePrimary()
        while true {
            if cur.isPunct("(") && !cur.newlineBefore {
                advance()
                var args: [CallArg] = []
                if !cur.isPunct(")") {
                    repeat {
                        if cur.isPunct(")") { break }
                        var label: String?
                        if cur.kind == .ident && peekTok(1).isPunct(":") {
                            label = advance().text
                            advance()
                        }
                        args.append(CallArg(label: label, value: try parseExpr()))
                    } while acceptPunct(",")
                }
                let close = try expectPunct(")")
                e = Expr(.call(e, args), e.range.union(close.range))
            } else if cur.isPunct("[") && !cur.newlineBefore {
                advance()
                let idx = try parseExpr()
                let close = try expectPunct("]")
                e = Expr(.index(e, idx), e.range.union(close.range))
            } else if cur.isPunct(".") {
                advance()
                if cur.kind == .ident {
                    let n = advance()
                    e = Expr(.field(e, n.text), e.range.union(n.range))
                } else if cur.kind == .int && !cur.text.hasPrefix("0x") {
                    let n = advance()
                    e = Expr(.field(e, n.text), e.range.union(n.range))
                } else {
                    throw fail("expected a field name after '.'")
                }
            } else if cur.isKeyword("as") {
                advance()
                let ty = try parseType()
                e = Expr(.cast(e, ty), e.range.union(ty.range))
            } else {
                break
            }
        }
        return e
    }

    func parsePrimary() throws -> Expr {
        let t = cur
        switch t.kind {
        case .int: advance(); return Expr(.intLit(t.intValue), t.range)
        case .float: advance(); return Expr(.floatLit(t.floatValue), t.range)
        case .string: advance(); return Expr(.stringLit(t.stringValue), t.range)
        case .ident: advance(); return Expr(.ident(t.text), t.range)
        case .keyword:
            switch t.text {
            case "true": advance(); return Expr(.boolLit(true), t.range)
            case "false": advance(); return Expr(.boolLit(false), t.range)
            case "if": return try parseIf()
            case "match": return try parseMatch()
            case "while":
                advance()
                let c = try parseExpr()
                let b = try parseBlock()
                return Expr(.whileLoop(cond: c, body: b), t.range.union(b.range))
            case "for": return try parseFor()
            case "return":
                advance()
                if cur.isPunct("}") || cur.isPunct(";") || cur.newlineBefore || cur.kind == .eof {
                    return Expr(.returnExpr(nil), t.range)
                }
                let v = try parseExpr()
                return Expr(.returnExpr(v), t.range.union(v.range))
            case "break": advance(); return Expr(.breakExpr, t.range)
            case "continue": advance(); return Expr(.continueExpr, t.range)
            default: break
            }
        case .punct:
            if t.text == "(" { return try parseParenOrTuple() }
            if t.text == "[" {
                advance()
                var elems: [Expr] = []
                if !cur.isPunct("]") {
                    repeat {
                        if cur.isPunct("]") { break }
                        elems.append(try parseExpr())
                    } while acceptPunct(",")
                }
                let close = try expectPunct("]")
                return Expr(.array(elems), t.range.union(close.range))
            }
            if t.text == "{" {
                if looksLikeClosure() { return try parseClosure() }
                let b = try parseBlock()
                return Expr(.block(b), b.range)
            }
        default: break
        }
        throw fail("expected an expression")
    }

    func parseParenOrTuple() throws -> Expr {
        let open = advance()
        if cur.isPunct(")") {
            let close = advance()
            return Expr(.tuple([]), open.range.union(close.range))
        }
        let first = try parseExpr()
        if cur.isPunct(",") {
            var elems = [first]
            while acceptPunct(",") {
                if cur.isPunct(")") { break }
                elems.append(try parseExpr())
            }
            let close = try expectPunct(")")
            return Expr(.tuple(elems), open.range.union(close.range))
        }
        try expectPunct(")")
        return first
    }

    func parseIf() throws -> Expr {
        let kw = advance()
        let cond = try parseExpr()
        let then = try parseBlock()
        var els: Expr?
        var end = then.range
        if cur.isKeyword("else") {
            advance()
            if cur.isKeyword("if") {
                let e = try parseIf()
                els = e
                end = e.range
            } else {
                let b = try parseBlock()
                els = Expr(.block(b), b.range)
                end = b.range
            }
        }
        return Expr(.ifExpr(cond: cond, then: then, else: els), kw.range.union(end))
    }

    func parseFor() throws -> Expr {
        let kw = advance()
        let n = try expectIdent("a loop variable name")
        try expectKeyword("in")
        let r = try parseExpr()
        guard case .range(let lo, let hi) = r.kind else {
            report("expected a range such as 0..10 after 'in'", r.range)
            throw ParseError()
        }
        let body = try parseBlock()
        return Expr(.forLoop(name: n.text, lo: lo, hi: hi, body: body, info: VarInfoBox()),
                    kw.range.union(body.range))
    }

    // MARK: closures

    func looksLikeClosure() -> Bool {
        // cur is '{'
        let a = peekTok(1)
        if a.kind == .ident {
            var i = 1
            while peekTok(i).kind == .ident && (peekTok(i + 1).isPunct(",") || peekTok(i + 1).isKeyword("in")) {
                if peekTok(i + 1).isKeyword("in") { return true }
                i += 2
            }
            return false
        }
        if a.isPunct("(") {
            var depth = 0
            var i = 1
            while true {
                let t = peekTok(i)
                if t.kind == .eof { return false }
                if t.isPunct("(") { depth += 1 }
                else if t.isPunct(")") {
                    depth -= 1
                    if depth == 0 {
                        let n = peekTok(i + 1)
                        return n.isKeyword("in") || n.isPunct("->")
                    }
                }
                i += 1
            }
        }
        return false
    }

    func parseClosure() throws -> Expr {
        let open = advance()
        var params: [ClosureParam] = []
        var ret: TypeExpr?
        if cur.isPunct("(") {
            advance()
            if !cur.isPunct(")") {
                repeat {
                    let n = try expectIdent("a parameter name")
                    var ty: TypeExpr?
                    var r = n.range
                    if acceptPunct(":") { let t = try parseType(); ty = t; r = r.union(t.range) }
                    params.append(ClosureParam(name: n.text, type: ty, range: r, info: nil))
                } while acceptPunct(",")
            }
            try expectPunct(")")
            if acceptPunct("->") { ret = try parseType() }
        } else {
            repeat {
                let n = try expectIdent("a parameter name")
                params.append(ClosureParam(name: n.text, type: nil, range: n.range, info: nil))
            } while acceptPunct(",")
        }
        try expectKeyword("in")
        let body = try parseBlockBody(open: open)
        return Expr(.closure(params: params, ret: ret, body: body), body.range)
    }

    // MARK: match

    func parseMatch() throws -> Expr {
        let kw = advance()
        let scrut = try parseExpr()
        let open = try expectPunct("{")
        var arms: [MatchArm] = []
        var end = open.range
        while true {
            if cur.kind == .eof { report("expected '}' to close this match", open.range); break }
            if cur.isPunct("}") { end = advance().range; break }
            if acceptPunct(",") { continue }
            let armStart = p
            do {
                let pat = try parsePattern()
                var guardExpr: Expr?
                if cur.isKeyword("if") { advance(); guardExpr = try parseExpr() }
                try expectPunct("=>")
                let body = try parseExpr()
                arms.append(MatchArm(pattern: pat, guardExpr: guardExpr, body: body))
                if acceptPunct(",") { continue }
                if cur.isPunct("}") || body.isBlockLike || cur.newlineBefore { continue }
                throw fail("expected ',' or a new line after this match arm")
            } catch {
                syncArm()
                // an error must always consume something, or the loop would never end
                if p == armStart && !cur.isPunct("}") && cur.kind != .eof { advance() }
            }
        }
        return Expr(.match(scrut, arms), kw.range.union(end))
    }

    /// Skips to the end of a broken match arm: after the next comma outside brackets, or up to the closing brace.
    func syncArm() {
        var depth = 0
        while cur.kind != .eof {
            if cur.isPunct("{") || cur.isPunct("(") || cur.isPunct("[") { depth += 1 }
            else if cur.isPunct("}") {
                if depth == 0 { return }
                depth -= 1
            } else if cur.isPunct(")") || cur.isPunct("]") {
                // a stray closer at depth 0 belongs to nothing: skip it
                if depth > 0 { depth -= 1 }
            } else if cur.isPunct(",") && depth == 0 { advance(); return }
            advance()
        }
    }

    // MARK: patterns

    func parsePattern() throws -> Pattern {
        var alts = [try parsePatternAtom()]
        while cur.isPunct("|") {
            advance()
            alts.append(try parsePatternAtom())
        }
        if alts.count == 1 { return alts[0] }
        return Pattern(.or(alts), alts[0].range.union(alts[alts.count - 1].range))
    }

    func parsePatternAtom() throws -> Pattern {
        let t = cur
        switch t.kind {
        case .int: advance(); return Pattern(.intLit(t.intValue), t.range)
        case .float: advance(); return Pattern(.floatLit(t.floatValue), t.range)
        case .string: advance(); return Pattern(.stringLit(t.stringValue), t.range)
        case .keyword:
            if t.text == "true" { advance(); return Pattern(.boolLit(true), t.range) }
            if t.text == "false" { advance(); return Pattern(.boolLit(false), t.range) }
        case .ident:
            if t.text == "_" { advance(); return Pattern(.wildcard, t.range) }
            advance()
            var qualifier: String?
            var name = t.text
            var end = t.range
            if cur.isPunct(".") && peekTok(1).kind == .ident {
                advance()
                let n = advance()
                qualifier = name
                name = n.text
                end = n.range
            }
            if cur.isPunct("(") && !cur.newlineBefore {
                advance()
                var args: [PatArg] = []
                if !cur.isPunct(")") {
                    repeat {
                        if cur.isPunct(")") { break }
                        var label: String?
                        if cur.kind == .ident && peekTok(1).isPunct(":") {
                            label = advance().text
                            advance()
                        }
                        args.append(PatArg(label: label, pattern: try parsePattern()))
                    } while acceptPunct(",")
                }
                let close = try expectPunct(")")
                return Pattern(.ctor(qualifier: qualifier, name: name, args: args), t.range.union(close.range))
            }
            if qualifier != nil {
                return Pattern(.ctor(qualifier: qualifier, name: name, args: []), t.range.union(end))
            }
            return Pattern(.binding(name), t.range)
        case .punct:
            if t.text == "-" && (peekTok(1).kind == .int || peekTok(1).kind == .float) {
                advance()
                let n = advance()
                let r = t.range.union(n.range)
                if n.kind == .int { return Pattern(.intLit(0 &- n.intValue), r) }
                return Pattern(.floatLit(-n.floatValue), r)
            }
            if t.text == "(" {
                advance()
                var elems: [Pattern] = []
                var sawComma = false
                if !cur.isPunct(")") {
                    elems.append(try parsePattern())
                    while acceptPunct(",") {
                        sawComma = true
                        if cur.isPunct(")") { break }
                        elems.append(try parsePattern())
                    }
                }
                let close = try expectPunct(")")
                if elems.count == 1 && !sawComma { return elems[0] }
                return Pattern(.tuple(elems), t.range.union(close.range))
            }
        default: break
        }
        throw fail("expected a pattern")
    }
}
