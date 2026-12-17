import Foundation

/// Reference interpreter: walks the typed syntax tree directly. It shares no code with the
/// SSA IR or the JIT, so it can be used to check what the compiler produces.
///
/// Evaluation order (the compiler must match):
///  - operands and call arguments are evaluated left to right; `&&` and `||` short-circuit;
///  - `t op= e` evaluates the operands of `t`, reads the old value (bounds-checked here),
///    then evaluates `e`, then stores;
///  - `t = e` evaluates the operands of `t`, then `e`, then stores (bounds-checked at the store).

enum Flow: Error {
    case brk, cont
    case ret(Value)
    case trap(Trap)
}

final class Frame {
    var cells: [Int: Cell]
    init(_ cells: [Int: Cell] = [:]) { self.cells = cells }
}

final class Interpreter {
    let prog: CheckedProgram
    private(set) var output = ""
    var globals: [String: Cell] = [:]
    var steps = 0
    var stepBudget = Int.max
    var depth = 0
    var maxDepth = 10_000
    var maxArrayLength = 32 << 20
    private var globalsReady = false
    private var nullary: [String: Obj] = [:]

    init(_ prog: CheckedProgram) { self.prog = prog }

    // MARK: entry points

    /// Initialises globals (once) and calls `entry`. Never throws; traps are reported in the result.
    func run(entry: String = "main", args: [Value] = []) -> RunResult {
        do {
            try initGlobals()
            let v = try callFunction(entry, args)
            return RunResult(value: v, trap: nil, output: output)
        } catch Flow.trap(let t) {
            return RunResult(value: nil, trap: t, output: output)
        } catch {
            return RunResult(value: nil, trap: .internalError("\(error)"), output: output)
        }
    }

    func initGlobals() throws {
        if globalsReady { return }
        globalsReady = true
        for item in prog.module.items {
            if case .global(let g) = item {
                let v = try eval(g.value, Frame())
                globals[g.name] = Cell(v)
            }
        }
    }

    private func trap(_ t: Trap) -> Flow { .trap(t) }

    // MARK: calls

    func callFunction(_ name: String, _ args: [Value]) throws -> Value {
        guard let info = prog.fns[name], let decl = info.decl else { throw trap(.internalError("no function \(name)")) }
        if args.count != decl.paramInfos.count { throw trap(.internalError("bad argument count for \(name)")) }
        depth += 1
        defer { depth -= 1 }
        if depth > maxDepth { throw trap(.stackOverflow) }
        let f = Frame()
        for (p, a) in zip(decl.paramInfos, args) { f.cells[p.id] = Cell(a) }
        do { return try evalBlock(decl.body, f) } catch Flow.ret(let v) { return v }
    }

    func callValue(_ callee: Value, _ args: [Value]) throws -> Value {
        switch callee {
        case .fnRef(let n): return try callFunction(n, args)
        case .caseFn(let en, let idx): return .obj(Obj(typeName: en, tag: idx, fields: args))
        case .closure(let c):
            depth += 1
            defer { depth -= 1 }
            if depth > maxDepth { throw trap(.stackOverflow) }
            let f = Frame(c.env)
            for (p, a) in zip(c.params, args) { f.cells[p.id] = Cell(a) }
            do { return try evalBlock(c.body, f) } catch Flow.ret(let v) { return v }
        default: throw trap(.internalError("call of a non-function"))
        }
    }

    // MARK: blocks and statements

    func evalBlock(_ b: Block, _ f: Frame) throws -> Value {
        for s in b.stmts {
            switch s {
            case .letStmt(_, _, _, let value, _, let box):
                let v = try eval(value, f)
                guard let info = box.info else { throw trap(.internalError("unresolved let")) }
                f.cells[info.id] = Cell(v)
            case .expr(let e):
                _ = try eval(e, f)
            }
        }
        if let t = b.tail { return try eval(t, f) }
        return .unit
    }

    // MARK: expressions

