import Foundation

// Differential fuzzing: random, type-correct, terminating programs run on the tree interpreter, the IR evaluator
// (before and after optimisation) and machine code. Output, result and trap must be identical everywhere.
//
// The generator builds programs from the types it knows (Int, Float, Bool, String, [Int], a struct, a generic struct,
// two enums, one of them generic, closures) so nearly every program compiles; a program that does not compile is
// reported as a failure, since that is a generator bug. Every loop has a literal bound and recursion is bounded, so
// every program finishes. A small share of operations is deliberately unguarded (division, indexing), so traps are
// compared too.
//
// FORGE_FUZZ_COUNT and FORGE_FUZZ_SEED change how many programs run and where the numbering starts. A failure
// prints the seed on the program's first line.

private enum K: CaseIterable { case int, float, bool, str, arr, pt, shape, opt }

private struct V { var name: String; var kind: K; var mutable: Bool }
private struct Fn { var name: String; var params: [K]; var ret: K; var bounded: Bool = false }

final class FuzzGen {
    private var rng: TestRNG
    private var env: [V] = []
    private var fns: [Fn] = []
    private var counter = 0
    private var lines: [String] = []
    private var indent = 1
    private var loopDepth = 0
    private var inLoop = false

    init(seed: UInt64) { rng = TestRNG(seed &+ 0x9E37_79B9) }

    // MARK: random helpers

    private func below(_ n: Int) -> Int { rng.below(n) }
    private func chance(_ percent: Int) -> Bool { below(100) < percent }
    private func pick<T>(_ xs: [T]) -> T { xs[below(xs.count)] }
    private func fresh(_ prefix: String) -> String { counter += 1; return "\(prefix)\(counter)" }
    private func emit(_ s: String) { lines.append(String(repeating: "    ", count: indent) + s) }

    private func vars(_ k: K, mutable: Bool = false) -> [V] { env.filter { $0.kind == k && (!mutable || $0.mutable) } }

    // MARK: expressions

    private func int(_ d: Int) -> String {
        let atoms = ["0", "1", "2", "3", "7", "10", "255", "(-1)", "(-5)", "1000", "123456789", "9223372036854775807", "(-9223372036854775807 - 1)", "63", "64", "65"]
        let vs = vars(.int)
        if d <= 0 || chance(15) {
            if !vs.isEmpty && chance(60) { return pick(vs).name }
            if chance(10) { return "g0" }
            return pick(atoms)
        }
        switch below(21) {
        case 0, 1, 2: return "(\(int(d - 1)) \(pick(["+", "-", "*"])) \(int(d - 1)))"
        case 3: return chance(85) ? "(\(int(d - 1)) \(pick(["/", "%"])) (\(int(d - 1)) | 1))" : "(\(int(d - 1)) \(pick(["/", "%"])) \(int(d - 1)))"
        case 4: return "(\(int(d - 1)) \(pick(["&", "|", "^"])) \(int(d - 1)))"
        case 5: return "(\(int(d - 1)) \(pick(["<<", ">>"])) \(int(d - 1)))"
        case 6: return "(-\(int(d - 1)))"
        case 7: return "(if \(bool(d - 1)) { \(int(d - 1)) } else { \(int(d - 1)) })"
        case 8: return call(.int, d)
        case 9:
            guard let a = vars(.arr).randomElementUsing(&rng) else { return int(0) }
            return chance(92) ? "\(a.name)[(\(int(d - 1)) & 1)]" : "\(a.name)[\(int(d - 1))]"
        case 10:
            guard let a = vars(.arr).randomElementUsing(&rng) else { return int(0) }
            return "len(\(a.name))"
        case 11: return "(\(float(d - 1)) as Int)"
        case 12: return "\(pt(d - 1)).x"
        case 13:
            let id = fresh("")
            return "(match \(shape(d - 1)) { Dot => \(int(d - 1)), Circle(r\(id)) => (r\(id) + \(int(d - 1))), Rect(w\(id), h\(id)) => (w\(id) * h\(id)), })"
        case 14:
            let id = fresh("")
            return "(match \(opt(d - 1)) { No => \(int(d - 1)), Yes(v\(id)) => (v\(id) - \(int(d - 1))), })"
        case 15: return pick(["apply", "twice"]) + "(\(closure(d - 1)), \(int(d - 1)))"
        case 16: return "pick(\(int(d - 1)), \(int(d - 1)), \(bool(d - 1)))"
        case 17: return "Box(v: \(int(d - 1)), n: \(int(d - 1))).\(pick(["v", "n"]))"
        case 18: return "len(\(str(d - 1)))"
        case 19:
            if let r = fns.first(where: { $0.bounded }) { return "\(r.name)((\(int(d - 1)) & 7), \(int(d - 1)))" }
            return int(d - 1)
        default: return "(\(int(d - 1)) \(pick(["+", "-"])) \(int(d - 1)))"
        }
    }

