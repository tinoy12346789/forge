import Foundation

struct Constraint {
    var ty: Type
    var range: SourceRange
    var what: String
    var needs: String
    var ok: (Type) -> Bool
}

/// Hindley-Milner style type checker with generics, patterns and exhaustiveness checking.
final class Checker {
    let module: Module
    let prog: CheckedProgram
    var diags: [Diagnostic] = []

    var nextTV = 0
    var bindings: [Int: Type] = [:]
    var scopes: [[String: VarInfo]] = []
    var nextVarID = 0
    var retStack: [Type] = []
    var loopStack: [Int] = []
    var typeParamScope: Set<String> = []
    var caseTable: [String: [(enumName: String, index: Int)]] = [:]
    var skipped = Set<ObjectIdentifier>()
    /// Editor use: functions whose body is empty are not checked (their bodies were cut out on purpose).
    var skipEmptyBodies = false

    // Per-item state, flushed by finishItem().
    var trackedExprs: [Expr] = []
    var trackedPats: [Pattern] = []
    var trackedVars: [VarInfo] = []
    var constraints: [Constraint] = []
    var deferred: [() -> Void] = []
    var checkingFns = Set<String>()
    var checkedFns = Set<String>()

    init(module: Module) {
        self.module = module
        self.prog = CheckedProgram(module: module)
    }

    // MARK: diagnostics

    func error(_ msg: String, _ range: SourceRange, hint: String? = nil) {
        if diags.contains(where: { $0.range == range && $0.message == msg }) { return }
        diags.append(Diagnostic(range: range, message: msg, hint: hint))
    }

    func show(_ t: Type) -> String { zonk(t).description.replacingOccurrences(of: "_", with: "?") }

    // MARK: inference variables and unification

    func fresh() -> Type { nextTV += 1; return .tv(nextTV) }

    func resolve(_ t: Type) -> Type {
        var t = t
        while case .tv(let i) = t, let b = bindings[i] { t = b }
        return t
    }

    func zonk(_ t: Type, defaultUnit: Bool = false) -> Type {
        let r = resolve(t)
        switch r {
        case .tv: return defaultUnit ? .unit : r
        case .array(let e): return .array(zonk(e, defaultUnit: defaultUnit))
        case .tuple(let es): return .tuple(es.map { zonk($0, defaultUnit: defaultUnit) })
        case .fn(let ps, let ret):
            return .fn(ps.map { zonk($0, defaultUnit: defaultUnit) }, zonk(ret, defaultUnit: defaultUnit))
        case .adt(let n, let a): return .adt(n, a.map { zonk($0, defaultUnit: defaultUnit) })
        default: return r
        }
    }

    private func occurs(_ i: Int, _ t: Type) -> Bool {
        switch resolve(t) {
        case .tv(let j): return i == j
        case .array(let e): return occurs(i, e)
        case .tuple(let es): return es.contains { occurs(i, $0) }
        case .fn(let ps, let r): return occurs(i, r) || ps.contains { occurs(i, $0) }
        case .adt(_, let a): return a.contains { occurs(i, $0) }
        default: return false
        }
    }

    func tryUnify(_ a: Type, _ b: Type) -> Bool {
        let a = resolve(a), b = resolve(b)
        if case .never = a { return true }
        if case .never = b { return true }
        switch (a, b) {
        case (.tv(let i), .tv(let j)) where i == j: return true
        case (.tv(let i), _):
            if occurs(i, b) { return false }
            bindings[i] = b
            return true
        case (_, .tv(let j)):
            if occurs(j, a) { return false }
            bindings[j] = a
            return true
        case (.int, .int), (.float, .float), (.bool, .bool), (.unit, .unit), (.string, .string): return true
        case (.array(let x), .array(let y)): return tryUnify(x, y)
        case (.tuple(let xs), .tuple(let ys)):
            return xs.count == ys.count && zip(xs, ys).allSatisfy { tryUnify($0, $1) }
        case (.fn(let p1, let r1), .fn(let p2, let r2)):
            return p1.count == p2.count && zip(p1, p2).allSatisfy { tryUnify($0, $1) } && tryUnify(r1, r2)
        case (.adt(let n1, let a1), .adt(let n2, let a2)):
            return n1 == n2 && a1.count == a2.count && zip(a1, a2).allSatisfy { tryUnify($0, $1) }
        case (.param(let x), .param(let y)): return x == y
        default: return false
        }
    }