    func eval(_ e: Expr, _ f: Frame) throws -> Value {
        steps += 1
        if steps > stepBudget { throw trap(.timeout) }
        switch e.kind {
        case .intLit(let i): return .int(i)
        case .floatLit(let d): return .float(d)
        case .boolLit(let b): return .bool(b)
        case .stringLit(let s): return .string(s)
        case .ident: return try evalName(e, f)
        case .unary(let op, let x):
            let v = try eval(x, f)
            switch (op, v) {
            case (.neg, .int(let i)): return .int(0 &- i)
            case (.neg, .float(let d)): return .float(-d)
            case (.not, .bool(let b)): return .bool(!b)
            default: throw trap(.internalError("bad unary operand"))
            }
        case .binary(let op, let l, let r):
            if op == .and || op == .or {
                guard case .bool(let a) = try eval(l, f) else { throw trap(.internalError("bad operand")) }
                if op == .and && !a { return .bool(false) }
                if op == .or && a { return .bool(true) }
                guard case .bool(let b) = try eval(r, f) else { throw trap(.internalError("bad operand")) }
                return .bool(b)
            }
            let a = try eval(l, f)
            let b = try eval(r, f)
            return try binary(op, a, b)
        case .assign(let target, let op, let value):
            try assign(target, op, value, f)
            return .unit
        case .call(let callee, let args): return try evalCall(callee, args, f)
        case .index(let a, let i):
            let av = try eval(a, f)
            let iv = try eval(i, f)
            guard case .array(let arr) = av, case .int(let n) = iv else { throw trap(.internalError("bad index")) }
            guard n >= 0 && n < Int64(arr.items.count) else { throw trap(.indexOutOfRange) }
            return arr.items[Int(n)]
        case .field(let base, let name):
            if case .enumCase(let en, let idx)? = e.resolution { return caseValue(en, idx) }
            let bv = try eval(base, f)
            switch bv {
            case .obj(let o):
                guard let s = prog.structs[o.typeName], let i = s.fieldIndex(name) else { throw trap(.internalError("no field \(name)")) }
                return o.fields[i]
            case .tuple(let xs):
                guard let i = Int(name), i >= 0, i < xs.count else { throw trap(.internalError("bad tuple index")) }
                return xs[i]
            default: throw trap(.internalError("field of a non-object"))
            }
        case .tuple(let xs):
            if xs.isEmpty { return .unit }
            return .tuple(try xs.map { try eval($0, f) })
        case .array(let xs):
            return .array(ArrayObj(try xs.map { try eval($0, f) }))
        case .cast(let x, _):
            let v = try eval(x, f)
            switch (e.ty, v) {
            case (.float, .int(let i)): return .float(Double(i))
            case (.float, .float): return v
            case (.int, .float(let d)): return .int(saturatingInt(d))
            case (.int, .int): return v
            default: throw trap(.internalError("bad cast"))
            }
        case .ifExpr(let cond, let then, let els):
            guard case .bool(let c) = try eval(cond, f) else { throw trap(.internalError("bad condition")) }
            if c { return try evalBlock(then, f) }
            if let els = els { return try eval(els, f) }
            return .unit
        case .match(let scrut, let arms):
            let v = try eval(scrut, f)
            for arm in arms {
                if try matchPattern(arm.pattern, v, f) {
                    if let g = arm.guardExpr {
                        guard case .bool(let ok) = try eval(g, f) else { throw trap(.internalError("bad guard")) }
                        if !ok { continue }
                    }
                    return try eval(arm.body, f)
                }
            }
            throw trap(.matchFailure)
        case .block(let b): return try evalBlock(b, f)
        case .closure(let params, _, let body):
            var infos: [VarInfo] = []
            for p in params {
                guard let i = p.info else { throw trap(.internalError("unresolved closure parameter")) }
                infos.append(i)
            }
            return .closure(Closure(params: infos, body: body, env: f.cells))
        case .range: throw trap(.internalError("range outside a for loop"))
        case .whileLoop(let cond, let body):
            while true {
                steps += 1
                if steps > stepBudget { throw trap(.timeout) }
                guard case .bool(let c) = try eval(cond, f) else { throw trap(.internalError("bad condition")) }
                if !c { break }
                do { _ = try evalBlock(body, f) } catch Flow.brk { break } catch Flow.cont { continue }
            }
            return .unit
        case .forLoop(_, let lo, let hi, let body, let box):
            guard case .int(let a) = try eval(lo, f), case .int(let b) = try eval(hi, f),
                  let info = box.info else { throw trap(.internalError("bad for loop")) }
            var i = a
            while i < b {
                steps += 1
                if steps > stepBudget { throw trap(.timeout) }
                f.cells[info.id] = Cell(.int(i))
                do { _ = try evalBlock(body, f) } catch Flow.brk { break } catch Flow.cont { }
                i += 1
            }
            return .unit
        case .returnExpr(let x):
            let v = try x.map { try eval($0, f) } ?? .unit
            throw Flow.ret(v)
        case .breakExpr: throw Flow.brk
        case .continueExpr: throw Flow.cont
        case .error: throw trap(.internalError("error node"))
        }
    }

