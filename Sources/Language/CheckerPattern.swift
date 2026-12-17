import Foundation

final class PatCtx {
    var vars: [String: VarInfo] = [:]
    var shared: [String: VarInfo]?
    var seen = Set<String>()
}

/// Simplified patterns used by the exhaustiveness check.
indirect enum SPat {
    case wild
    case ctor(Int, [SPat])   // constructor index: Bool false=0 true=1, enum case index, 0 for tuples and structs
    case lit                 // Int, Float or String literal
    case or([SPat])
}

extension Checker {
    // MARK: match

    func inferMatch(_ scrut: Expr, _ arms: [MatchArm]) -> Type {
        let st = infer(scrut)
        var result: Type?
        for arm in arms {
            pushScope()
            let ctx = PatCtx()
            checkPattern(arm.pattern, st, ctx)
            for v in ctx.vars.values { scopes[scopes.count - 1][v.name] = v }
            if let g = arm.guardExpr { unify(.bool, infer(g), g.range) }
            let bt = infer(arm.body)
            result = result == nil ? bt : join(result!, bt, arm.body.range)
            popScope()
        }
        deferred.append { [unowned self] in
            if case .never = self.resolve(st) { return }
            let rows = arms.filter { $0.guardExpr == nil }.map { [self.convert($0.pattern)] }
            if self.missing(rows, [st]) {
                let hasGuards = arms.contains { $0.guardExpr != nil }
                self.error("this match doesn't cover every possible value", scrut.range,
                           hint: hasGuards ? "arms with an 'if' guard don't count; add a final arm without a guard"
                                           : "add the missing cases or a final '_' arm")
            }
        }
        return result ?? .never
    }

    // MARK: patterns

    private func isUpper(_ s: String) -> Bool { s.first.map { $0.isUppercase } ?? false }

    /// For a bare name pattern, returns the enum case it refers to, if any.
    private func caseForBareName(_ name: String, _ ty: Type, _ range: SourceRange) -> (String, Int)? {
        switch resolve(ty) {
        case .adt(let en, _):
            if let ei = prog.enums[en] {
                if let idx = ei.caseIndex(name) { return (en, idx) }
                if isUpper(name) { error("'\(name)' is not a case of \(en)", range) }
            }
            return nil
        case .tv:
            if isUpper(name), let c = caseTable[name], c.count == 1 { return (c[0].enumName, c[0].index) }
            return nil
        default:
            return nil
        }
    }

    private func bind(_ name: String, _ ty: Type, _ p: Pattern, _ ctx: PatCtx) {
        if !ctx.seen.insert(name).inserted {
            error("'\(name)' is bound more than once in this pattern", p.range)
        }
        if let sh = ctx.shared?[name] {
            unify(sh.type, ty, p.range)
            p.resolution = .binding(sh)
        } else {
            let v = makeVar(name, mutable: false, type: ty)
            ctx.vars[name] = v
            p.resolution = .binding(v)
        }
    }

    func checkPattern(_ p: Pattern, _ ty: Type, _ ctx: PatCtx) {
        p.ty = ty
        trackedPats.append(p)
        switch p.kind {
        case .wildcard: break
        case .binding(let name):
            if let (en, idx) = caseForBareName(name, ty, p.range) {
                applyCase(p, en, idx, name, [], ty, ctx)
            } else {
                bind(name, ty, p, ctx)
            }
        case .intLit: unify(ty, .int, p.range)
        case .floatLit: unify(ty, .float, p.range)
        case .boolLit: unify(ty, .bool, p.range)
        case .stringLit: unify(ty, .string, p.range)
        case .tuple(let ps):
            if ps.isEmpty { unify(ty, .unit, p.range); return }
            let ts = ps.map { _ in fresh() }
            unify(ty, .tuple(ts), p.range)
            for (sub, t) in zip(ps, ts) { checkPattern(sub, t, ctx) }
        case .ctor(let q, let name, let args):
            if let q = q {
                guard let ei = prog.enums[q], let idx = ei.caseIndex(name) else {
                    error("'\(q).\(name)' is not an enum case", p.range)
                    for a in args { checkPattern(a.pattern, fresh(), ctx) }
                    return
                }
                applyCase(p, q, idx, name, args, ty, ctx)
            } else if let s = prog.structs[name] {
                applyStruct(p, s, args, ty, ctx)
            } else if let (en, idx) = lookupCase(name, ty) {
                applyCase(p, en, idx, name, args, ty, ctx)
            } else {
                error("unknown case or struct '\(name)'", p.range)
                for a in args { checkPattern(a.pattern, fresh(), ctx) }
            }
        case .or(let alts):
            let before = Set(ctx.vars.keys)
            checkPattern(alts[0], ty, ctx)
            let names = Set(ctx.vars.keys).subtracting(before)
            for alt in alts.dropFirst() {
                let sub = PatCtx()
                sub.shared = ctx.vars
                checkPattern(alt, ty, sub)
                if sub.seen != names {
                    error("every alternative of an 'or' pattern must bind the same names", alt.range)
                }
            }
        }
    }

    private func lookupCase(_ name: String, _ ty: Type) -> (String, Int)? {
        if case .adt(let en, _) = resolve(ty), let ei = prog.enums[en], let idx = ei.caseIndex(name) { return (en, idx) }
        if let c = caseTable[name], c.count == 1 { return (c[0].enumName, c[0].index) }
        return nil
    }

