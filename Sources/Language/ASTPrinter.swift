import Foundation

/// Compact S-expression rendering of the syntax tree. Used by tests and for debugging.
enum ASTPrinter {
    static func type(_ t: TypeExpr) -> String {
        switch t.kind {
        case .named(let n, let a): return a.isEmpty ? n : "\(n)<\(a.map(type).joined(separator: ","))>"
        case .array(let e): return "[\(type(e))]"
        case .tuple(let es): return "(\(es.map(type).joined(separator: ",")))"
        case .fn(let ps, let r): return "(\(ps.map(type).joined(separator: ",")))->\(type(r))"
        }
    }

    static func pattern(_ p: Pattern) -> String {
        switch p.kind {
        case .wildcard: return "_"
        case .binding(let n): return n
        case .intLit(let v): return "\(v)"
        case .floatLit(let v): return "\(v)"
        case .boolLit(let v): return "\(v)"
        case .stringLit(let s): return "\"\(s)\""
        case .tuple(let ps): return "(tuple \(ps.map(pattern).joined(separator: " ")))"
        case .ctor(let q, let n, let args):
            let name = q.map { "\($0).\(n)" } ?? n
            let a = args.map { ($0.label.map { "\($0):" } ?? "") + pattern($0.pattern) }
            return "(\(name)\(a.isEmpty ? "" : " " + a.joined(separator: " ")))"
        case .or(let ps): return "(or \(ps.map(pattern).joined(separator: " ")))"
        }
    }

    static func block(_ b: Block) -> String {
        var parts = b.stmts.map(stmt)
        if let t = b.tail { parts.append("=>" + expr(t)) }
        return "{" + parts.joined(separator: " ") + "}"
    }

    static func stmt(_ s: Stmt) -> String {
        switch s {
        case .letStmt(let n, let m, let t, let v, _, _):
            return "(\(m ? "var" : "let") \(n)\(t.map { ":" + type($0) } ?? "") \(expr(v)))"
        case .expr(let e): return expr(e) + ";"
        }
    }

    static func expr(_ e: Expr) -> String {
        switch e.kind {
        case .intLit(let v): return "\(v)"
        case .floatLit(let v): return "\(v)"
        case .boolLit(let v): return "\(v)"
        case .stringLit(let s): return "\"\(s)\""
        case .ident(let n): return n
        case .unary(let op, let x): return "(\(op == .neg ? "neg" : "not") \(expr(x)))"
        case .binary(let op, let a, let b): return "(\(op.rawValue) \(expr(a)) \(expr(b)))"
        case .assign(let t, let op, let v): return "(\(op.map { $0.rawValue }  ?? "")= \(expr(t)) \(expr(v)))"
        case .call(let f, let args):
            let a = args.map { ($0.label.map { "\($0):" } ?? "") + expr($0.value) }
            return "(call \(expr(f))\(a.isEmpty ? "" : " " + a.joined(separator: " ")))"
        case .index(let a, let i): return "(index \(expr(a)) \(expr(i)))"
        case .field(let a, let n): return "(. \(expr(a)) \(n))"
        case .tuple(let es): return "(tuple \(es.map(expr).joined(separator: " ")))"
        case .array(let es): return "[\(es.map(expr).joined(separator: " "))]"
        case .cast(let x, let t): return "(as \(expr(x)) \(type(t)))"
        case .ifExpr(let c, let t, let el):
            return "(if \(expr(c)) \(block(t))\(el.map { " " + expr($0) } ?? ""))"
        case .match(let s, let arms):
            let a = arms.map { arm in
                "[\(pattern(arm.pattern))\(arm.guardExpr.map { " if " + expr($0) } ?? "") => \(expr(arm.body))]"
            }
            return "(match \(expr(s)) \(a.joined(separator: " ")))"
        case .block(let b): return block(b)
        case .closure(let ps, let r, let b):
            let p = ps.map { $0.name + ($0.type.map { ":" + type($0) } ?? "") }
            return "(fn [\(p.joined(separator: " "))]\(r.map { "->" + type($0) } ?? "") \(block(b)))"
        case .range(let a, let b): return "(.. \(expr(a)) \(expr(b)))"
        case .whileLoop(let c, let b): return "(while \(expr(c)) \(block(b)))"
        case .forLoop(let n, let lo, let hi, let b, _): return "(for \(n) \(expr(lo)) \(expr(hi)) \(block(b)))"
        case .returnExpr(let v): return v.map { "(return \(expr($0)))" } ?? "(return)"
        case .breakExpr: return "(break)"
        case .continueExpr: return "(continue)"
        case .error: return "<error>"
        }
    }

    static func item(_ i: Item) -> String {
        switch i {
        case .fn(let f):
            let tp = f.typeParams.isEmpty ? "" : "<\(f.typeParams.joined(separator: ","))>"
            let ps = f.params.map { "\($0.name):\(type($0.type))" }.joined(separator: " ")
            return "(fn \(f.name)\(tp) [\(ps)]\(f.ret.map { "->" + type($0) } ?? "") \(block(f.body)))"
        case .structDecl(let s):
            let tp = s.typeParams.isEmpty ? "" : "<\(s.typeParams.joined(separator: ","))>"
            let fs = s.fields.map { "\($0.mutable ? "var" : "let") \($0.name):\(type($0.type))" }
            return "(struct \(s.name)\(tp) \(fs.joined(separator: " ")))"
        case .enumDecl(let e):
            let tp = e.typeParams.isEmpty ? "" : "<\(e.typeParams.joined(separator: ","))>"
            let cs = e.cases.map { c in c.payload.isEmpty ? c.name : "\(c.name)(\(c.payload.map(type).joined(separator: ",")))" }
            return "(enum \(e.name)\(tp) \(cs.joined(separator: " ")))"
        case .global(let g):
            return "(\(g.mutable ? "var" : "let") \(g.name)\(g.type.map { ":" + type($0) } ?? "") \(expr(g.value)))"
        }
    }

    static func module(_ m: Module) -> String { m.items.map(item).joined(separator: "\n") }
}