    private func caseValue(_ en: String, _ idx: Int) -> Value {
        guard let ei = prog.enums[en] else { return .unit }
        if ei.cases[idx].payload.isEmpty {
            let key = "\(en).\(idx)"
            if let o = nullary[key] { return .obj(o) }
            let o = Obj(typeName: en, tag: idx, fields: [])
            nullary[key] = o
            return .obj(o)
        }
        return .caseFn(en, idx)
    }

    private func cell(for e: Expr, _ f: Frame) throws -> Cell {
        switch e.resolution {
        case .local(let v)?:
            guard let c = f.cells[v.id] else { throw trap(.internalError("unbound local \(v.name)")) }
            return c
        case .global(let n)?:
            guard let c = globals[n] else { throw trap(.uninitializedGlobal) }
            return c
        default: throw trap(.internalError("not a variable"))
        }
    }

    private func evalName(_ e: Expr, _ f: Frame) throws -> Value {
        switch e.resolution {
        case .local?, .global?: return try cell(for: e, f).v
        case .function(let n)?: return .fnRef(n)
        case .enumCase(let en, let idx)?: return caseValue(en, idx)
        default: throw trap(.internalError("unresolved name"))
        }
    }

    private func evalCall(_ callee: Expr, _ args: [CallArg], _ f: Frame) throws -> Value {
        switch callee.resolution {
        case .function(let n)?:
            return try callFunction(n, try args.map { try eval($0.value, f) })
        case .builtin(let n)?:
            return try builtin(n, try args.map { try eval($0.value, f) })
        case .enumCase(let en, let idx)?:
            return .obj(Obj(typeName: en, tag: idx, fields: try args.map { try eval($0.value, f) }))
        case .structCtor(let name)?:
            guard let s = prog.structs[name] else { throw trap(.internalError("no struct \(name)")) }
            var fields = [Value](repeating: .unit, count: s.fields.count)
            for a in args {
                let v = try eval(a.value, f)
                guard let l = a.label, let i = s.fieldIndex(l) else { throw trap(.internalError("bad field label")) }
                fields[i] = v
            }
            return .obj(Obj(typeName: name, tag: -1, fields: fields))
        default:
            let c = try eval(callee, f)
            return try callValue(c, try args.map { try eval($0.value, f) })
        }
    }

    // MARK: assignment

