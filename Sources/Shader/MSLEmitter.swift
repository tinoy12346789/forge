import Foundation

// Emits Metal Shading Language from the typed AST of a shader-subset program (see ShaderCheck.swift).
//
// Forge is expression-oriented and MSL is not, so each expression is emitted as a list of statements plus a
// small pure C expression for its value. `if` and blocks used as values go through a temporary.
//
// What matches the CPU exactly: Int arithmetic wraps, `/` and `%` follow the interpreter (including MIN / -1),
// shifts mask the amount to 6 bits, Float to Int saturates, and fract, mix, clamp, min, max and abs use the
// interpreter's own formulas rather than MSL's. What differs, and cannot be helped:
//  - Float is 32-bit here and 64-bit on the CPU, so images agree to a tolerance, not bit for bit.
//  - Division or remainder by zero gives 0 here; on the CPU it is a trap.
//  - A loop stops after `shaderLoopLimit` passes, so a runaway loop cannot hang the GPU.

let shaderLoopLimit = 1_000_000

struct EmittedShader {
    var source: String          // the whole Metal source
    var kernelName: String      // the compute kernel that fills a pixel buffer
    var entryName: String       // the Forge function it calls
}

struct ShaderEmitError: Error, CustomStringConvertible {
    var issues: [ShaderIssue]
    var description: String { issues.map { $0.message }.joined(separator: "; ") }
}

private let mslPrelude = """
#include <metal_stdlib>
using namespace metal;

static inline long f_add(long a, long b) { return (long)((ulong)a + (ulong)b); }
static inline long f_sub(long a, long b) { return (long)((ulong)a - (ulong)b); }
static inline long f_mul(long a, long b) { return (long)((ulong)a * (ulong)b); }
static inline long f_neg(long a) { return (long)(0UL - (ulong)a); }
static inline long f_div(long a, long b) { if (b == 0) return 0; if (b == -1) return f_neg(a); return a / b; }
static inline long f_rem(long a, long b) { if (b == 0 || b == -1) return 0; return a % b; }
static inline long f_shl(long a, long b) { return (long)((ulong)a << (ulong)(b & 63)); }
static inline long f_shr(long a, long b) { return a >> (b & 63); }
static inline long f_f2i(float x) {
    if (x != x) return 0;
    if (x >= 9.223372036854775807e18f) return 9223372036854775807L;
    if (x <= -9.223372036854775808e18f) return (-9223372036854775807L - 1L);
    return (long)x;
}
static inline float f_min(float x, float y) { return y < x ? y : x; }
static inline float f_max(float x, float y) { return y > x ? y : x; }
static inline long f_min(long x, long y) { return y < x ? y : x; }
static inline long f_max(long x, long y) { return y > x ? y : x; }
static inline float f_abs(float x) { return fabs(x); }
static inline long f_abs(long x) { return x < 0 ? f_neg(x) : x; }
static inline float f_fract(float x) { return x - floor(x); }
static inline float f_mix(float x, float y, float t) { return x + (y - x) * t; }
static inline float f_clamp(float x, float lo, float hi) { float m = lo > x ? lo : x; return m < hi ? m : hi; }

"""

func emitMSL(_ prog: CheckedProgram, entry: String) throws -> EmittedShader {
    let issues = checkShader(prog, entry: entry)
    if !issues.isEmpty { throw ShaderEmitError(issues: issues) }
    let e = MSLEmitter(prog)
    return try e.emit(entry: entry)
}

private final class MSLEmitter {
    let prog: CheckedProgram
    var structsDone = Set<String>()
    var structText: [String] = []
    var fnsDone = Set<String>()
    var fnText: [String] = []

    init(_ prog: CheckedProgram) { self.prog = prog }

    func emit(entry: String) throws -> EmittedShader {
        try function(entry)
        var out = mslPrelude
        out += "struct ForgeParams { uint width; uint height; float t; };\n\n"
        out += structText.joined(separator: "\n") + "\n"
        out += fnText.joined(separator: "\n")
        out += """

        kernel void forge_render(device float4* pixels [[buffer(0)]], constant ForgeParams& p [[buffer(1)]],
                                 uint2 gid [[thread_position_in_grid]]) {
            if (gid.x >= p.width || gid.y >= p.height) return;
            float x = (float(gid.x) + 0.5f) / float(p.width);
            float y = (float(gid.y) + 0.5f) / float(p.height);
            S_Vec4 c = f_\(entry)(x, y, p.t);
            pixels[gid.y * p.width + gid.x] = float4(c.r, c.g, c.b, c.a);
        }

        """
        return EmittedShader(source: out, kernelName: "forge_render", entryName: entry)
    }

    // MARK: types

    func ctype(_ t: Type) -> String? {
        switch t {
        case .int: return "long"
        case .float: return "float"
        case .bool: return "bool"
        case .adt(let n, _): declareStruct(n); return "S_\(n)"
        default: return nil          // unit and never carry no value
        }
    }

