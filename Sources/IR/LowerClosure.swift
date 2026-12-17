import Foundation

// Closures, function values and globals.
//
// A function value is a heap record { function index, captures... }. Its function takes the record as an
// extra first parameter. Immutable variables are captured by value. A `var` that some closure captures
// lives in a one-slot box, and both the closure and the enclosing code hold the box, so they share it.
// That matches the interpreter, where each `let`/`var` execution creates a fresh variable.

// MARK: analysis

/// The outer local variables a closure expression refers to, ordered by id.
func freeLocals(of closure: Expr) -> [VarInfo] {
    guard case .closure(let params, _, let body) = closure.kind else { return [] }
    var declared = Set<Int>()
    var refs: [Int: VarInfo] = [:]
    func pat(_ p: Pattern) {
        if case .binding(let i)? = p.resolution { declared.insert(i.id) }
        switch p.kind {
        case .tuple(let ps), .or(let ps): ps.forEach(pat)
        case .ctor(_, _, let args): args.forEach { pat($0.pattern) }
        default: break
        }
    }
    func lets(_ b: Block) {
        for s in b.stmts { if case .letStmt(_, _, _, _, _, let box) = s, let i = box.info { declared.insert(i.id) } }
    }
    func visit(_ e: Expr) {
        if case .local(let i)? = e.resolution { refs[i.id] = i }
        switch e.kind {
        case .ifExpr(_, let t, _): lets(t)
        case .block(let b): lets(b)
        case .whileLoop(_, let b): lets(b)
        case .forLoop(_, _, _, let b, let box): lets(b); if let i = box.info { declared.insert(i.id) }
        case .closure(let ps, _, let b): ps.forEach { if let i = $0.info { declared.insert(i.id) } }; lets(b)
        case .match(_, let arms): arms.forEach { pat($0.pattern) }
        default: break
        }
    }
    for p in params { if let i = p.info { declared.insert(i.id) } }
    lets(body)
    forEachInBlock(body) { walkExpr($0, visit) }
    return refs.filter { !declared.contains($0.key) }.values.sorted { $0.id < $1.id }
}

/// Ids of mutable variables that some closure captures. They need a shared box.
func boxedVariables(_ roots: [Expr]) -> Set<Int> {
    var out = Set<Int>()
    for r in roots {
        walkExpr(r) { e in
            if case .closure = e.kind { for v in freeLocals(of: e) where v.mutable { out.insert(v.id) } }
        }
    }
    return out
}

func exprsOf(_ b: Block) -> [Expr] {
    var out: [Expr] = []
    forEachInBlock(b) { out.append($0) }
    return out
}

// MARK: module-level helpers

extension Lowerer {
    func boxLayout(_ t: IRType) -> Int { layoutIndex("box.\(t)", [t]) }

    func freshName(_ base: String) -> String {
        uniqueCounter += 1
        return "\(base)$\(uniqueCounter)"
    }

    /// A layout that is never shared with another one of the same shape.
    func uniqueLayout(_ base: String, _ slots: [IRType]) -> Int {
        module.layouts.append(IRLayout(name: freshName(base), slots: slots))
        return module.layouts.count - 1
    }

    /// A function that takes a closure record plus the target's parameters and calls the target.
    func functionWrapper(_ target: Int) -> Int {
        let key = "fn#\(target)"
        if let w = wrappers[key] { return w }
        let sig = module.functions[target].sig
        let full = IRSig(params: [.ref] + sig.params, ret: sig.ret)
        let b = FunctionBuilder(name: "wrap$" + module.functions[target].name, sig: full)
        let ps = b.params(of: 0)
        let r = b.emit(.call, Array(ps.dropFirst()), result: sig.ret, attr: target)
        b.ret(r)
        module.functions.append(b.finish())
        wrappers[key] = module.functions.count - 1
        return module.functions.count - 1
    }

    /// A function value for an enum case with a payload, such as the `Some` in `map(Some)`.
    func caseWrapper(_ en: String, _ ta: [Type], _ idx: Int) throws -> Int {
        let key = "case#\(en)<\(ta.map { "\($0)" }.joined(separator: ","))>#\(idx)"
        if let w = wrappers[key] { return w }
        let (_, payload) = try enumCaseLayout(en, ta, idx)
        let params = payload.compactMap(irType)
        let b = FunctionBuilder(name: "case$\(en)$\(idx)", sig: IRSig(params: [.ref] + params, ret: .ref))
        let ctx = FnCtx(self, b, [:], .ref)
        var k = 1
        var vals: [IRValue?] = []
        for t in payload {
            if irType(t) != nil { vals.append(b.params(of: 0)[k]); k += 1 } else { vals.append(nil) }
        }
        b.ret(try ctx.makeCase(en, ta, idx, vals))
        module.functions.append(b.finish())
        wrappers[key] = module.functions.count - 1
        return module.functions.count - 1
    }

    /// Creates `__init_globals`, which evaluates every global initialiser in declaration order.
    func lowerGlobalInit(_ decls: [GlobalDecl]) throws {
        let b = FunctionBuilder(name: "__init_globals", sig: IRSig(params: [], ret: nil))
        let ctx = FnCtx(self, b, [:], nil)
        ctx.boxed = boxedVariables(decls.map { $0.value })
        for g in decls {
            let i = globalIndex[g.name]!
            let kind = module.globals[i]
            let v = try ctx.expr(g.value)
            ctx.rt("global_set_\(kind)", [b.i(Int64(i)), v ?? ctx.zero(kind)])
            ctx.rt("global_init", [b.i(Int64(i))])
        }
        b.ret(nil)
        module.functions.append(b.finish())
    }
}