    private func assign(_ target: Expr, _ op: BinaryOp?, _ value: Expr, _ f: Frame) throws {
        switch target.kind {
        case .ident:
            let c = try cell(for: target, f)
            if let op = op {
                let old = c.v
                c.v = try binary(op, old, try eval(value, f))
            } else {
                c.v = try eval(value, f)
            }
        case .index(let a, let i):
            guard case .array(let arr) = try eval(a, f), case .int(let n) = try eval(i, f) else {
                throw trap(.internalError("bad index target"))
            }
            var old: Value?
            if op != nil {
                guard n >= 0 && n < Int64(arr.items.count) else { throw trap(.indexOutOfRange) }
                old = arr.items[Int(n)]
            }
            var v = try eval(value, f)
            if let op = op, let o = old { v = try binary(op, o, v) }
            guard n >= 0 && n < Int64(arr.items.count) else { throw trap(.indexOutOfRange) }
            arr.items[Int(n)] = v
        case .field(let base, let name):
            guard case .obj(let o) = try eval(base, f), let s = prog.structs[o.typeName],
                  let i = s.fieldIndex(name) else { throw trap(.internalError("bad field target")) }
            var v: Value
            if let op = op {
                let old = o.fields[i]
                v = try binary(op, old, try eval(value, f))
            } else {
                v = try eval(value, f)
            }
            o.fields[i] = v
        default: throw trap(.internalError("bad assignment target"))
        }
    }

    // MARK: operators

    func binary(_ op: BinaryOp, _ a: Value, _ b: Value) throws -> Value {
        switch (a, b) {
        case (.int(let x), .int(let y)):
            switch op {
            case .add: return .int(x &+ y)
            case .sub: return .int(x &- y)
            case .mul: return .int(x &* y)
            case .div:
                if y == 0 { throw trap(.divideByZero) }
                return .int(x.dividedReportingOverflow(by: y).partialValue)
            case .rem:
                if y == 0 { throw trap(.divideByZero) }
                return .int(y == -1 ? 0 : x % y)
            case .bitAnd: return .int(x & y)
            case .bitOr: return .int(x | y)
            case .bitXor: return .int(x ^ y)
            case .shl: return .int(x &<< y)
            case .shr: return .int(x &>> y)
            case .eq: return .bool(x == y)
            case .ne: return .bool(x != y)
            case .lt: return .bool(x < y)
            case .le: return .bool(x <= y)
            case .gt: return .bool(x > y)
            case .ge: return .bool(x >= y)
            default: break
            }
        case (.float(let x), .float(let y)):
            switch op {
            case .add: return .float(x + y)
            case .sub: return .float(x - y)
            case .mul: return .float(x * y)
            case .div: return .float(x / y)
            case .eq: return .bool(x == y)
            case .ne: return .bool(x != y)
            case .lt: return .bool(x < y)
            case .le: return .bool(x <= y)
            case .gt: return .bool(x > y)
            case .ge: return .bool(x >= y)
            default: break
            }
        case (.string(let x), .string(let y)):
            if op == .add { return .string(x + y) }
        default: break
        }
        if op == .eq { return .bool(valuesEqual(a, b)) }
        if op == .ne { return .bool(!valuesEqual(a, b)) }
        throw trap(.internalError("bad operands for \(op.rawValue)"))
    }

    // MARK: built-in functions

