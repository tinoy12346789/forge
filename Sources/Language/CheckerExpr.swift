import Foundation

private func isNumeric(_ t: Type) -> Bool {
    switch t { case .int, .float, .never: return true; default: return false }
}
private func isNumOrString(_ t: Type) -> Bool {
    switch t { case .int, .float, .string, .never: return true; default: return false }
}
private func isPrimitive(_ t: Type) -> Bool {
    switch t { case .int, .float, .bool, .string, .never: return true; default: return false }
}

enum ValueName {
    case local(VarInfo)
    case global(GlobalInfo)
    case fn(FnInfo)
    case enumCase(String, Int)
    case structType(StructInfo)
    case ambiguousCase
    case unknown
}

extension Checker {
    func lookupValue(_ name: String) -> ValueName {
        if let v = lookupLocal(name) { return .local(v) }
        if let g = prog.globals[name] { return .global(g) }
        if let f = prog.fns[name] { return .fn(f) }
        if let c = caseTable[name] { return c.count == 1 ? .enumCase(c[0].enumName, c[0].index) : .ambiguousCase }
        if let s = prog.structs[name] { return .structType(s) }
        return .unknown
    }

    func instantiate(_ info: FnInfo) -> (params: [Type], ret: Type, targs: [Type]) {
        let targs = info.typeParams.map { _ in fresh() }
        var m: [String: Type] = [:]
        for (n, t) in zip(info.typeParams, targs) { m[n] = t }
        return (info.params.map { $0.substituting(m) }, info.ret.substituting(m), targs)
    }

    // MARK: entry points

    @discardableResult
    func infer(_ e: Expr, _ expect: Type? = nil) -> Type {
        let t = inferKind(e, expect)
        e.ty = t
        trackedExprs.append(e)
        return t
    }

    func inferBlock(_ b: Block) -> Type {
        pushScope()
        defer { popScope() }
        var diverges = false
        for s in b.stmts {
            switch s {
            case .letStmt(let name, let mutable, let ann, let value, _, let box):
                let annT = ann.map(resolveType)
                let vt = infer(value, annT)
                var varT = vt
                if let a = annT { unify(a, vt, value.range); varT = a }
                if case .never = resolve(varT), annT == nil { diverges = true; varT = fresh() }
                box.info = declare(name, mutable: mutable, type: varT)
            case .expr(let e):
                if case .never = resolve(infer(e)) { diverges = true }
            }
        }
        if let t = b.tail { return infer(t) }
        return diverges ? .never : .unit
    }

    // MARK: expression kinds

    private func inferKind(_ e: Expr, _ expect: Type?) -> Type {
        switch e.kind {
        case .intLit: return .int
        case .floatLit: return .float
        case .boolLit: return .bool
        case .stringLit: return .string
        case .error: return .never
        case .ident(let name): return inferIdent(e, name)
        case .unary(let op, let x):
            let t = infer(x)
            if op == .neg {
                require(t, "'-'", "Int or Float", x.range, isNumeric)
                return t
            }
            unify(.bool, t, x.range)
            return .bool
        case .binary(let op, let a, let b):
            let lt = infer(a), rt = infer(b)
            return binaryType(op, lt, rt, a.range, b.range)
        case .assign(let target, let op, let value): return inferAssign(target, op, value)
        case .call(let callee, let args): return inferCall(e, callee, args)
        case .index(let a, let i):
            let at = infer(a)
            let it = infer(i)
            unify(.int, it, i.range)
            switch resolve(at) {
            case .array(let el): return el
            case .never: return .never
            case .tv:
                let el = fresh()
                unify(.array(el), at, a.range)
                return el
            default:
                error("can't index into \(show(at)); only arrays can be indexed", a.range)
                return .never
            }
        case .field(let base, let name): return inferField(e, base, name)
        case .tuple(let es):
            if es.isEmpty { return .unit }
            return .tuple(es.map { infer($0) })
        case .array(let es):
            let el = fresh()
            if let ex = expect, case .array(let x) = resolve(ex) { _ = tryUnify(el, x) }
            for x in es { unify(el, infer(x, el), x.range) }
            return .array(el)
        case .cast(let x, let te):
            let target = resolveType(te)
            let from = infer(x)
            require(from, "'as'", "Int or Float", x.range, isNumeric)
            switch target {
            case .int, .float, .never: break
            default: error("can only cast to Int or Float, not \(show(target))", te.range)
            }
            return target
        case .ifExpr(let cond, let then, let els):
            unify(.bool, infer(cond), cond.range)
            let tt = inferBlock(then)
            guard let els = els else { return .unit }
            let et = infer(els, expect)
            return join(tt, et, els.range)
        case .match(let scrut, let arms): return inferMatch(scrut, arms)
        case .block(let b): return inferBlock(b)
        case .closure(let params, let ret, let body): return inferClosure(e, params, ret, body, expect)
        case .range(let a, let b):
            error("a range can only be used in a 'for' loop", e.range)
            unify(.int, infer(a), a.range)
            unify(.int, infer(b), b.range)
            return .never
        case .whileLoop(let cond, let body):
            unify(.bool, infer(cond), cond.range)
            loopStack[loopStack.count - 1] += 1
            _ = inferBlock(body)
            loopStack[loopStack.count - 1] -= 1
            return .unit
        case .forLoop(let name, let lo, let hi, let body, let box):
            unify(.int, infer(lo), lo.range)
            unify(.int, infer(hi), hi.range)
            pushScope()
            box.info = declare(name, mutable: false, type: .int)
            loopStack[loopStack.count - 1] += 1
            _ = inferBlock(body)
            loopStack[loopStack.count - 1] -= 1
            popScope()
            return .unit
        case .returnExpr(let v):
            guard let ret = retStack.last else {
                error("'return' can only be used inside a function", e.range)
                if let v = v { infer(v) }
                return .never
            }
            if let v = v { unify(ret, infer(v, ret), v.range) } else { unify(ret, .unit, e.range) }
            return .never
        case .breakExpr, .continueExpr:
            if (loopStack.last ?? 0) == 0 { error("'break' and 'continue' can only be used inside a loop", e.range) }
            return .never
        }
    }

