import Foundation

// Memory layouts and lowering of tuples, structs, enums, field access and `match`.
//
// Every tuple, struct and enum value is a reference to a heap record. An enum value is a record of its
// case: slot 0 is the case index, the payload follows. Each case of each generic instance has its own layout.

extension Lowerer {
    func slotType(_ t: Type) -> IRType { irType(t) ?? .i64 }

    func layoutIndex(_ name: String, _ slots: [IRType]) -> Int {
        if let i = module.layouts.firstIndex(where: { $0.name == name }) { return i }
        module.layouts.append(IRLayout(name: name, slots: slots))
        return module.layouts.count - 1
    }

    private func key(_ ts: [Type]) -> String { ts.map { "\($0)" }.joined(separator: ",") }

    func tupleLayout(_ ts: [Type]) -> Int { layoutIndex("tuple(\(key(ts)))", ts.map(slotType)) }

    func structLayout(_ name: String, _ targs: [Type]) throws -> (layout: Int, fields: [Type]) {
        guard let s = prog.structs[name] else { throw LowerError("unknown struct \(name)") }
        var m: [String: Type] = [:]
        for (n, t) in zip(s.typeParams, targs) { m[n] = t }
        let fields = s.fields.map { $0.type.substituting(m) }
        return (layoutIndex("\(name)<\(key(targs))>", fields.map(slotType)), fields)
    }

    func enumCaseLayout(_ name: String, _ targs: [Type], _ idx: Int) throws -> (layout: Int, payload: [Type]) {
        guard let en = prog.enums[name] else { throw LowerError("unknown enum \(name)") }
        var m: [String: Type] = [:]
        for (n, t) in zip(en.typeParams, targs) { m[n] = t }
        let payload = en.cases[idx].payload.map { $0.substituting(m) }
        return (layoutIndex("\(name)<\(key(targs))>#\(idx)", [.i64] + payload.map(slotType)), payload)
    }
}

extension FnCtx {
    func alloc(_ layout: Int) -> IRValue { b.emit(.alloc, result: .ref, attr: layout)! }

    func store(_ obj: IRValue, _ layout: Int, _ slot: Int, _ v: IRValue?) {
        b.emit(.store, [obj, v ?? zero(L.module.layouts[layout].slots[slot])], attr: slot, layout: layout)
    }

    func load(_ obj: IRValue, _ layout: Int, _ slot: Int, _ t: Type) -> IRValue? {
        guard let it = ir(t) else { return nil }
        return b.emit(.load, [obj], result: it, attr: slot, layout: layout)
    }

    private func targs(_ t: Type) -> [Type] {
        if case .adt(_, let a) = t { return a }
        return []
    }

    /// A new enum value of one case. `payload` values are already evaluated.
    func makeCase(_ enumName: String, _ ta: [Type], _ idx: Int, _ payload: [IRValue?]) throws -> IRValue {
        let (lay, _) = try L.enumCaseLayout(enumName, ta, idx)
        let o = alloc(lay)
        store(o, lay, 0, b.i(Int64(idx)))
        for (i, v) in payload.enumerated() { store(o, lay, i + 1, v) }
        return o
    }

    func tupleExpr(_ e: Expr, _ es: [Expr]) throws -> IRValue? {
        let vals = try es.map { try expr($0) }
        let lay = L.tupleLayout(es.map { ty($0) })
        let o = alloc(lay)
        for (i, v) in vals.enumerated() { store(o, lay, i, v) }
        return o
    }

    func structCtor(_ e: Expr, _ name: String, _ args: [CallArg]) throws -> IRValue? {
        guard case .adt(_, let ta) = ty(e) else { throw LowerError("bad struct type") }
        let (lay, _) = try L.structLayout(name, ta)
        let s = L.prog.structs[name]!
        var vals: [(Int, IRValue?)] = []
        for a in args {
            guard let l = a.label, let i = s.fieldIndex(l) else { throw LowerError("bad struct argument") }
            vals.append((i, try expr(a.value)))
        }
        let o = alloc(lay)
        for (i, v) in vals { store(o, lay, i, v) }
        return o
    }

    func enumCall(_ e: Expr, _ en: String, _ idx: Int, _ args: [CallArg]) throws -> IRValue? {
        let vals = try args.map { try expr($0.value) }
        return try makeCase(en, targs(ty(e)), idx, vals)
    }

    /// Slot and type of a field of a struct or tuple.
    private func fieldSlot(_ base: Expr, _ name: String) throws -> (layout: Int, slot: Int, type: Type) {
        switch ty(base) {
        case .adt(let sn, let ta):
            let (lay, fields) = try L.structLayout(sn, ta)
            guard let i = L.prog.structs[sn]?.fieldIndex(name) else { throw LowerError("no field \(name)") }
            return (lay, i, fields[i])
        case .tuple(let ts):
            guard let i = Int(name), i >= 0, i < ts.count else { throw LowerError("bad tuple index \(name)") }
            return (L.tupleLayout(ts), i, ts[i])
        default:
            throw LowerError("field access on \(ty(base))")
        }
    }

    func fieldExpr(_ e: Expr, _ base: Expr, _ name: String) throws -> IRValue? {
        if case .enumCase(let en, let idx)? = e.resolution {
            guard case .adt = ty(e) else { return try caseFunctionValue(e, en, idx) }
            return try makeCase(en, targs(ty(e)), idx, [])
        }
        let o = try expr(base)!
        let (lay, slot, t) = try fieldSlot(base, name)
        return load(o, lay, slot, t)
    }

    func fieldAssign(_ base: Expr, _ name: String, _ op: BinaryOp?, _ value: Expr) throws {
        let o = try expr(base)!
        let (lay, slot, t) = try fieldSlot(base, name)
        let old = op == nil ? nil : load(o, lay, slot, t)
        var v = try expr(value)
        if let op = op, let old = old, let rhs = v { v = try arith(op, old, rhs, t) }
        store(o, lay, slot, v)
    }