    func declareStruct(_ name: String) {
        guard structsDone.insert(name).inserted, let s = prog.structs[name] else { return }
        var body = ""
        for f in s.fields { body += "    \(ctype(f.type) ?? "float") \(f.name);\n" }   // a field's own struct is declared first
        structText.append("struct S_\(name) {\n\(body)};")
    }

    // MARK: functions

    func function(_ name: String) throws {
        guard fnsDone.insert(name).inserted, let info = prog.fns[name], let d = info.decl else { return }
        let ctx = FnEmitter(self)
        var params: [String] = []
        for (i, p) in d.paramInfos.enumerated() {
            params.append("\(ctype(info.params[i]) ?? "float") \(ctx.local(p))")
        }
        ctx.indent = 1
        let value = ctx.block(d.body)
        if let ret = ctype(info.ret) {
            if let v = value { ctx.line("return \(v);") }
            else if !ctx.diverged(d.body) { ctx.line("return \(ret){};") }
        }
        let head = "static \(ctype(info.ret) ?? "void") f_\(name)(\(params.joined(separator: ", "))) {"
        // Callees were emitted while the body was written, so they are already ahead of this function.
        fnText.append(([head] + ctx.lines + ["}", ""]).joined(separator: "\n"))
    }
}

private final class FnEmitter {
    let owner: MSLEmitter
    var lines: [String] = []
    var indent = 0
    var temps = 0
    init(_ o: MSLEmitter) { owner = o }

    func line(_ s: String) { lines.append(String(repeating: "    ", count: indent) + s) }
    func local(_ v: VarInfo) -> String { "\(v.name)_\(v.id)" }
    func temp() -> String { temps += 1; return "t\(temps)" }

    /// Runs `body` and returns the lines it produced instead of keeping them.
    func capture<T>(_ body: () -> T) -> ([String], T) {
        let saved = lines
        lines = []
        let r = body()
        let got = lines
        lines = saved
        return (got, r)
    }

    /// True if the block's last statement is something that never finishes normally, like a `return`.
    func diverged(_ b: Block) -> Bool {
        if let t = b.tail { return t.ty == .never }
        if case .expr(let e)? = b.stmts.last { return e.ty == .never }
        return false
    }

    // MARK: blocks and statements

    /// Emits the statements of a block and returns its value, or nil if it has none.
    func block(_ b: Block) -> String? {
        for s in b.stmts {
            switch s {
            case .letStmt(_, _, _, let value, _, let box):
                let v = expr(value)
                if let info = box.info, let t = owner.ctype(info.type), let v = v { line("\(t) \(local(info)) = \(v);") }
            case .expr(let e): _ = expr(e)
            }
        }
        if let t = b.tail { return expr(t) }
        return nil
    }

    // MARK: expressions

    /// Evaluates the expressions in order and returns a string for each. If a later one needs statements, the
    /// earlier ones are saved in temporaries first, so that what they read cannot change underneath them.
    func ordered(_ es: [Expr]) -> [String] {
        var out: [String] = []
        var saved = Set<Int>()
        for (i, e) in es.enumerated() {
            let (ls, s) = capture { expr(e) }
            if !ls.isEmpty {
                for j in out.indices where !saved.contains(j) {
                    if let t = owner.ctype(es[j].ty) {
                        let n = temp()
                        line("\(t) \(n) = \(out[j]);")
                        out[j] = n
                        saved.insert(j)
                    }
                }
                lines += ls
            }
            _ = i
            out.append(s ?? "0")
        }
        return out
    }

    func lvalue(_ e: Expr) -> String {
        switch e.kind {
        case .ident:
            if case .local(let v)? = e.resolution { return local(v) }
            return "0"
        case .field(let base, let name): return "\(lvalue(base)).\(name)"
        default: return "0"
        }
    }

    func binaryText(_ op: BinaryOp, _ type: Type, _ l: String, _ r: String) -> String {
        if type == .int {
            switch op {
            case .add: return "f_add(\(l), \(r))"
            case .sub: return "f_sub(\(l), \(r))"
            case .mul: return "f_mul(\(l), \(r))"
            case .div: return "f_div(\(l), \(r))"
            case .rem: return "f_rem(\(l), \(r))"
            case .shl: return "f_shl(\(l), \(r))"
            case .shr: return "f_shr(\(l), \(r))"
            default: break
            }
        }
        return "(\(l) \(op.rawValue) \(r))"
    }

    func floatLiteral(_ d: Double) -> String {
        var s = "\(Float(d))"
        if !s.contains(".") && !s.contains("e") && !s.contains("n") { s += ".0" }
        if s.contains("inf") { return d < 0 ? "(-INFINITY)" : "INFINITY" }
        if s.contains("nan") { return "NAN" }
        return s + "f"
    }

