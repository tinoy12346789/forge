import Foundation

private func optimizedModule(_ src: String) -> IRModule? {
    let prog = checkSource(src)
    guard !prog.hasErrors, let m = try? Lowerer(prog).lower(entry: "main") else { return nil }
    return optimize(m)
}

private func directCalls(_ m: IRModule, in name: String) -> [String] {
    guard let i = m.functionIndex(name) else { return ["<no such function>"] }
    var out: [String] = []
    for b in m.functions[i].blocks { for inst in b.insts where inst.op == .call { out.append(m.functions[inst.attr].name) } }
    return out
}

func inlineTests(_ t: TestRunner) {
    t.test("inline.smallCallsDisappear") {
        let src = "fn sq(x: Int) -> Int { x * x }\nfn addsq(a: Int, b: Int) -> Int { sq(a) + sq(b) }\nfn main() -> Int {\n var s = 0\n for i in 0..10 { s += addsq(i, 3) }\n s\n}\n"
        guard let m = optimizedModule(src) else { t.check(false, "did not compile"); return }
        t.check(directCalls(m, in: "main").isEmpty, "main still calls \(directCalls(m, in: "main"))")
        t.check(directCalls(m, in: "addsq").isEmpty, "a chain of helpers is inlined all the way: \(directCalls(m, in: "addsq"))")
        t.check(verifyIR(m).isEmpty, "\(verifyIR(m))")
        t.check(compareBackends(t, src) == "\(285 + 90)")
    }

    t.test("inline.helpersWithBranchesLoopsAndSeveralReturns") {
        for src in [
            "fn sign(x: Int) -> Int { if x < 0 { return -1 }\n if x > 0 { return 1 }\n 0 }\nfn main() -> Int { sign(-9) * 100 + sign(0) * 10 + sign(4) }",
            "fn tri(n: Int) -> Int { var s = 0\n for i in 0..n { s += i }\n s }\nfn main() -> Int { tri(5) + tri(0) + tri(10) }",
            "fn tri(n: Int) -> Int { var s = 0\n var i = 0\n while i < n { i += 1\n if i == 7 { break }\n s += i }\n s }\nfn main() -> Int { tri(3) + tri(20) }",
            "fn first(a: [Int]) -> Int { a[0] }\nfn main() -> Int { let e: [Int] = []\n first([4, 5]) + first(e) }",
            "fn half(a: Int) -> Int { a / 2 }\nfn main() -> Int { half(10) + half(7) / 0 }",
            "fn say(x: Int) -> Int { print(x)\n x }\nfn main() -> Int { say(1) + say(2) * say(3) }",
            "fn note(x: Int) { print(x) }\nfn main() { note(1)\n note(2)\n print(3) }",
            "fn pair(a: Int, b: Float) -> Float { a as Float + b }\nfn main() -> Float { pair(1, 2.5) + pair(2, 0.5) }",
            "struct P { var x: Int; var y: Int }\nfn mk(a: Int) -> P { P(x: a, y: a * 2) }\nfn main() -> Int { let p = mk(3)\n let q = mk(p.y)\n p.x + q.y }",
            "fn inc(c: [Int]) { c[0] += 1 }\nfn main() -> Int { let c = [0]\n inc(c)\n inc(c)\n c[0] }",
            "fn choose(c: Bool, a: Int, b: Int) -> Int { if c { a } else { b } }\nfn main() -> Int { choose(true, 1, 2) + choose(false, 10, 20) }",
            "fn g(n: Int) -> Int { if n > 100 { return 0 }\n n }\nfn f(n: Int) -> Int { g(n) + g(n * 100) }\nfn main() -> Int { f(1) + f(2) }",
        ] { compareBackends(t, src) }
    }

    t.test("inline.recursionKeepsItsFrames") {
        // Nothing on a call cycle is inlined, so the stack overflows at the same depth as in the interpreter.
        let selfRec = "fn small(x: Int) -> Int { x + 1 }\nfn down(n: Int) -> Int { if n == 0 { 0 } else { small(down(n - 1)) } }\nfn main() -> Int { down(9990) }"
        guard let m = optimizedModule(selfRec) else { t.check(false, "did not compile"); return }
        t.check(directCalls(m, in: "down").contains("down"), "the recursive call is kept")
        t.check(directCalls(m, in: "down").contains("small"), "calls inside a recursive function are kept too")
        for src in [
            selfRec,
            "fn small(x: Int) -> Int { x + 1 }\nfn down(n: Int) -> Int { if n == 0 { 0 } else { small(down(n - 1)) } }\nfn main() -> Int { down(20000) }",
            "fn even(n: Int) -> Bool { if n == 0 { true } else { odd(n - 1) } }\nfn odd(n: Int) -> Bool { if n == 0 { false } else { even(n - 1) } }\nfn main() -> Bool { even(9999) }",
            "fn even(n: Int) -> Bool { if n == 0 { true } else { odd(n - 1) } }\nfn odd(n: Int) -> Bool { if n == 0 { false } else { even(n - 1) } }\nfn main() -> Bool { even(10001) }",
            "fn fib(n: Int) -> Int { if n < 2 { n } else { fib(n - 1) + fib(n - 2) } }\nfn main() -> Int { fib(18) }",
        ] { compareBackends(t, src) }
    }

    t.test("inline.recursionThroughAClosureKeepsItsFrames") {
        // f -> closure -> f: the call graph cannot see the closure call, so nothing here may be inlined.
        let deep = "fn f(n: Int) -> Int { if n == 0 { return 0 }\n let c = { x in f(x - 1) + 1 }\n return c(n) }\nfn main() -> Int { f(%d) }"
        for n in [100, 4900, 5100, 9000] { compareBackends(t, String(format: deep, n)) }
    }

    t.test("inline.limitsAreRespected") {
        // a big callee stays a call
        var body = "fn big(x: Int) -> Int {\n var s = x\n"
        for i in 0..<60 { body += " s = s * 3 + \(i)\n" }
        body += " s\n}\nfn main() -> Int { big(1) + big(2) }\n"
        guard let m = optimizedModule(body) else { t.check(false, "did not compile"); return }
        t.check(directCalls(m, in: "main").filter { $0 == "big" }.count == 2, "a large function is not inlined")
        compareBackends(t, body)
        // inlining never changes the function list
        let src = "fn a(x: Int) -> Int { x + 1 }\nfn main() -> Int { a(1) }"
        let prog = checkSource(src)
        if let raw = try? Lowerer(prog).lower(entry: "main") {
            let opt = optimize(raw)
            t.check(opt.functions.map { $0.name } == raw.functions.map { $0.name })
        }
    }

    t.test("inline.fasterThanCalling") {
        let src = "fn step(a: Int, b: Int) -> Int { a + b }\nfn main() -> Int {\n var h = 7\n var i = 0\n while i < 100000000 { h = step(h, i)\n i += 1 }\n h\n}\n"
        let prog = checkSource(src)
        guard !prog.hasErrors, let raw = try? Lowerer(prog).lower(entry: "main") else { t.check(false, "did not compile"); return }
        // the same IR with inlining switched off, and on
        var noInline = raw
        noInline.functions = raw.functions.map { optimize($0) }
        let withInline = optimize(raw)
        func time(_ m: IRModule) -> (Double, UInt64?) {
            guard let jit = try? JITBackend(module: m) else { return (-1, nil) }
            let start = Date()
            let r = jit.run(m.entry)
            return (Date().timeIntervalSince(start), r.value)
        }
        let a = time(noInline), b = time(withInline)
        t.check(a.1 != nil && a.1 == b.1, "same answer: \(String(describing: a.1)) vs \(String(describing: b.1))")
        print("inline: 100,000,000 calls of a tiny function: \(Int(a.0 * 1000)) ms as calls, \(Int(b.0 * 1000)) ms inlined")
        t.check(b.0 <= a.0 * 1.25 + 0.01, "inlining must not be slower: \(a.0) s vs \(b.0) s")
        t.check(directCalls(withInline, in: "main").isEmpty)
    }
}
