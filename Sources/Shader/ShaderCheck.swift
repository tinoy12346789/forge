import Foundation

// The shader subset (SPEC section 9): which functions may run on the GPU, and exactly what blocks the ones that
// may not. The checker works on the typed AST and reports every blocking construct with its position, not only
// the first, so one pass tells the whole story.

struct ShaderIssue: Equatable {
    var range: SourceRange
    var message: String
}

/// Built-in functions a shader may call.
let shaderBuiltins: Set<String> = ["sin", "cos", "sqrt", "abs", "min", "max", "floor", "fract", "mix", "clamp"]

/// Is `entry` shaped like a pixel function, `fn name(x: Float, y: Float, t: Float) -> Vec4`?
func isPixelFunctionShape(_ prog: CheckedProgram, _ entry: String) -> Bool {
    guard let f = prog.fns[entry], !f.isBuiltin, f.typeParams.isEmpty else { return false }
    return f.params == [.float, .float, .float] && f.ret == .adt("Vec4", [])
}

/// The names of all functions in the program that have the pixel-function shape.
func pixelFunctionNames(_ prog: CheckedProgram) -> [String] {
    var out: [String] = []
    for item in prog.module.items {
        if case .fn(let d) = item, isPixelFunctionShape(prog, d.name) { out.append(d.name) }
    }
    return out
}

/// A type a shader may hold in a variable, pass or return: numbers, booleans, and structs made of those.
func shaderValueType(_ prog: CheckedProgram, _ t: Type, _ visiting: Set<String> = []) -> Bool {
    switch t {
    case .int, .float, .bool: return true
    case .adt(let name, let args):
        guard args.isEmpty, let s = prog.structs[name], s.typeParams.isEmpty, !visiting.contains(name) else { return false }
        return s.fields.allSatisfy { shaderValueType(prog, $0.type, visiting.union([name])) }
    default: return false
    }
}

private func describe(_ t: Type) -> String {
    switch t {
    case .string: return "strings"
    case .array: return "arrays"
    case .tuple: return "tuples"
    case .fn: return "closures and function values"
    case .adt(let n, _): return "'\(n)' values"
    default: return "\(t) values"
    }
}