// MARK: expressions

extension FnCtx {
    /// Binds a local variable, boxing it if a closure shares it.
    func bindLocal(_ info: VarInfo, _ v: IRValue?) {
        guard let v = v else { return }
        note(info)
        if boxed.contains(info.id) {
            let lay = L.boxLayout(b.type(v))
            let o = alloc(lay)
            store(o, lay, 0, v)
            env[info.id] = o
        } else {
            env[info.id] = v
        }
    }

    func readLocal(_ e: Expr, _ info: VarInfo) -> IRValue? {
        guard let v = env[info.id] else { return nil }
        guard boxed.contains(info.id), let t = ir(ty(e)) else { return v }
        return load(v, L.boxLayout(t), 0, ty(e))
    }

    /// Performs the assignment and returns true if the target is a captured local.
    func assignBoxed(_ info: VarInfo, _ target: Expr, _ op: BinaryOp?, _ value: Expr) throws -> Bool {
        guard boxed.contains(info.id), let box = env[info.id], let t = ir(ty(target)) else { return false }
        let lay = L.boxLayout(t)
        let old = op == nil ? nil : load(box, lay, 0, ty(target))
        var v = try expr(value)
        if let op = op, let old = old, let rhs = v { v = try arith(op, old, rhs, ty(target)) }
        store(box, lay, 0, v)
        return true
    }

    func closureExpr(_ e: Expr) throws -> IRValue? {
        guard case .closure(let params, _, let body) = e.kind, case .fn(let pts, let rty) = ty(e) else {
            throw LowerError("bad closure")
        }
        let free = freeLocals(of: e).filter { env[$0.id] != nil }
        let capTypes = free.map { b.type(env[$0.id]!) }
        let layout = L.uniqueLayout("closure", [.i64] + capTypes)
        let ptypes = pts.compactMap(ir)
        let retIR = ir(rty)
        let name = L.freshName("closure")
        let index = L.module.functions.count
        let full = IRSig(params: [.ref] + ptypes, ret: retIR)
        L.module.functions.append(IRFunction(name: name, sig: full))
        let fb = FunctionBuilder(name: name, sig: full)
        let ctx = FnCtx(L, fb, subst, retIR)
        ctx.boxed = boxed
        let ps = fb.params(of: 0)
        for (k, v) in free.enumerated() {
            ctx.env[v.id] = fb.emit(.load, [ps[0]], result: capTypes[k], attr: k + 1, layout: layout)!
            ctx.note(v)
        }
        var k = 1
        for (p, t) in zip(params, pts) where ir(t) != nil {
            if let info = p.info { ctx.bindLocal(info, ps[k]) }
            k += 1
        }
        let r = try ctx.block(body)
        fb.ret(ctx.coerce(r, retIR))
        L.module.functions[index] = fb.finish()

        let o = alloc(layout)
        store(o, layout, 0, b.i(Int64(index)))
        for (k, v) in free.enumerated() { store(o, layout, k + 1, env[v.id]) }
        return o
    }

    private func closureRecord(_ fnIndex: Int) -> IRValue {
        let lay = L.layoutIndex("closure.plain", [.i64])
        let o = alloc(lay)
        store(o, lay, 0, b.i(Int64(fnIndex)))
        return o
    }

    /// A named function used as a value.
    func functionValue(_ e: Expr, _ name: String) throws -> IRValue? {
        guard let info = L.prog.fns[name], !info.isBuiltin else { throw LowerError("function \(name) cannot be used as a value") }
        let target = try L.instance(info, e.typeArgs.map { $0.substituting(subst) })
        return closureRecord(L.functionWrapper(target))
    }

    func caseFunctionValue(_ e: Expr, _ en: String, _ idx: Int) throws -> IRValue? {
        guard case .fn(_, let r) = ty(e), case .adt(_, let ta) = r else { throw LowerError("bad enum case value") }
        return closureRecord(try L.caseWrapper(en, ta, idx))
    }

    func indirectCall(_ e: Expr, _ callee: Expr, _ args: [CallArg]) throws -> IRValue? {
        guard case .fn(let pts, let r) = ty(callee) else { throw LowerError("call of a non-function") }
        let c = try expr(callee)!
        var vals = [c]
        for a in args { if let v = try expr(a.value) { vals.append(v) } }
        let sig = L.module.sigIndex(IRSig(params: pts.compactMap(ir), ret: ir(r)))
        return b.emit(.callIndirect, vals, result: ir(r), attr: sig)
    }

    // MARK: globals

    func globalRead(_ e: Expr, _ name: String) -> IRValue? {
        let i = L.globalIndex[name]!
        let kind = L.module.globals[i]
        let r = rt("global_get_\(kind)", [b.i(Int64(i))], kind)
        return ir(ty(e)) == nil ? nil : r
    }

    func globalAssign(_ name: String, _ target: Expr, _ op: BinaryOp?, _ value: Expr) throws {
        let i = L.globalIndex[name]!
        let kind = L.module.globals[i]
        var old: IRValue?
        if op == nil { rt("global_check", [b.i(Int64(i))]) } else { old = rt("global_get_\(kind)", [b.i(Int64(i))], kind) }
        var v = try expr(value)
        if let op = op, let o = old, let rhs = v { v = try arith(op, o, rhs, ty(target)) }
        rt("global_set_\(kind)", [b.i(Int64(i)), v ?? zero(kind)])
    }
}