    @discardableResult
    func unify(_ expected: Type, _ found: Type, _ range: SourceRange) -> Bool {
        if tryUnify(expected, found) { return true }
        error("type mismatch: expected \(show(expected)), found \(show(found))", range)
        return false
    }

    /// The type of two branches: `Never` yields to the other side.
    func join(_ a: Type, _ b: Type, _ range: SourceRange) -> Type {
        if case .never = resolve(a) { return b }
        if case .never = resolve(b) { return a }
        unify(a, b, range)
        return a
    }

    func require(_ t: Type, _ what: String, _ needs: String, _ range: SourceRange, _ ok: @escaping (Type) -> Bool) {
        let r = resolve(t)
        if case .tv = r {
            constraints.append(Constraint(ty: t, range: range, what: what, needs: needs, ok: ok))
            return
        }
        if !ok(zonk(r)) { error("\(what) doesn't work on \(show(r)); it needs \(needs)", range) }
    }

    // MARK: scopes

    func pushScope() { scopes.append([:]) }
    func popScope() { scopes.removeLast() }

    @discardableResult
    func declare(_ name: String, mutable: Bool, type: Type) -> VarInfo {
        nextVarID += 1
        let v = VarInfo(id: nextVarID, name: name, mutable: mutable, type: type)
        trackedVars.append(v)
        scopes[scopes.count - 1][name] = v
        return v
    }

    func makeVar(_ name: String, mutable: Bool, type: Type) -> VarInfo {
        nextVarID += 1
        let v = VarInfo(id: nextVarID, name: name, mutable: mutable, type: type)
        trackedVars.append(v)
        return v
    }

    func lookupLocal(_ name: String) -> VarInfo? {
        for s in scopes.reversed() { if let v = s[name] { return v } }
        return nil
    }

    // MARK: type expressions

    func resolveType(_ te: TypeExpr) -> Type {
        switch te.kind {
        case .array(let e): return .array(resolveType(e))
        case .tuple(let es): return es.isEmpty ? .unit : .tuple(es.map(resolveType))
        case .fn(let ps, let r): return .fn(ps.map(resolveType), resolveType(r))
        case .named(let n, let args):
            let prims: [String: Type] = ["Int": .int, "Float": .float, "Bool": .bool, "Unit": .unit, "String": .string]
            if let p = prims[n] {
                if !args.isEmpty { error("\(n) doesn't take type arguments", te.range) }
                return p
            }
            if typeParamScope.contains(n) {
                if !args.isEmpty { error("type parameter \(n) doesn't take type arguments", te.range) }
                return .param(n)
            }
            var expected: Int?
            if let s = prog.structs[n] { expected = s.typeParams.count }
            else if let e = prog.enums[n] { expected = e.typeParams.count }
            guard let want = expected else {
                error("unknown type '\(n)'", te.range)
                return .never
            }
            let resolved = args.map(resolveType)
            if resolved.count != want {
                error("\(n) takes \(want) type argument\(want == 1 ? "" : "s"), but \(resolved.count) given", te.range)
                return .never
            }
            return .adt(n, resolved)
        }
    }

    // MARK: driver

    func run() -> CheckedProgram {
        installBuiltins()
        collectDeclarations()
        resolveDeclarations()
        checkGlobals()
        checkFunctions()
        prog.diagnostics = diags.sorted { $0.range.start < $1.range.start }
        return prog
    }

    private func installBuiltins() {
        func addStruct(_ name: String, _ fields: [String]) {
            let s = StructInfo(name: name, typeParams: [])
            s.fields = fields.map { FieldInfo(name: $0, type: .float, mutable: true) }
            prog.structs[name] = s
        }
        addStruct("Vec2", ["x", "y"])
        addStruct("Vec3", ["x", "y", "z"])
        addStruct("Vec4", ["r", "g", "b", "a"])

        func add(_ name: String, _ tps: [String], _ params: [Type], _ ret: Type,
                 needs: String = "", _ pred: ((Type) -> Bool)? = nil) {
            let f = FnInfo(name: name, typeParams: tps, paramNames: params.indices.map { "a\($0)" },
                           params: params, ret: ret, decl: nil, isBuiltin: true)
            f.constraint = pred
            f.constraintNeeds = needs
            prog.fns[name] = f
        }
        let T = Type.param("T")
        func isPrim(_ t: Type) -> Bool {
            switch t { case .int, .float, .bool, .string, .never: return true; default: return false }
        }
        func isNum(_ t: Type) -> Bool {
            switch t { case .int, .float, .never: return true; default: return false }
        }
        add("len", ["T"], [T], .int, needs: "an array or String") { t in
            switch t { case .array, .string, .never: return true; default: return false }
        }
        add("push", ["T"], [.array(T), T], .unit)
        add("pop", ["T"], [.array(T)], T)
        add("print", ["T"], [T], .unit, needs: "Int, Float, Bool or String", isPrim)
        add("toString", ["T"], [T], .string, needs: "Int, Float, Bool or String", isPrim)
        for n in ["sqrt", "sin", "cos", "floor", "fract"] { add(n, [], [.float], .float) }
        add("abs", ["T"], [T], T, needs: "Int or Float", isNum)
        add("min", ["T"], [T, T], T, needs: "Int or Float", isNum)
        add("max", ["T"], [T, T], T, needs: "Int or Float", isNum)
        add("mix", [], [.float, .float, .float], .float)
        add("clamp", [], [.float, .float, .float], .float)
    }

