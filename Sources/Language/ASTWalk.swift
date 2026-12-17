import Foundation

func forEachInBlock(_ b: Block, _ f: (Expr) -> Void) {
    for s in b.stmts {
        switch s {
        case .letStmt(_, _, _, let v, _, _): f(v)
        case .expr(let e): f(e)
        }
    }
    if let t = b.tail { f(t) }
}

/// Calls `f` for each direct child expression.
func forEachChild(_ e: Expr, _ f: (Expr) -> Void) {
    switch e.kind {
    case .unary(_, let a): f(a)
    case .binary(_, let a, let b): f(a); f(b)
    case .range(let a, let b): f(a); f(b)
    case .index(let a, let b): f(a); f(b)
    case .assign(let t, _, let v): f(t); f(v)
    case .call(let c, let args): f(c); for a in args { f(a.value) }
    case .field(let a, _): f(a)
    case .cast(let a, _): f(a)
    case .tuple(let es): es.forEach(f)
    case .array(let es): es.forEach(f)
    case .ifExpr(let c, let t, let el): f(c); forEachInBlock(t, f); if let el = el { f(el) }
    case .match(let s, let arms):
        f(s)
        for a in arms { if let g = a.guardExpr { f(g) }; f(a.body) }
    case .block(let b): forEachInBlock(b, f)
    case .closure(_, _, let b): forEachInBlock(b, f)
    case .whileLoop(let c, let b): f(c); forEachInBlock(b, f)
    case .forLoop(_, let lo, let hi, let b, _): f(lo); f(hi); forEachInBlock(b, f)
    case .returnExpr(let v): if let v = v { f(v) }
    default: break
    }
}

/// Pre-order walk over an expression tree.
func walkExpr(_ e: Expr, _ f: (Expr) -> Void) {
    f(e)
    forEachChild(e) { walkExpr($0, f) }
}