    // MARK: names

    private func inferIdent(_ e: Expr, _ name: String) -> Type {
        switch lookupValue(name) {
        case .local(let v):
            e.resolution = .local(v)
            return v.type
        case .global(let g):
            e.resolution = .global(name)
            return g.type
        case .fn(let f):
            if f.isBuiltin {
                error("built-in function '\(name)' can only be called, not used as a value", e.range)
                return .never
            }
            try? guardGenericReturn(f, e.range)
            let inst = instantiate(f)
            e.resolution = .function(name)
            e.typeArgs = inst.targs
            return .fn(inst.params, inst.ret)
        case .enumCase(let en, let idx):
            return caseValue(e, en, idx)
        case .structType:
            error("'\(name)' is a struct; call it with labeled fields, like \(name)(field: value)", e.range)
            return .never
        case .ambiguousCase:
            error("'\(name)' is a case of more than one enum; write Enum.\(name)", e.range)
            return .never
        case .unknown:
            if name == "_" { error("'_' can only be used in patterns", e.range) }
            else { error("unknown name '\(name)'", e.range) }
            return .never
        }
    }

    struct GenericReturnError: Error {}

    func guardGenericReturn(_ f: FnInfo, _ range: SourceRange) throws {
        if !f.isBuiltin, !f.typeParams.isEmpty, f.decl?.ret == nil, !checkedFns.contains(f.name), !checkingFns.contains(f.name) {
            error("add a return type to generic function '\(f.name)' so it can be used here", range)
            throw GenericReturnError()
        }
    }

    private func caseValue(_ e: Expr, _ en: String, _ idx: Int) -> Type {
        let ei = prog.enums[en]!
        let tvs = ei.typeParams.map { _ in fresh() }
        var m: [String: Type] = [:]
        for (n, t) in zip(ei.typeParams, tvs) { m[n] = t }
        e.resolution = .enumCase(enumName: en, caseIndex: idx)
        e.typeArgs = tvs
        let result = Type.adt(en, tvs)
        let payload = ei.cases[idx].payload.map { $0.substituting(m) }
        return payload.isEmpty ? result : .fn(payload, result)
    }

    private func inferField(_ e: Expr, _ base: Expr, _ name: String) -> Type {
        if case .ident(let en) = base.kind, case .unknown = lookupValue(en), let ei = prog.enums[en] {
            guard let idx = ei.caseIndex(name) else {
                error("enum \(en) has no case '\(name)'", e.range)
                return .never
            }
            return caseValue(e, en, idx)
        }
        let bt = infer(base)
        switch resolve(bt) {
        case .never: return .never
        case .tv:
            error("the type of this expression isn't known yet; add a type annotation before using '.\(name)'", base.range)
            return .never
        case .adt(let n, let args):
            if let s = prog.structs[n] {
                guard let i = s.fieldIndex(name) else {
                    error("\(n) has no field '\(name)'", e.range)
                    return .never
                }
                var m: [String: Type] = [:]
                for (p, a) in zip(s.typeParams, args) { m[p] = a }
                return s.fields[i].type.substituting(m)
            }
            error("\(n) is an enum and has no field '\(name)'; use match to inspect it", e.range)
            return .never
        case .tuple(let ts):
            if let i = Int(name), i < ts.count { return ts[i] }
            error("tuple has no element '\(name)'", e.range)
            return .never
        default:
            error("\(show(bt)) has no field '\(name)'", e.range)
            return .never
        }
    }