    private func nameTaken(_ n: String) -> Bool {
        prog.fns[n] != nil || prog.globals[n] != nil
    }

    private func typeNameTaken(_ n: String) -> Bool {
        prog.structs[n] != nil || prog.enums[n] != nil
            || ["Int", "Float", "Bool", "Unit", "String"].contains(n)
    }

    private func collectDeclarations() {
        for item in module.items {
            switch item {
            case .structDecl(let d):
                if typeNameTaken(d.name) {
                    error("a type named '\(d.name)' already exists", d.nameRange)
                    skipped.insert(ObjectIdentifier(d))
                } else { prog.structs[d.name] = StructInfo(name: d.name, typeParams: d.typeParams) }
            case .enumDecl(let d):
                if typeNameTaken(d.name) {
                    error("a type named '\(d.name)' already exists", d.nameRange)
                    skipped.insert(ObjectIdentifier(d))
                } else { prog.enums[d.name] = EnumInfo(name: d.name, typeParams: d.typeParams) }
            case .fn(let d):
                if let existing = prog.fns[d.name] {
                    error(existing.isBuiltin ? "'\(d.name)' is a built-in function" : "'\(d.name)' is already declared",
                          d.nameRange)
                    skipped.insert(ObjectIdentifier(d))
                } else if prog.globals[d.name] != nil {
                    error("'\(d.name)' is already declared", d.nameRange)
                    skipped.insert(ObjectIdentifier(d))
                } else {
                    prog.fns[d.name] = FnInfo(name: d.name, typeParams: d.typeParams, paramNames: [], params: [],
                                              ret: .unit, decl: d, isBuiltin: false)
                }
            case .global(let d):
                if nameTaken(d.name) {
                    error("'\(d.name)' is already declared", d.nameRange)
                    skipped.insert(ObjectIdentifier(d))
                } else { prog.globals[d.name] = GlobalInfo(name: d.name, mutable: d.mutable, type: .unit) }
            }
        }
    }

    private func resolveDeclarations() {
        for item in module.items {
            switch item {
            case .structDecl(let d):
                if skipped.contains(ObjectIdentifier(d)) { continue }
                typeParamScope = Set(d.typeParams)
                let info = prog.structs[d.name]!
                for f in d.fields {
                    if info.fieldIndex(f.name) != nil { error("duplicate field '\(f.name)'", f.range); continue }
                    info.fields.append(FieldInfo(name: f.name, type: resolveType(f.type), mutable: f.mutable))
                }
            case .enumDecl(let d):
                if skipped.contains(ObjectIdentifier(d)) { continue }
                typeParamScope = Set(d.typeParams)
                let info = prog.enums[d.name]!
                for c in d.cases {
                    if info.caseIndex(c.name) != nil { error("duplicate case '\(c.name)'", c.range); continue }
                    info.cases.append(CaseInfo(name: c.name, payload: c.payload.map(resolveType)))
                    caseTable[c.name, default: []].append((d.name, info.cases.count - 1))
                }
            case .fn(let d):
                if skipped.contains(ObjectIdentifier(d)) { continue }
                typeParamScope = Set(d.typeParams)
                let info = prog.fns[d.name]!
                var seen = Set<String>()
                for p in d.params {
                    if !seen.insert(p.name).inserted { error("duplicate parameter '\(p.name)'", p.range) }
                }
                info.paramNames = d.params.map { $0.name }
                info.params = d.params.map { resolveType($0.type) }
                info.ret = d.ret.map(resolveType) ?? fresh()
            case .global(let d):
                if skipped.contains(ObjectIdentifier(d)) { continue }
                typeParamScope = []
                prog.globals[d.name]!.type = d.type.map(resolveType) ?? fresh()
            }
        }
        typeParamScope = []
    }