    private func builtin(_ name: String, _ a: [Value]) throws -> Value {
        func bad() -> Flow { trap(.internalError("bad arguments for \(name)")) }
        switch (name, a.count) {
        case ("len", 1):
            switch a[0] {
            case .array(let x): return .int(Int64(x.items.count))
            case .string(let s): return .int(Int64(s.utf8.count))
            default: throw bad()
            }
        case ("push", 2):
            guard case .array(let x) = a[0] else { throw bad() }
            if x.items.count >= maxArrayLength { throw trap(.outOfMemory) }
            x.items.append(a[1])
            return .unit
        case ("pop", 1):
            guard case .array(let x) = a[0] else { throw bad() }
            guard let v = x.items.popLast() else { throw trap(.emptyArray) }
            return v
        case ("print", 1):
            output += text(a[0]) + "\n"
            return .unit
        case ("toString", 1): return .string(text(a[0]))
        case ("sqrt", 1), ("sin", 1), ("cos", 1), ("floor", 1), ("fract", 1):
            guard case .float(let x) = a[0] else { throw bad() }
            switch name {
            case "sqrt": return .float(x.squareRoot())
            case "sin": return .float(sin(x))
            case "cos": return .float(cos(x))
            case "floor": return .float(x.rounded(.down))
            default: return .float(x - x.rounded(.down))
            }
        case ("abs", 1):
            switch a[0] {
            case .int(let x): return .int(x < 0 ? 0 &- x : x)
            case .float(let x): return .float(abs(x))
            default: throw bad()
            }
        case ("min", 2), ("max", 2):
            let isMin = name == "min"
            switch (a[0], a[1]) {
            case (.int(let x), .int(let y)): return .int(isMin ? (y < x ? y : x) : (y > x ? y : x))
            case (.float(let x), .float(let y)): return .float(isMin ? (y < x ? y : x) : (y > x ? y : x))
            default: throw bad()
            }
        case ("mix", 3):
            guard case .float(let x) = a[0], case .float(let y) = a[1], case .float(let t) = a[2] else { throw bad() }
            return .float(x + (y - x) * t)
        case ("clamp", 3):
            guard case .float(let x) = a[0], case .float(let lo) = a[1], case .float(let hi) = a[2] else { throw bad() }
            let m = lo > x ? lo : x          // max(x, lo)
            return .float(m < hi ? m : hi)   // min(m, hi)
        default: throw bad()
        }
    }

    private func text(_ v: Value) -> String {
        switch v {
        case .int(let i): return "\(i)"
        case .float(let d): return formatFloat(d)
        case .bool(let b): return b ? "true" : "false"
        case .string(let s): return s
        default: return "?"
        }
    }

    // MARK: patterns

    func matchPattern(_ p: Pattern, _ v: Value, _ f: Frame) throws -> Bool {
        if let r = p.resolution {
            switch r {
            case .binding(let info):
                f.cells[info.id] = Cell(v)
                return true
            case .enumCase(_, let idx):
                guard case .obj(let o) = v, o.tag == idx else { return false }
                if case .ctor(_, _, let args) = p.kind {
                    for (i, a) in args.enumerated() where i < o.fields.count {
                        if !(try matchPattern(a.pattern, o.fields[i], f)) { return false }
                    }
                }
                return true
            case .structPattern(let name):
                guard case .obj(let o) = v, let s = prog.structs[name] else { return false }
                if case .ctor(_, _, let args) = p.kind {
                    for a in args {
                        guard let l = a.label, let i = s.fieldIndex(l) else { throw trap(.internalError("bad field pattern")) }
                        if !(try matchPattern(a.pattern, o.fields[i], f)) { return false }
                    }
                }
                return true
            }
        }
        switch p.kind {
        case .wildcard: return true
        case .binding: throw trap(.internalError("unresolved binding"))
        case .intLit(let i): if case .int(let x) = v { return x == i }; return false
        case .floatLit(let d): if case .float(let x) = v { return x == d }; return false
        case .boolLit(let b): if case .bool(let x) = v { return x == b }; return false
        case .stringLit(let s): if case .string(let x) = v { return utf8Equal(x, s) }; return false
        case .tuple(let ps):
            if ps.isEmpty { return true }
            guard case .tuple(let xs) = v, xs.count == ps.count else { return false }
            for (q, x) in zip(ps, xs) { if !(try matchPattern(q, x, f)) { return false } }
            return true
        case .or(let alts):
            for a in alts { if try matchPattern(a, v, f) { return true } }
            return false
        case .ctor: throw trap(.internalError("unresolved constructor pattern"))
        }
    }
}

/// Parses, checks and runs a program, returning nil if it has compile errors.
func interpretSource(_ text: String, entry: String = "main", args: [Value] = [],
                     stepBudget: Int = 50_000_000) -> (CheckedProgram, RunResult?) {
    let prog = checkSource(text)
    if prog.hasErrors { return (prog, nil) }
    let result = onBigStack {
        let it = Interpreter(prog)
        it.stepBudget = stepBudget
        return it.run(entry: entry, args: args)
    }
    return (prog, result)
}