/// Reports everything that stops `entry` (and the functions it calls) from running as a shader. Empty means it can.
func checkShader(_ prog: CheckedProgram, entry: String) -> [ShaderIssue] {
    var issues: [ShaderIssue] = []
    guard let f = prog.fns[entry], !f.isBuiltin, let decl = f.decl else {
        return [ShaderIssue(range: SourceRange(start: 0, end: 0), message: "there is no function named '\(entry)'")]
    }
    if !f.typeParams.isEmpty {
        issues.append(ShaderIssue(range: decl.nameRange, message: "a pixel function cannot be generic"))
    }
    if f.params != [.float, .float, .float] || f.ret != .adt("Vec4", []) {
        issues.append(ShaderIssue(range: decl.nameRange,
                                  message: "a pixel function looks like fn \(entry)(x: Float, y: Float, t: Float) -> Vec4"))
    }

    var done = Set<String>()
    var stack: [String] = []

    func note(_ r: SourceRange, _ m: String) { issues.append(ShaderIssue(range: r, message: m)) }

    func visitFn(_ name: String) {
        if done.contains(name) { return }
        guard let info = prog.fns[name], let d = info.decl else { return }
        stack.append(name)
        defer { stack.removeLast(); done.insert(name) }
        if !info.typeParams.isEmpty { note(d.nameRange, "'\(name)' is generic, and generic functions are not available in shaders") }
        for (i, p) in d.params.enumerated() where i < info.params.count {
            if !shaderValueType(prog, info.params[i]) {
                note(p.range, "parameter '\(p.name)' holds \(describe(info.params[i])), which are not available in shaders")
            }
        }
        if info.ret != .unit && !shaderValueType(prog, info.ret) {
            note(d.nameRange, "'\(name)' returns \(describe(info.ret)), which are not available in shaders")
        }
        block(d.body)
    }

    func block(_ b: Block) {
        for s in b.stmts {
            switch s {
            case .letStmt(_, _, _, let value, let range, let box):
                let before = issues.count
                expr(value)
                // If the value already has a reason to be rejected, that is the useful message.
                if issues.count == before, let t = box.info?.type, !shaderValueType(prog, t) {
                    note(range, t == .unit ? "a variable cannot hold nothing" : "a variable cannot hold \(describe(t)) in a shader")
                }
            case .expr(let e): expr(e)
            }
        }
        if let t = b.tail { expr(t) }
    }

    func place(_ e: Expr) {
        switch e.kind {
        case .ident:
            if case .local? = e.resolution { return }
            if case .global? = e.resolution { note(e.range, "global variables are not available in shaders; pass the value in or use a local") }
            else { note(e.range, "this cannot be assigned to in a shader") }
        case .field(let base, _): place(base)
        case .index(let base, let i): note(e.range, "arrays are not available in shaders"); expr(base); expr(i)
        default: note(e.range, "this cannot be assigned to in a shader")
        }
    }

    func expr(_ e: Expr) {
        switch e.kind {
        case .intLit, .floatLit, .boolLit, .breakExpr, .continueExpr, .error: break
        case .stringLit: note(e.range, "strings are not available in shaders")
        case .ident(let n):
            switch e.resolution {
            case .local?: break
            case .global?: note(e.range, "global variables are not available in shaders; pass the value in or use a local")
            case .function?, .builtin?: note(e.range, "'\(n)' used as a value; function values are not available in shaders")
            case .enumCase?: note(e.range, "enums are not available in shaders")
            case .structCtor?: note(e.range, "a struct must be built with its fields, like \(n)(field: value)")
            case nil: break
            }
        case .unary(_, let x): expr(x)
        case .binary(let op, let a, let b):
            expr(a); expr(b)
            if op == .eq || op == .ne {
                switch a.ty {
                case .int, .float, .bool, .never: break
                default: note(e.range, "only numbers and booleans can be compared in a shader")
                }
            }
        case .assign(let target, _, let value):
            place(target); expr(value)
        case .call(let callee, let args):
            for a in args { expr(a.value) }
            guard case .ident(let n) = callee.kind else {
                note(callee.range, "closures and function values are not available in shaders"); return
            }
            switch callee.resolution {
            case .function(let name)?:
                if let at = stack.firstIndex(of: name) {
                    let loop = (stack[at...] + [name]).joined(separator: " -> ")
                    note(e.range, "recursion is not available in shaders (\(loop))")
                } else { visitFn(name) }
            case .builtin(let name)?:
                if !shaderBuiltins.contains(name) { note(callee.range, "'\(name)' is not available in shaders") }
            case .structCtor(let name)?:
                if !shaderValueType(prog, .adt(name, [])) { note(callee.range, "'\(name)' holds values that are not available in shaders") }
            case .enumCase?: note(callee.range, "enums are not available in shaders")
            default: note(callee.range, "'\(n)' is a closure or function value, which is not available in shaders")
            }
        case .index(let a, let i): note(e.range, "arrays are not available in shaders"); expr(a); expr(i)
        case .field(let a, _):
            if case .enumCase? = e.resolution { note(e.range, "enums are not available in shaders") } else { expr(a) }
        case .tuple(let xs):
            if !xs.isEmpty { note(e.range, "tuples are not available in shaders") }
            for x in xs { expr(x) }
        case .array(let xs): note(e.range, "arrays are not available in shaders"); for x in xs { expr(x) }
        case .cast(let x, _): expr(x)
        case .ifExpr(let c, let t, let el):
            expr(c); block(t); if let el = el { expr(el) }
        case .match(let s, let arms):
            note(e.range, "match is not available in shaders; use if")
            expr(s)
            for a in arms { if let g = a.guardExpr { expr(g) }; expr(a.body) }
        case .block(let b): block(b)
        case .closure(_, _, let body):
            note(e.range, "closures are not available in shaders"); block(body)
        case .range(let a, let b): note(e.range, "a range can only be used in a for loop"); expr(a); expr(b)
        case .whileLoop(let c, let b): expr(c); block(b)
        case .forLoop(_, let lo, let hi, let b, _): expr(lo); expr(hi); block(b)
        case .returnExpr(let x): if let x = x { expr(x) }
        }
    }

    if issues.isEmpty || f.decl != nil { stack = []; visitFn(entry) }
    // Report in source order, once per place.
    var seen = Set<String>()
    return issues.sorted { $0.range.start < $1.range.start }.filter { seen.insert("\($0.range.start):\($0.message)").inserted }
}