    // MARK: match

    func matchExpr(_ e: Expr, _ scrut: Expr, _ arms: [MatchArm]) throws -> IRValue? {
        let v = try expr(scrut)
        var roots: [Expr] = []
        for a in arms { if let g = a.guardExpr { roots.append(g) }; roots.append(a.body) }
        let ids = assigned(roots)
        let types = ids.map { b.type(env[$0]!) }
        let rt = ir(ty(e))
        let merge = b.newBlock((rt.map { [$0] } ?? []) + types)
        let saved = env
        for arm in arms {
            let next = b.newBlock(types)
            try pattern(arm.pattern, v, fail: next.block, ids: ids)
            if let g = arm.guardExpr {
                let gv = try expr(g)!
                let ok = b.newBlock([])
                b.condBr(gv, ok.block, [], next.block, carry(ids))
                b.current = ok.block
            }
            let r = try expr(arm.body)
            var args: [IRValue] = []
            if let rt = rt { args.append(coerce(r, rt)!) }
            b.br(merge.block, args + carry(ids))
            b.current = next.block
            env = saved
            install(ids, next.params[...])
        }
        b.trap(.internalError("no match arm"))
        b.current = merge.block
        env = saved
        install(ids, merge.params.dropFirst(rt == nil ? 0 : 1))
        return rt == nil ? nil : merge.params[0]
    }

    /// Tests `v` against `p`, jumping to `fail` on a mismatch, and binds the pattern's variables.
    private func pattern(_ p: Pattern, _ v: IRValue?, fail: BlockID, ids: [Int]) throws {
        func test(_ cond: IRValue) {
            let ok = b.newBlock([])
            b.condBr(cond, ok.block, [], fail, carry(ids))
            b.current = ok.block
        }
        let pt = p.ty.substituting(subst)
        if case .enumCase(let en, let idx)? = p.resolution {
            guard let v = v else { throw LowerError("enum pattern without a value") }
            var args: [PatArg] = []
            if case .ctor(_, _, let a) = p.kind { args = a }
            let ta = targs(pt)
            let (lay, payload) = try L.enumCaseLayout(en, ta, idx)
            let tagLay = try L.enumCaseLayout(en, ta, 0).layout
            let tag = b.emit(.load, [v], result: .i64, attr: 0, layout: tagLay)!
            test(b.bin(.ieq, tag, b.i(Int64(idx))))
            for (i, a) in args.enumerated() where i < payload.count {
                try pattern(a.pattern, load(v, lay, i + 1, payload[i]), fail: fail, ids: ids)
            }
            return
        }
        if case .structPattern(let sn)? = p.resolution {
            guard let v = v, case .ctor(_, _, let args) = p.kind else { throw LowerError("bad struct pattern") }
            let (lay, fields) = try L.structLayout(sn, targs(pt))
            for a in args {
                guard let l = a.label, let i = L.prog.structs[sn]?.fieldIndex(l) else { continue }
                try pattern(a.pattern, load(v, lay, i, fields[i]), fail: fail, ids: ids)
            }
            return
        }
        switch p.kind {
        case .wildcard: return
        case .binding:
            if case .binding(let info)? = p.resolution, let v = v { env[info.id] = v; note(info) }
        case .intLit(let x): test(b.bin(.ieq, v!, b.i(x)))
        case .floatLit(let x): test(b.bin(.feq, v!, b.f(x)))
        case .boolLit(let x): test(b.bin(.beq, v!, b.b(x)))
        case .stringLit(let s): test(rt("str_eq", [v!, stringLit(s)], .bool)!)
        case .tuple(let ps):
            guard case .tuple(let ts) = pt, let v = v else { throw LowerError("bad tuple pattern") }
            let lay = L.tupleLayout(ts)
            for (i, sub) in ps.enumerated() { try pattern(sub, load(v, lay, i, ts[i]), fail: fail, ids: ids) }
        case .or(let alts):
            try orPattern(alts, v, fail: fail, ids: ids)
        default:
            throw LowerError("lowering does not support this pattern yet")
        }
    }

    private func bindings(_ p: Pattern, _ out: inout [VarInfo]) {
        if case .binding(let info)? = p.resolution, !out.contains(where: { $0 === info }) { out.append(info) }
        switch p.kind {
        case .tuple(let ps), .or(let ps): ps.forEach { bindings($0, &out) }
        case .ctor(_, _, let args): args.forEach { bindings($0.pattern, &out) }
        default: break
        }
    }

    /// Each alternative that matches jumps to a shared block that takes the bound variables as parameters.
    private func orPattern(_ alts: [Pattern], _ v: IRValue?, fail: BlockID, ids: [Int]) throws {
        var infos: [VarInfo] = []
        bindings(alts[0], &infos)
        infos = infos.filter { ir($0.type.substituting(subst)) != nil }
        let types = infos.map { ir($0.type.substituting(subst))! }
        let done = b.newBlock(types)
        for (k, alt) in alts.enumerated() {
            let last = k == alts.count - 1
            let miss = last ? nil : b.newBlock([])
            let saved = env
            // Failures inside a non-final alternative fall through to the next one.
            if let miss = miss {
                try pattern(alt, v, fail: miss.block, ids: [])
            } else {
                try pattern(alt, v, fail: fail, ids: ids)
            }
            b.br(done.block, infos.map { env[$0.id]! })
            env = saved
            if let miss = miss { b.current = miss.block }
        }
        b.current = done.block
        for (info, p) in zip(infos, done.params) { env[info.id] = p; note(info) }
    }
}