    private func float(_ d: Int) -> String {
        let atoms = ["0.0", "0.5", "1.0", "1.5", "(-2.25)", "100.0", "0.001", "3.14159", "(-0.0)", "1e10"]
        let vs = vars(.float)
        if d <= 0 || chance(15) {
            if !vs.isEmpty && chance(60) { return pick(vs).name }
            return pick(atoms)
        }
        switch below(16) {
        case 0, 1, 2: return "(\(float(d - 1)) \(pick(["+", "-", "*", "/"])) \(float(d - 1)))"
        case 3: return "(-\(float(d - 1)))"
        case 4: return "(if \(bool(d - 1)) { \(float(d - 1)) } else { \(float(d - 1)) })"
        case 5: return "(\(int(d - 1)) as Float)"
        case 6: return "sqrt(abs(\(float(d - 1))))"
        case 7: return pick(["sin", "cos", "floor", "abs"]) + "(\(float(d - 1)))"
        case 8: return pick(["min", "max"]) + "(\(float(d - 1)), \(float(d - 1)))"
        case 9: return "clamp(\(float(d - 1)), \(float(d - 1)), \(float(d - 1)))"
        case 10: return "mix(\(float(d - 1)), \(float(d - 1)), \(float(d - 1)))"
        case 11: return "fract(\(float(d - 1)))"
        case 12: return "\(pt(d - 1)).y"
        case 13: return call(.float, d)
        case 14: return "pick(\(float(d - 1)), \(float(d - 1)), \(bool(d - 1)))"
        default: return "(\(float(d - 1)) * \(float(d - 1)))"
        }
    }

    private func bool(_ d: Int) -> String {
        let vs = vars(.bool)
        if d <= 0 || chance(15) {
            if !vs.isEmpty && chance(60) { return pick(vs).name }
            return pick(["true", "false"])
        }
        switch below(9) {
        case 0, 1: return "(\(int(d - 1)) \(pick(["<", "<=", ">", ">=", "==", "!="])) \(int(d - 1)))"
        case 2: return "(\(float(d - 1)) \(pick(["<", "<=", ">", ">=", "==", "!="])) \(float(d - 1)))"
        case 3: return "(\(bool(d - 1)) && \(bool(d - 1)))"
        case 4: return "(\(bool(d - 1)) || \(bool(d - 1)))"
        case 5: return "(!\(bool(d - 1)))"
        case 6: return "(\(str(d - 1)) \(pick(["==", "!="])) \(str(d - 1)))"
        case 7: return call(.bool, d)
        default: return "(\(int(d - 1)) \(pick(["<", ">"])) \(int(d - 1)))"
        }
    }

    private func str(_ d: Int) -> String {
        let vs = vars(.str)
        if d <= 0 || chance(30) {
            if !vs.isEmpty && chance(50) { return pick(vs).name }
            return pick(["\"\"", "\"a\"", "\"bc\"", "\"hello\"", "\"x y\""])
        }
        switch below(3) {
        case 0: return "(\(str(d - 1)) + \(str(d - 1)))"
        case 1: return "toString(\(int(d - 1)))"
        default: return "(if \(bool(d - 1)) { \(str(d - 1)) } else { \(str(d - 1)) })"
        }
    }

    private func arr(_ d: Int) -> String {
        "[" + (0..<(2 + below(3))).map { _ in int(max(0, d - 1)) }.joined(separator: ", ") + "]"
    }

    private func pt(_ d: Int) -> String {
        let vs = vars(.pt)
        if !vs.isEmpty && chance(40) { return pick(vs).name }
        return "Pt(x: \(int(max(0, d - 1))), y: \(float(max(0, d - 1))))"
    }

    private func shape(_ d: Int) -> String {
        let vs = vars(.shape)
        if !vs.isEmpty && chance(40) { return pick(vs).name }
        switch below(3) {
        case 0: return "Dot"
        case 1: return "Circle(\(int(max(0, d - 1))))"
        default: return "Rect(\(int(max(0, d - 1))), \(int(max(0, d - 1))))"
        }
    }

    /// An `Opt<Int>`. The bare `No` gets its type from an annotated `let`, so it only appears there.
    private func opt(_ d: Int) -> String {
        let vs = vars(.opt)
        if !vs.isEmpty && chance(40) { return pick(vs).name }
        return "Yes(\(int(max(0, d - 1))))"
    }

    private func closure(_ d: Int) -> String {
        let q = fresh("q")
        env.append(V(name: q, kind: .int, mutable: false))
        defer { env.removeLast() }
        return "{ \(q) in \(int(d)) }"
    }

