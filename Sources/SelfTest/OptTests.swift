import Foundation

/// Lowers `src`, optimizes the named function and returns both versions.
private func lowered(_ t: TestRunner, _ src: String, _ fn: String = "main") -> (IRFunction, IRFunction)? {
    let (prog, res) = interpretSource(src, entry: "main", stepBudget: 1_000_000)
    guard res != nil, let mod = try? Lowerer(prog).lower(entry: "main"), let i = mod.functionIndex(fn) else {
        t.check(false, "could not lower: \(src)")
        return nil
    }
    let before = mod.functions[i]
    let after = optimize(before)
    let problems = verifyIR(after, in: mod)
    t.check(problems.isEmpty, "optimized IR invalid: \(problems.prefix(2)) for: \(src)")
    return (before, after)
}

private func count(_ f: IRFunction, _ op: OpCode) -> Int {
    f.blocks.reduce(0) { $0 + $1.insts.filter { $0.op == op }.count }
}

func optTests(_ t: TestRunner) {
    t.test("opt.fold") {
        if let (b, a) = lowered(t, "fn main() -> Int { 2 + 3 * 4 }") {
            t.check(instCount(b) > 1 && instCount(a) == 1 && a.blocks.count == 1, "constants fold to one instruction")
        }
        if let (_, a) = lowered(t, "fn main() -> Int { 10 / 2 + 7 % 3 }") {
            t.check(count(a, .checkDivisor) == 0 && count(a, .isdiv) == 0, "constant division needs no check")
        }
        if let (_, a) = lowered(t, "fn main() -> Int { 1 / 0 }") {
            t.check(count(a, .checkDivisor) == 1, "a check that must fail is kept")
        }
        if let (_, a) = lowered(t, "fn main() -> Float { 0.0 / 0.0 }") {
            t.check(instCount(a) == 1, "float folding")
        }
        if let (_, a) = lowered(t, "fn main() -> Int { let x = 5\n x * 1 + 0 }") {
            t.check(instCount(a) == 1, "identity operations disappear")
        }
    }
    t.test("opt.branches") {
        if let (b, a) = lowered(t, "fn main() -> Int { if 1 < 2 { 10 } else { 20 } }") {
            t.check(b.blocks.count > 1 && a.blocks.count == 1 && instCount(a) == 1, "constant branch becomes straight-line code")
        }
        if let (_, a) = lowered(t, "fn main() -> Int { var s = 0\n if false { s = 1 }\n s }") {
            t.check(a.blocks.count == 1, "dead branch removed")
        }
        if let (b, a) = lowered(t, "fn main() -> Int { var s = 0\n for i in 0..10 { s += i }\n s }") {
            t.check(a.blocks.count >= 3 && instCount(a) <= instCount(b), "loops stay loops")
        }
    }
    t.test("opt.redundancy") {
        let src = "fn f(a: [Int], i: Int) -> Int { a[i] + a[i] }\nfn main() -> Int { f([1, 2], 1) }"
        if let (b, a) = lowered(t, src, "f") {
            t.check(count(b, .checkIndex) == 2 && count(a, .checkIndex) == 1, "second bounds check is removed")
        }
        if let (b, a) = lowered(t, "fn f(x: Int, y: Int) -> Int { x / y + x / y }\nfn main() -> Int { f(8, 2) }", "f") {
            t.check(count(b, .checkDivisor) == 2 && count(a, .checkDivisor) == 1 && count(a, .isdiv) == 1, "repeated division is computed once")
        }
        // A bounds check after a store to the array's length is not merged: push changes the length.
        let grow = "fn f(a: [Int]) -> Int { let x = a[0]\n push(a, 1)\n a[0] + x }\nfn main() -> Int { f([4]) }"
        if let (_, a) = lowered(t, grow, "f") {
            t.check(count(a, .arrayLen) >= 1, "array length reads are kept")
        }
    }
    t.test("opt.idempotent") {
        let srcs = [
            "fn fib(n: Int) -> Int { if n < 2 { n } else { fib(n - 1) + fib(n - 2) } }\nfn main() -> Int { fib(10) }",
            "fn main() -> Int { var s = 0\n var i = 0\n while i < 100 { if i % 3 == 0 { s += i }\n i += 1 }\n s }",
        ]
        for src in srcs {
            if let (_, a) = lowered(t, src) {
                let again = optimize(a)
                t.check(instCount(again) == instCount(a) && again.blocks.count == a.blocks.count, "optimizing twice changes nothing")
            }
        }
    }
    t.test("opt.programs") {
        // Larger programs run through compareBackends, which also runs the optimized IR.
        let progs = [
            "fn collatz(n: Int) -> Int { var x = n\n var steps = 0\n while x != 1 { if x % 2 == 0 { x /= 2 } else { x = 3 * x + 1 }\n steps += 1 }\n steps }\nfn main() -> Int { collatz(27) }",
            "fn main() -> Int { var a = [5, 3, 8, 1, 9, 2]\n for i in 0..len(a) { for j in 0..len(a) - 1 - i { if a[j] > a[j + 1] { let t = a[j]\n a[j] = a[j + 1]\n a[j + 1] = t } } }\n a[0] * 100000 + a[1] * 10000 + a[2] * 1000 + a[3] * 100 + a[4] * 10 + a[5] }",
            "fn gcd(a: Int, b: Int) -> Int { if b == 0 { a } else { gcd(b, a % b) } }\nfn main() -> Int { gcd(1071, 462) + gcd(17, 5) }",
            "fn main() -> Float { var x = 1.0\n for i in 0..20 { x = x - (x * x - 2.0) / (2.0 * x) }\n x }",
            "fn main() -> Int { let n = 0\n 5 / n }",
            "fn main() -> Int { let a = [1, 2, 3]\n a[3 - 0] }",
            "fn main() -> Int { var s = 0\n for i in 0..5 { let k = 2 * 3\n s += k * i + (4 - 4) }\n s }",
        ]
        for p in progs { compareBackends(t, p) }
    }
}