    /// Emits the statements for `e` and returns a pure C expression for its value, or nil if it has none.
    @discardableResult
    func expr(_ e: Expr) -> String? {
        switch e.kind {
        case .intLit(let v):
            if v == Int64.min { return "(-9223372036854775807L - 1L)" }
            return v < 0 ? "(\(v)L)" : "\(v)L"
        case .floatLit(let d): return d < 0 ? "(\(floatLiteral(d)))" : floatLiteral(d)
        case .boolLit(let b): return b ? "true" : "false"
        case .ident:
            if case .local(let v)? = e.resolution { return local(v) }
            return "0"
        case .unary(let op, let x):
            let v = expr(x) ?? "0"
            switch op {
            case .not: return "(!\(v))"
            case .neg: return x.ty == .int ? "f_neg(\(v))" : "(-\(v))"
            }
        case .binary(let op, let a, let b):
            if op == .and || op == .or {
                let l = expr(a) ?? "false"
                let (ls, r) = capture { expr(b) }
                let rv = r ?? "false"
                if ls.isEmpty { return "(\(l) \(op.rawValue) \(rv))" }
                let t = temp()
                line("bool \(t) = \(l);")
                line(op == .and ? "if (\(t)) {" : "if (!\(t)) {")
                indent += 1
                for l in ls { lines.append("    " + l) }
                line("\(t) = \(rv);")
                indent -= 1
                line("}")
                return t
            }
            let v = ordered([a, b])
            return binaryText(op, a.ty, v[0], v[1])
        case .assign(let target, let op, let value):
            let v = expr(value) ?? "0"
            let lv = lvalue(target)
            if let op = op { line("\(lv) = \(binaryText(op, target.ty, lv, v));") }
            else { line("\(lv) = \(v);") }
            return nil
        case .call(let callee, let args):
            return call(e, callee, args)
        case .field(let base, let name):
            let b = expr(base) ?? "0"
            return "\(b).\(name)"
        case .tuple: return nil
        case .cast(let x, _):
            let v = expr(x) ?? "0"
            switch (x.ty, e.ty) {
            case (.int, .float): return "float(\(v))"
            case (.float, .int): return "f_f2i(\(v))"
            default: return v
            }
        case .ifExpr(let cond, let then, let els):
            let c = expr(cond) ?? "false"
            let result = owner.ctype(e.ty)
            let t = result != nil ? temp() : nil
            if let result = result, let t = t { line("\(result) \(t);") }
            line("if (\(c)) {")
            indent += 1
            let tv = block(then)
            if let t = t, let tv = tv { line("\(t) = \(tv);") }
            indent -= 1
            if let els = els {
                line("} else {")
                indent += 1
                let ev = expr(els)
                if let t = t, let ev = ev { line("\(t) = \(ev);") }
                indent -= 1
            }
            line("}")
            return t
        case .block(let b): return block(b)
        case .whileLoop(let cond, let body):
            let guardVar = temp()
            line("{")
            indent += 1
            line("long \(guardVar) = 0;")
            line("while (true) {")
            indent += 1
            let c = expr(cond) ?? "false"
            line("if (!\(c)) break;")
            line("if (++\(guardVar) > \(shaderLoopLimit)) break;")
            _ = block(body)
            indent -= 1
            line("}")
            indent -= 1
            line("}")
            return nil
        case .forLoop(_, let lo, let hi, let body, let box):
            let v = ordered([lo, hi])
            let loVar = temp(), hiVar = temp(), guardVar = temp()
            line("{")
            indent += 1
            line("long \(loVar) = \(v[0]); long \(hiVar) = \(v[1]); long \(guardVar) = 0;")
            let name = box.info.map { local($0) } ?? temp()
            line("for (long \(name) = \(loVar); \(name) < \(hiVar); ++\(name)) {")
            indent += 1
            line("if (++\(guardVar) > \(shaderLoopLimit)) break;")
            _ = block(body)
            indent -= 1
            line("}")
            indent -= 1
            line("}")
            return nil
        case .returnExpr(let x):
            if let x = x, let v = expr(x) { line("return \(v);") } else { line("return;") }
            return nil
        case .breakExpr: line("break;"); return nil
        case .continueExpr: line("continue;"); return nil
        default:
            return "0"      // the checker rejects everything else before the emitter runs
        }
    }

    func call(_ e: Expr, _ callee: Expr, _ args: [CallArg]) -> String? {
        switch callee.resolution {
        case .function(let name)?:
            try? owner.function(name)
            let v = ordered(args.map { $0.value })
            let text = "f_\(name)(\(v.joined(separator: ", ")))"
            if owner.ctype(e.ty) == nil { line("\(text);"); return nil }
            return text
        case .builtin(let name)?:
            let v = ordered(args.map { $0.value })
            switch name {
            case "sin", "cos", "sqrt", "floor": return "\(name)(\(v[0]))"
            case "fract", "mix", "clamp", "min", "max", "abs": return "f_\(name)(\(v.joined(separator: ", ")))"
            default: return "0"
            }
        case .structCtor(let name)?:
            let v = ordered(args.map { $0.value })
            guard let s = prog(name) else { return "0" }
            var byField: [String: String] = [:]
            for (i, a) in args.enumerated() { if let l = a.label { byField[l] = v[i] } }
            let inits = s.fields.map { byField[$0.name] ?? "0" }
            return "S_\(name){\(inits.joined(separator: ", "))}"
        default:
            return "0"
        }
    }

    func prog(_ name: String) -> StructInfo? { owner.prog.structs[name] }
}