    private func expr(_ k: K, _ d: Int) -> String {
        switch k {
        case .int: return int(d)
        case .float: return float(d)
        case .bool: return bool(d)
        case .str: return str(d)
        case .arr: return arr(d)
        case .pt: return pt(d)
        case .shape: return shape(d)
        case .opt: return opt(d)
        }
    }

    /// A call of an earlier function that returns `k`.
    private func call(_ k: K, _ d: Int) -> String {
        let candidates = fns.filter { $0.ret == k && !$0.bounded }
        guard let f = candidates.randomElementUsing(&rng) else { return expr(k, 0) }
        return "\(f.name)(" + f.params.map { expr($0, d - 1) }.joined(separator: ", ") + ")"
    }

    // MARK: statements

    private func block(_ n: Int, _ d: Int) {
        let saved = env.count
        for _ in 0..<n { statement(d) }
        env.removeLast(env.count - saved)
    }

    private func statement(_ d: Int) {
        switch below(14) {
        case 0, 1:
            let n = fresh("a"), k = pick([K.int, .int, .float, .bool, .str, .arr, .pt, .shape, .opt])
            emit(k == .opt ? "let \(n): Opt<Int> = \(chance(30) ? "No" : opt(3))" : "let \(n) = \(expr(k, 3))")
            env.append(V(name: n, kind: k, mutable: false))
        case 2, 3:
            let n = fresh("v"), k = pick([K.int, .int, .float, .bool, .str, .arr])
            emit("var \(n) = \(expr(k, 3))")
            env.append(V(name: n, kind: k, mutable: true))
        case 4, 5:
            let k = pick([K.int, .int, .float, .bool, .str, .arr])
            guard let v = vars(k, mutable: true).randomElementUsing(&rng) else { statement(d); return }
            switch k {
            case .int: emit(chance(50) ? "\(v.name) = \(int(3))" : "\(v.name) \(pick(["+=", "-=", "*="])) \(int(2))")
            case .float: emit(chance(50) ? "\(v.name) = \(float(3))" : "\(v.name) \(pick(["+=", "-=", "*="])) \(float(2))")
            case .bool: emit("\(v.name) = \(bool(3))")
            case .str: emit(chance(50) ? "\(v.name) = \(str(2))" : "\(v.name) += \(str(2))")
            default:
                switch below(3) {
                case 0: emit("push(\(v.name), \(int(2)))")
                case 1: emit("\(v.name)[(\(int(2)) & 1)] = \(int(2))")
                default: emit("\(v.name) = \(arr(2))")
                }
            }
        case 6:
            emit("g0 \(pick(["+=", "-=", "="])) \(int(2))")
        case 7, 8:
            emit("print(\(expr(pick([K.int, .int, .float, .bool, .str]), 3)))")
        case 9:
            guard d > 0 else { statement(0); return }
            emit("if \(bool(3)) {"); indent += 1; block(1 + below(3), d - 1); indent -= 1
            if chance(60) { emit("} else {"); indent += 1; block(1 + below(2), d - 1); indent -= 1 }
            emit("}")
        case 10:
            guard d > 0, loopDepth < 2 else { statement(0); return }
            let i = fresh("i")
            emit("for \(i) in 0..\(1 + below(6)) {")
            indent += 1; loopDepth += 1
            let was = inLoop; inLoop = true
            env.append(V(name: i, kind: .int, mutable: false))
            block(1 + below(3), d - 1)
            env.removeLast()
            inLoop = was
            loopDepth -= 1; indent -= 1
            emit("}")
        case 11:
            guard d > 0, loopDepth < 2 else { statement(0); return }
            let w = fresh("w")
            emit("var \(w) = 0")
            emit("while \(w) < \(1 + below(6)) {")
            indent += 1; loopDepth += 1
            let was = inLoop; inLoop = true
            emit("\(w) += 1")
            block(1 + below(3), d - 1)
            inLoop = was
            loopDepth -= 1; indent -= 1
            emit("}")
        case 12:
            guard d > 0 else { statement(0); return }
            if inLoop && chance(50) { emit("if \(bool(2)) { \(pick(["break", "continue"])) }"); return }
            emit("match \(shape(2)) {")
            indent += 1
            let r = fresh("r"), w = fresh("w"), h = fresh("h")
            emit("Dot => print(\(int(2))),")
            emit("Circle(\(r)) => print(\(r) + \(int(2))),")
            emit("Rect(\(w), \(h)) => print(\(w) * \(h)),")
            indent -= 1
            emit("}")
        default:
            if let p = vars(.pt).randomElementUsing(&rng) { emit("\(p.name).\(pick(["x", "y"]) == "x" ? "x = \(int(2))" : "y = \(float(2))")") }
            else { emit("print(\(int(2)))") }
        }
    }