    // MARK: operators and assignment

    func binaryType(_ op: BinaryOp, _ lt: Type, _ rt: Type, _ lr: SourceRange, _ rr: SourceRange) -> Type {
        let sym = "'\(op.rawValue)'"
        switch op {
        case .and, .or:
            unify(.bool, lt, lr)
            unify(.bool, rt, rr)
            return .bool
        case .eq, .ne:
            unify(lt, rt, rr)
            require(lt, sym, "Int, Float, Bool or String", lr, isPrimitive)
            return .bool
        case .lt, .le, .gt, .ge:
            unify(lt, rt, rr)
            require(lt, sym, "Int or Float", lr, isNumeric)
            return .bool
        case .add:
            unify(lt, rt, rr)
            require(lt, sym, "Int, Float or String", lr, isNumOrString)
            return lt
        case .sub, .mul, .div:
            unify(lt, rt, rr)
            require(lt, sym, "Int or Float", lr, isNumeric)
            return lt
        case .rem, .bitAnd, .bitOr, .bitXor, .shl, .shr:
            unify(.int, lt, lr)
            unify(.int, rt, rr)
            return .int
        }
    }

    private func inferAssign(_ target: Expr, _ op: BinaryOp?, _ value: Expr) -> Type {
        let tt = infer(target)
        switch target.kind {
        case .ident(let n):
            switch target.resolution {
            case .local(let v)?:
                if !v.mutable { error("can't assign to '\(n)' because it is declared with let", target.range) }
            case .global(let g)?:
                if prog.globals[g]?.mutable == false { error("can't assign to '\(n)' because it is declared with let", target.range) }
            default:
                if case .never = resolve(tt) {} else { error("can't assign to '\(n)'", target.range) }
            }
        case .index: break
        case .field(let base, let f):
            if case .adt(let sn, _) = resolve(base.ty), let s = prog.structs[sn], let i = s.fieldIndex(f), !s.fields[i].mutable {
                error("can't assign to field '\(f)' because it is declared with let", target.range)
            }
        default:
            error("this can't be assigned to", target.range)
        }
        let vt = infer(value, tt)
        if let op = op {
            let r = binaryType(op, tt, vt, target.range, value.range)
            unify(tt, r, value.range)
        } else {
            unify(tt, vt, value.range)
        }
        return .unit
    }

    // MARK: calls

    private func inferCall(_ e: Expr, _ callee: Expr, _ args: [CallArg]) -> Type {
        if case .ident(let name) = callee.kind {
            switch lookupValue(name) {
            case .fn(let f): return callFn(callee, f, args, e.range)
            case .enumCase(let en, let idx): return callCase(callee, en, idx, args, e.range)
            case .structType(let s): return callStruct(callee, s, args, e.range)
            case .ambiguousCase:
                error("'\(name)' is a case of more than one enum; write Enum.\(name)", callee.range)
                args.forEach { infer($0.value) }
                return .never
            default: break
            }
        }
        if case .field(let base, let cname) = callee.kind, case .ident(let en) = base.kind,
           case .unknown = lookupValue(en), let ei = prog.enums[en] {
            guard let idx = ei.caseIndex(cname) else {
                error("enum \(en) has no case '\(cname)'", callee.range)
                args.forEach { infer($0.value) }
                return .never
            }
            return callCase(callee, en, idx, args, e.range)
        }
        let ct = infer(callee)
        switch resolve(ct) {
        case .fn(let ps, let r):
            checkArgs(args, ps, e.range)
            return r
        case .tv:
            let ps = args.map { _ in fresh() }
            let r = fresh()
            unify(ct, .fn(ps, r), callee.range)
            checkArgs(args, ps, e.range)
            return r
        case .never:
            args.forEach { infer($0.value) }
            return .never
        default:
            error("this is \(show(ct)), not a function", callee.range)
            args.forEach { infer($0.value) }
            return .never
        }
    }