    // MARK: item checking

    func beginItem(typeParams: [String]) {
        typeParamScope = Set(typeParams)
        scopes = [[:]]
        retStack = []
        loopStack = [0]
    }

    func finishItem() {
        var reported = false
        for c in constraints {
            let t = zonk(c.ty)
            if case .tv = resolve(t) {
                if !reported { error("cannot infer a type here; add a type annotation", c.range); reported = true }
            } else if !c.ok(t) {
                error("\(c.what) doesn't work on \(show(t)); it needs \(c.needs)", c.range)
            }
        }
        constraints = []
        let checks = deferred
        deferred = []
        for d in checks { d() }

        func fix(_ t: Type, _ r: SourceRange) -> Type {
            let z = zonk(t)
            if z.containsTypeVariable {
                if !reported { error("cannot infer a type here; add a type annotation", r); reported = true }
                return zonk(z, defaultUnit: true)
            }
            return z
        }
        for e in trackedExprs {
            e.ty = fix(e.ty, e.range)
            e.typeArgs = e.typeArgs.map { fix($0, e.range) }
        }
        for p in trackedPats { p.ty = fix(p.ty, p.range) }
        for v in trackedVars { v.type = fix(v.type, .none) }
        trackedExprs = []; trackedPats = []; trackedVars = []
    }

    private func checkGlobals() {
        for item in module.items {
            guard case .global(let d) = item, !skipped.contains(ObjectIdentifier(d)) else { continue }
            beginItem(typeParams: [])
            let info = prog.globals[d.name]!
            let t = infer(d.value, info.type)
            unify(info.type, t, d.value.range)
            finishItem()
            info.type = zonk(info.type, defaultUnit: true)
        }
    }

    private func checkFunctions() {
        var decls: [FnDecl] = []
        var byName: [String: FnDecl] = [:]
        for item in module.items {
            if case .fn(let d) = item, !skipped.contains(ObjectIdentifier(d)) {
                if skipEmptyBodies && d.body.stmts.isEmpty && d.body.tail == nil { continue }
                decls.append(d); byName[d.name] = d
            }
        }
        var visited = Set<String>()
        var order: [FnDecl] = []
        func visit(_ d: FnDecl) {
            if !visited.insert(d.name).inserted { return }
            var callees: [FnDecl] = []
            forEachInBlock(d.body) { e in
                walkExpr(e) { x in
                    if case .ident(let n) = x.kind, let c = byName[n] { callees.append(c) }
                }
            }
            for c in callees { visit(c) }
            order.append(d)
        }
        decls.forEach(visit)
        for d in order { checkFn(d) }
    }

    private func checkFn(_ d: FnDecl) {
        let info = prog.fns[d.name]!
        checkingFns.insert(d.name)
        beginItem(typeParams: d.typeParams)
        d.paramInfos = []
        for (i, p) in d.params.enumerated() {
            d.paramInfos.append(declare(p.name, mutable: false, type: info.params[i]))
        }
        retStack.append(info.ret)
        loopStack.append(0)
        let bt = inferBlock(d.body)
        if case .never = resolve(bt) {} else {
            unify(info.ret, bt, d.body.tail?.range ?? d.body.range)
        }
        if case .tv = resolve(info.ret) { _ = tryUnify(info.ret, .unit) }
        finishItem()
        info.params = info.params.map { zonk($0, defaultUnit: true) }
        info.ret = zonk(info.ret, defaultUnit: true)
        checkingFns.remove(d.name)
        checkedFns.insert(d.name)
    }
}

/// Type checks a parsed module.
func typeCheck(_ module: Module, skipEmptyBodies: Bool = false) -> CheckedProgram {
    let c = Checker(module: module)
    c.skipEmptyBodies = skipEmptyBodies
    return c.run()
}

/// Parses and checks source text. Parse and type diagnostics are merged in source order.
func checkSource(_ text: String, skipEmptyBodies: Bool = false) -> CheckedProgram {
    let module = parseSource(SourceFile(text))
    let prog = typeCheck(module, skipEmptyBodies: skipEmptyBodies)
    prog.diagnostics = (module.diagnostics + prog.diagnostics).sorted { $0.range.start < $1.range.start }
    return prog
}
