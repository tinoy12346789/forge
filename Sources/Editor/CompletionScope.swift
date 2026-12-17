import Foundation

/// A name that is visible at some position inside a function.
struct ScopeVar {
    var name: String
    var type: Type?
    var isParam: Bool
}

/// Finds which local names are visible at a byte offset by walking the syntax tree down to that position.
struct ScopeWalker {
    let offset: Int
    private(set) var vars: [ScopeVar] = []

    init(offset: Int) { self.offset = offset }

    static func contains(_ r: SourceRange, _ o: Int) -> Bool { r.start <= o && o <= r.end }
    private func inside(_ r: SourceRange) -> Bool { ScopeWalker.contains(r, offset) }

    /// The function whose text contains the offset.
    static func enclosingFn(_ module: Module, _ offset: Int) -> FnDecl? {
        for case .fn(let d) in module.items where contains(d.range, offset) { return d }
        return nil
    }

    mutating func walkFn(_ d: FnDecl, info: FnInfo? = nil) {
        for (i, p) in d.params.enumerated() {
            vars.append(ScopeVar(name: p.name, type: i < d.paramInfos.count ? d.paramInfos[i].type : (info.flatMap { i < $0.params.count ? $0.params[i] : nil }), isParam: true))
        }
        walkBlock(d.body)
    }

    private mutating func walkBlock(_ b: Block) {
        for s in b.stmts {
            switch s {
            case .letStmt(let name, _, _, let value, let range, let box):
                if inside(range) { descend(value); return }
                if offset < range.start { return }
                vars.append(ScopeVar(name: name, type: box.info?.type, isParam: false))
            case .expr(let e):
                if inside(e.range) { descend(e); return }
                if offset < e.range.start { return }
            }
        }
        if let t = b.tail, inside(t.range) { descend(t) }
    }

    private mutating func bindings(_ p: Pattern) {
        switch p.kind {
        case .binding(let n):
            if case .binding(let vi)? = p.resolution { vars.append(ScopeVar(name: n, type: vi.type, isParam: false)) }
            else if p.resolution == nil { vars.append(ScopeVar(name: n, type: nil, isParam: false)) }
        case .tuple(let ps): ps.forEach { bindings($0) }
        case .ctor(_, _, let args): args.forEach { bindings($0.pattern) }
        case .or(let ps): if let f = ps.first { bindings(f) }
        default: break
        }
    }

    private mutating func descend(_ e: Expr) {
        switch e.kind {
        case .ifExpr(let cond, let then, let els):
            if inside(cond.range) { descend(cond) }
            else if inside(then.range) { walkBlock(then) }
            else if let el = els, inside(el.range) { descend(el) }
        case .block(let b): walkBlock(b)
        case .whileLoop(let c, let b):
            if inside(c.range) { descend(c) } else if inside(b.range) { walkBlock(b) }
        case .forLoop(let name, let lo, let hi, let body, let box):
            if inside(lo.range) { descend(lo) }
            else if inside(hi.range) { descend(hi) }
            else if inside(body.range) {
                vars.append(ScopeVar(name: name, type: box.info?.type ?? .int, isParam: false))
                walkBlock(body)
            }
        case .closure(let params, _, let body):
            if inside(body.range) {
                for p in params { vars.append(ScopeVar(name: p.name, type: p.info?.type, isParam: true)) }
                walkBlock(body)
            }
        case .match(let scrut, let arms):
            if inside(scrut.range) { descend(scrut); return }
            for a in arms where inside(a.body.range) || (a.guardExpr.map { inside($0.range) } ?? false) {
                bindings(a.pattern)
                if let g = a.guardExpr, inside(g.range) { descend(g) } else { descend(a.body) }
                return
            }
        default:
            var next: Expr?
            forEachChild(e) { c in if next == nil && inside(c.range) { next = c } }
            if let n = next { descend(n) }
        }
    }
}