    private func checkArgs(_ args: [CallArg], _ params: [Type], _ range: SourceRange) {
        if args.count != params.count {
            error("expected \(params.count) argument\(params.count == 1 ? "" : "s"), found \(args.count)", range)
        }
        for (i, a) in args.enumerated() {
            if let l = a.label { error("this function doesn't take argument labels ('\(l):')", a.value.range) }
            if i < params.count {
                let t = infer(a.value, resolve(params[i]))
                unify(params[i], t, a.value.range)
            } else {
                infer(a.value)
            }
        }
    }

    private func callFn(_ callee: Expr, _ f: FnInfo, _ args: [CallArg], _ range: SourceRange) -> Type {
        do { try guardGenericReturn(f, callee.range) } catch {
            args.forEach { infer($0.value) }
            return .never
        }
        let inst = instantiate(f)
        callee.resolution = f.isBuiltin ? .builtin(f.name) : .function(f.name)
        callee.typeArgs = inst.targs
        callee.ty = .fn(inst.params, inst.ret)
        trackedExprs.append(callee)
        if let c = f.constraint, let t0 = inst.targs.first {
            require(t0, "'\(f.name)'", f.constraintNeeds, callee.range, c)
        }
        checkArgs(args, inst.params, range)
        return inst.ret
    }

    private func callCase(_ callee: Expr, _ en: String, _ idx: Int, _ args: [CallArg], _ range: SourceRange) -> Type {
        let ei = prog.enums[en]!
        let tvs = ei.typeParams.map { _ in fresh() }
        var m: [String: Type] = [:]
        for (n, t) in zip(ei.typeParams, tvs) { m[n] = t }
        let payload = ei.cases[idx].payload.map { $0.substituting(m) }
        let result = Type.adt(en, tvs)
        callee.resolution = .enumCase(enumName: en, caseIndex: idx)
        callee.typeArgs = tvs
        callee.ty = .fn(payload, result)
        trackedExprs.append(callee)
        if payload.isEmpty && args.isEmpty {
            error("case '\(ei.cases[idx].name)' has no values; write it without parentheses", range)
        }
        checkArgs(args, payload, range)
        return result
    }

    private func callStruct(_ callee: Expr, _ s: StructInfo, _ args: [CallArg], _ range: SourceRange) -> Type {
        let tvs = s.typeParams.map { _ in fresh() }
        var m: [String: Type] = [:]
        for (n, t) in zip(s.typeParams, tvs) { m[n] = t }
        let result = Type.adt(s.name, tvs)
        callee.resolution = .structCtor(s.name)
        callee.typeArgs = tvs
        callee.ty = .fn(s.fields.map { $0.type.substituting(m) }, result)
        trackedExprs.append(callee)
        var given = Set<String>()
        for a in args {
            guard let label = a.label else {
                error("struct fields must be labeled, like \(s.name)(\(s.fields.first?.name ?? "field"): value)", a.value.range)
                infer(a.value)
                continue
            }
            guard let i = s.fieldIndex(label) else {
                error("\(s.name) has no field '\(label)'", a.value.range)
                infer(a.value)
                continue
            }
            if !given.insert(label).inserted { error("field '\(label)' is given twice", a.value.range) }
            let ft = s.fields[i].type.substituting(m)
            unify(ft, infer(a.value, resolve(ft)), a.value.range)
        }
        for f in s.fields where !given.contains(f.name) {
            error("missing field '\(f.name)' in \(s.name)(...)", range)
        }
        return result
    }

    // MARK: closures

    private func inferClosure(_ e: Expr, _ params: [ClosureParam], _ ret: TypeExpr?, _ body: Block,
                              _ expect: Type?) -> Type {
        var expectedParams: [Type]?
        var expectedRet: Type?
        if let ex = expect, case .fn(let eps, let er) = resolve(ex), eps.count == params.count {
            expectedParams = eps
            expectedRet = er
        }
        pushScope()
        var types: [Type] = []
        var newParams = params
        for (i, p) in params.enumerated() {
            var t: Type = fresh()
            if let ann = p.type { t = resolveType(ann) }
            if let ep = expectedParams { _ = tryUnify(t, ep[i]) }
            types.append(t)
            newParams[i].info = declare(p.name, mutable: false, type: t)
        }
        let retT: Type = ret.map(resolveType) ?? fresh()
        if let er = expectedRet { _ = tryUnify(retT, er) }
        retStack.append(retT)
        loopStack.append(0)
        let bt = inferBlock(body)
        if case .never = resolve(bt) {} else { unify(retT, bt, body.tail?.range ?? body.range) }
        retStack.removeLast()
        loopStack.removeLast()
        popScope()
        e.kind = .closure(params: newParams, ret: ret, body: body)
        return .fn(types, retT)
    }
}
