import Foundation

/// Statement shapes that once broke debug builds.
let debugRegressionPrograms: [(String, String)] = [
    ("let inside a loop, used by an if",
     "fn main() -> Int {\n var best = 0\n var n = 1\n while n < 30 {\n  let s = n * 2\n  if s > best { best = s }\n  n += 1\n }\n best\n}\n"),
    ("let inside a loop, no if",
     "fn main() -> Int {\n var n = 1\n while n < 5 {\n  let s = n * 2\n  n += s\n }\n n\n}\n"),
    ("call result in a loop",
     "fn f(a: Int) -> Int { a + 1 }\nfn main() -> Int {\n var n = 1\n while n < 5 {\n  let s = f(n)\n  n = s\n }\n n\n}\n"),
    ("if inside a loop with assignment in both arms",
     "fn main() -> Int {\n var x = 27\n var steps = 0\n while x != 1 {\n  if x % 2 == 0 { x = x / 2 } else { x = x * 3 + 1 }\n  steps += 1\n }\n steps\n}\n"),
    ("let after the loop",
     "fn main() -> Int {\n var n = 0\n while n < 3 { n += 1 }\n let r = n * 2\n print(r)\n r\n}\n"),
    ("nested loops with lets",
     "fn main() -> Int {\n var t = 0\n for i in 0..3 {\n  let a = i * 2\n  for j in 0..3 {\n   let b = a + j\n   t += b\n  }\n }\n t\n}\n"),
]

/// Debug builds must verify for every statement shape, not only the ones the first tests used.
func debugRegressionTests(_ t: TestRunner) {
    func irOf(_ src: String) -> String {
        let file = SourceFile(src)
        let prog = typeCheck(parseSource(file))
        let l = Lowerer(prog)
        l.debugSource = file
        guard let m = try? l.lower(entry: "main") else { return "(did not lower)" }
        return printIR(m) + "\nproblems: \(verifyIR(m))"
    }

    let programs = debugRegressionPrograms
    for (name, src) in programs {
        t.test("debug.verifies.\(name)") {
            do {
                let d = try Debugger(source: src)
                var stops = 0
                d.stopOnEntry = false
                d.onPause = { _ in stops += 1; return .stepIn }
                d.breakpoints = Set(1...12)          // stop on every line, so each `dbg` site is read
                let out = d.runProgram()
                let (p, r) = interpretSource(src)
                t.check(out.finished && out.trap == nil && out.value == r?.value?.show(p), "\(String(describing: out.value)) vs \(String(describing: r?.value?.show(p)))")
                t.check(stops > 3, "stopped \(stops) times")
            } catch {
                t.check(false, "\(error)\n\(irOf(src))")
            }
        }
    }
}

/// The debugger must show the same thing whether the program runs on the evaluator or as machine code: every
/// statement, call stack, variable value and line of output.
func debugCrossEngineTests(_ t: TestRunner) {
    let programs: [(String, String)] = [
        ("recursion", "fn fib(n: Int) -> Int {\n if n < 2 { return n }\n let a = fib(n - 1)\n let b = fib(n - 2)\n a + b\n}\nfn main() -> Int {\n let r = fib(7)\n print(r)\n r\n}\n"),
        ("collatz", forgeSamples[1].source),
        ("hello sample", forgeSamples[0].source),
        ("values of every kind", "struct P { var x: Int; var y: Float }\nenum Mode { Idle; Run(Int, String) }\nfn main() -> Int {\n let p = P(x: 3, y: 1.5)\n let m = Run(4, \"hi\")\n let t = (true, \"s\")\n var xs = [1, 2, 3]\n push(xs, 4)\n let n = len(xs)\n print(p.x)\n n\n}\n"),
        ("closures with shared variables", "fn main() -> Int {\n var n = 1\n let bump = { () in n += 10 }\n bump()\n bump()\n n\n}\n"),
        ("globals", "var counter = 5\nfn bump() { counter += 1 }\nfn main() -> Int {\n bump()\n bump()\n counter\n}\n"),
        ("generics and match", "enum Option<T> { Some(T); None }\nfn first<T>(a: [T]) -> Option<T> {\n if len(a) == 0 { return None }\n Some(a[0])\n}\nfn main() -> Int {\n let xs = [7, 8]\n let o = first(xs)\n match o {\n  Some(v) => v,\n  None => 0,\n }\n}\n"),
        ("floats and loops", "fn main() -> Int {\n var s = 0.0\n for i in 0..6 {\n  let x = i as Float\n  s += x * 0.5\n }\n print(s)\n s as Int\n}\n"),
    ]
    func run(_ src: String, _ engine: DebugEngine) -> (pauses: [DebugPause], out: DebugOutcome, jit: Bool)? {
        guard let d = try? Debugger(source: src, engine: engine) else { return nil }
        var pauses: [DebugPause] = []
        d.stopOnEntry = true
        d.onPause = { p in pauses.append(p); return pauses.count < 400 ? .stepIn : .resume }
        let out = d.runProgram()
        return (pauses, out, d.usesJIT)
    }
    for (name, src) in debugRegressionPrograms + programs {
        t.test("debug.sameOnBothEngines.\(name)") {
            guard let a = run(src, .evaluator), let b = run(src, .jit) else { t.check(false, "did not start"); return }
            t.check(b.jit, "the second run was machine code")
            t.check(a.pauses.count > 3, "\(a.pauses.count) pauses")
            t.check(a.pauses.count == b.pauses.count, "pauses \(a.pauses.count) vs \(b.pauses.count)")
            for (k, (x, y)) in zip(a.pauses, b.pauses).enumerated() where x != y {
                t.check(false, "pause \(k) differs:\n evaluator: \(x)\n machine code: \(y)")
                break
            }
            t.check(a.out.value == b.out.value && a.out.output == b.out.output && a.out.finished == b.out.finished, "\(a.out) vs \(b.out)")
        }
    }
}