    // MARK: whole programs

    private func function(_ index: Int) {
        let name = "f\(index)"
        let params = (0..<(1 + below(3))).map { _ in pick([K.int, .int, .float, .bool, .arr]) }
        let ret = pick([K.int, .int, .float, .bool])
        let saved = env
        env = []
        var sig: [String] = []
        for (i, k) in params.enumerated() {
            let p = "p\(i)"
            sig.append("\(p): \(typeName(k))")
            env.append(V(name: p, kind: k, mutable: false))
        }
        emit("fn \(name)(\(sig.joined(separator: ", "))) -> \(typeName(ret)) {")
        indent += 1
        block(below(4), 2)
        if chance(20) { emit("if \(bool(2)) { return \(expr(ret, 2)) }") }
        emit(expr(ret, 3))
        indent -= 1
        emit("}")
        fns.append(Fn(name: name, params: params, ret: ret))
        env = saved
    }

    private func typeName(_ k: K) -> String {
        switch k {
        case .int: return "Int"
        case .float: return "Float"
        case .bool: return "Bool"
        case .str: return "String"
        case .arr: return "[Int]"
        case .pt: return "Pt"
        case .shape: return "Shape"
        case .opt: return "Opt<Int>"
        }
    }

    func program() -> String {
        lines = []
        indent = 0
        emit("struct Pt { var x: Int; var y: Float }")
        emit("struct Box<T> { var v: T; var n: Int }")
        emit("enum Shape { Dot; Circle(Int); Rect(Int, Int) }")
        emit("enum Opt<T> { No; Yes(T) }")
        emit("fn pick<T>(a: T, b: T, c: Bool) -> T { if c { a } else { b } }")
        emit("fn apply(f: (Int) -> Int, x: Int) -> Int { f(x) }")
        emit("fn twice(f: (Int) -> Int, x: Int) -> Int { f(f(x)) }")
        emit("var g0 = \(pick(["0", "3", "-7"]))")
        for i in 0..<(below(4)) { function(i) }
        if chance(30) {
            // bounded recursion: the depth argument is always masked to 0...7 at the call
            env = [V(name: "n", kind: .int, mutable: false), V(name: "acc", kind: .int, mutable: false)]
            emit("fn rec(n: Int, acc: Int) -> Int {")
            indent += 1
            emit("if n <= 0 { acc } else { rec(n - 1, \(int(3))) }")
            indent -= 1
            emit("}")
            fns.append(Fn(name: "rec", params: [.int, .int], ret: .int, bounded: true))
            env = []
        }
        env = []
        let ret = pick([K.int, .int, .int, .float, .bool])
        emit("fn main() -> \(typeName(ret)) {")
        indent += 1
        block(2 + below(6), 3)
        emit(expr(ret, 3))
        indent -= 1
        emit("}")
        return lines.joined(separator: "\n") + "\n"
    }
}

private extension Array {
    func randomElementUsing(_ rng: inout TestRNG) -> Element? { isEmpty ? nil : self[rng.below(count)] }
}

func fuzzTests(_ t: TestRunner) {
    let env = ProcessInfo.processInfo.environment
    let count = Int(env["FORGE_FUZZ_COUNT"] ?? "") ?? 10_000
    let first = UInt64(env["FORGE_FUZZ_SEED"] ?? "") ?? 1
    let show = Int(env["FORGE_FUZZ_SHOW"] ?? "")
    t.test("fuzz.differential") {
        var bad = 0, trapped = 0, lineTotal = 0
        var results = Set<String>()
        let before = t.failed
        let started = Date()
        for k in 0..<count {
            let seed = first + UInt64(k)
            let src = "// fuzz seed \(seed)\n" + FuzzGen(seed: seed).program()
            if show == k { print(src) }
            lineTotal += src.utf8.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
            if let got = compareBackends(t, src) {
                if got.hasPrefix("trap") { trapped += 1 }
                results.insert(got)
            }
            if t.failed != before + bad {
                bad = t.failed - before
                if bad >= 5 { t.check(false, "stopping after \(bad) failing checks, at seed \(seed)"); return }
            }
        }
        print("fuzz: \(count) programs from seed \(first), \(trapped) ended in a trap, \(results.count) different results, "
              + "\(lineTotal / max(1, count)) lines each, \(Int(Date().timeIntervalSince(started))) s")
        // a generator that stopped producing variety or traps would pass vacuously
        if count >= 200 {
            t.check(trapped * 100 >= count && trapped * 100 <= count * 60, "traps are \(trapped) of \(count)")
            t.check(results.count * 10 >= count, "only \(results.count) different results in \(count) programs")
        }
    }
}