    private func applyCase(_ p: Pattern, _ en: String, _ idx: Int, _ name: String, _ args: [PatArg],
                           _ ty: Type, _ ctx: PatCtx) {
        let ei = prog.enums[en]!
        let tvs = ei.typeParams.map { _ in fresh() }
        var m: [String: Type] = [:]
        for (n, t) in zip(ei.typeParams, tvs) { m[n] = t }
        unify(ty, .adt(en, tvs), p.range)
        p.resolution = .enumCase(enumName: en, caseIndex: idx)
        let payload = ei.cases[idx].payload.map { $0.substituting(m) }
        if args.count != payload.count {
            error("case '\(name)' has \(payload.count) value\(payload.count == 1 ? "" : "s"), but the pattern has \(args.count)", p.range)
        }
        for (i, a) in args.enumerated() {
            if a.label != nil { error("enum case patterns don't use labels", a.pattern.range) }
            checkPattern(a.pattern, i < payload.count ? payload[i] : fresh(), ctx)
        }
    }

    private func applyStruct(_ p: Pattern, _ s: StructInfo, _ args: [PatArg], _ ty: Type, _ ctx: PatCtx) {
        let tvs = s.typeParams.map { _ in fresh() }
        var m: [String: Type] = [:]
        for (n, t) in zip(s.typeParams, tvs) { m[n] = t }
        unify(ty, .adt(s.name, tvs), p.range)
        p.resolution = .structPattern(name: s.name)
        var given = Set<String>()
        for a in args {
            guard let l = a.label else {
                error("struct patterns need field labels, like \(s.name)(\(s.fields.first?.name ?? "field"): p)", a.pattern.range)
                checkPattern(a.pattern, fresh(), ctx)
                continue
            }
            guard let i = s.fieldIndex(l) else {
                error("\(s.name) has no field '\(l)'", a.pattern.range)
                checkPattern(a.pattern, fresh(), ctx)
                continue
            }
            if !given.insert(l).inserted { error("field '\(l)' appears twice in this pattern", a.pattern.range) }
            checkPattern(a.pattern, s.fields[i].type.substituting(m), ctx)
        }
    }

    // MARK: exhaustiveness

    func convert(_ p: Pattern) -> SPat {
        switch p.kind {
        case .wildcard: return .wild
        case .binding:
            if case .enumCase(_, let idx)? = p.resolution { return .ctor(idx, []) }
            return .wild
        case .intLit, .floatLit, .stringLit: return .lit
        case .boolLit(let b): return .ctor(b ? 1 : 0, [])
        case .tuple(let ps): return .ctor(0, ps.map(convert))
        case .or(let ps): return .or(ps.map(convert))
        case .ctor(_, _, let args):
            switch p.resolution {
            case .enumCase(let en, let idx)?:
                let arity = prog.enums[en]!.cases[idx].payload.count
                var subs = args.map { convert($0.pattern) }
                while subs.count < arity { subs.append(.wild) }
                return .ctor(idx, Array(subs.prefix(arity)))
            case .structPattern(let sn)?:
                let s = prog.structs[sn]!
                var subs = [SPat](repeating: .wild, count: s.fields.count)
                for a in args { if let l = a.label, let i = s.fieldIndex(l) { subs[i] = convert(a.pattern) } }
                return .ctor(0, subs)
            default: return .wild
            }
        }
    }

    /// Argument types for each constructor of a finite type, or nil if the type has infinitely many values.
    private func signature(_ t: Type) -> [[Type]]? {
        switch resolve(t) {
        case .bool: return [[], []]
        case .unit: return [[]]
        case .tuple(let ts): return [ts.map { zonk($0) }]
        case .adt(let n, let args):
            if let ei = prog.enums[n] {
                var m: [String: Type] = [:]
                for (p, a) in zip(ei.typeParams, args) { m[p] = a }
                return ei.cases.map { $0.payload.map { $0.substituting(m) } }
            }
            if let s = prog.structs[n] {
                var m: [String: Type] = [:]
                for (p, a) in zip(s.typeParams, args) { m[p] = a }
                return [s.fields.map { $0.type.substituting(m) }]
            }
            return nil
        default: return nil
        }
    }

    /// True if some value of the given types is matched by none of the rows.
    func missing(_ rows: [[SPat]], _ tys: [Type]) -> Bool {
        if rows.isEmpty { return true }
        if tys.isEmpty { return false }
        // Expand or-patterns in the first column.
        var expanded: [[SPat]] = []
        func expand(_ row: [SPat]) {
            if case .or(let alts) = row[0] {
                for a in alts { expand([a] + row.dropFirst()) }
            } else { expanded.append(row) }
        }
        rows.forEach(expand)
        let rest = Array(tys.dropFirst())
        // With no constructor in the column only the wildcard rows matter. Expanding the type's
        // constructors anyway would never terminate for recursive types like List.
        let hasCtor = expanded.contains { if case .ctor = $0[0] { return true }; return false }
        guard hasCtor, let sig = signature(tys[0]) else {
            let defaults = expanded.filter { if case .wild = $0[0] { return true }; return false }
                .map { Array($0.dropFirst()) }
            return missing(defaults, rest)
        }
        for (c, argTys) in sig.enumerated() {
            var spec: [[SPat]] = []
            for row in expanded {
                switch row[0] {
                case .wild: spec.append([SPat](repeating: .wild, count: argTys.count) + row.dropFirst())
                case .ctor(let k, let subs) where k == c:
                    var s = subs
                    while s.count < argTys.count { s.append(.wild) }
                    spec.append(Array(s.prefix(argTys.count)) + row.dropFirst())
                default: break
                }
            }
            if missing(spec, argTys + rest) { return true }
        }
        return false
    }
}
