import Foundation

/// Runs a program and returns (rendered result or trap/compile error, printed output).
private func exec(_ src: String, entry: String = "main", args: [Value] = [], budget: Int = 5_000_000) -> (String, String) {
    let (p, r) = interpretSource(src, entry: entry, args: args, stepBudget: budget)
    guard let r = r else { return ("compile error: " + p.diagnostics.map { $0.message }.joined(separator: "; "), "") }
    if let t = r.trap { return ("trap " + t.description, r.output) }
    return ((r.value ?? .unit).show(p), r.output)
}

func interpreterTests(_ t: TestRunner) {
    func val(_ src: String, _ expected: String) {
        let (v, _) = exec(src)
        t.check(v == expected, "expected \(expected), got \(v) for: \(src)")
    }

    t.test("interp.arithmetic") {
        val("fn main() -> Int { 2 + 3 * 4 }", "14")
        val("fn main() -> Int { (2 + 3) * 4 - 10 / 3 }", "17")
        val("fn main() -> Int { 9223372036854775807 + 1 }", "-9223372036854775808")
        val("fn main() -> Int { let a = -9223372036854775807 - 1\n a / -1 }", "-9223372036854775808")
        val("fn main() -> Int { let a = -9223372036854775807 - 1\n a % -1 }", "0")
        val("fn main() -> Int { -7 / 2 }", "-3")
        val("fn main() -> Int { -7 % 3 }", "-1")
        val("fn main() -> Int { 1 << 65 }", "2")
        val("fn main() -> Int { -8 >> 1 }", "-4")
        val("fn main() -> Int { 12 & 10 | 1 ^ 3 }", "10")
        val("fn main() -> Int { let a = -9223372036854775807 - 1\n a * -1 }", "-9223372036854775808")
        val("fn main() -> Int { -(-5) }", "5")
        val("fn main() -> Float { 1.5 * 2.0 + 0.25 }", "3.25")
        val("fn main() -> Float { 0.1 + 0.2 }", "0.30000000000000004")
        val("fn main() -> Bool { let n = 0.0 / 0.0\n n == n }", "false")
        val("fn main() -> Bool { let n = 0.0 / 0.0\n n != n }", "true")
        val("fn main() -> Float { 1.0 / 0.0 }", "inf")
        val("fn main() -> Float { -1.0 / 0.0 }", "-inf")
        val("fn main() -> Bool { 1 < 2 && 2.5 >= 2.5 && 3 != 4 }", "true")
    }
    t.test("interp.casts") {
        val("fn main() -> Int { 3.9 as Int }", "3")
        val("fn main() -> Int { -3.9 as Int }", "-3")
        val("fn main() -> Int { let big = 1000000.0 * 1000000.0 * 1000000.0 * 1000000.0\n big as Int }", "9223372036854775807")
        val("fn main() -> Int { let big = -1000000.0 * 1000000.0 * 1000000.0 * 1000000.0\n big as Int }", "-9223372036854775808")
        val("fn main() -> Int { let n = 0.0 / 0.0\n n as Int }", "0")
        val("fn main() -> Float { 7 as Float / 2.0 }", "3.5")
        val("fn main() -> Int { 5 as Int }", "5")
    }
    t.test("interp.traps") {
        val("fn main() -> Int { let z = 0\n 1 / z }", "trap DivideByZero")
        val("fn main() -> Int { let z = 0\n 1 % z }", "trap DivideByZero")
        val("fn main() -> Int { let a = [1, 2]\n a[2] }", "trap IndexOutOfRange")
        val("fn main() -> Int { let a = [1, 2]\n a[-1] }", "trap IndexOutOfRange")
        val("fn main() { let a = [1]\n a[1] = 5 }", "trap IndexOutOfRange")
        val("fn main() { let a = [1]\n a[3] += 5 }", "trap IndexOutOfRange")
        val("fn main() -> Int { let a: [Int] = []\n pop(a) }", "trap EmptyArray")
        val("fn f(n: Int) -> Int { f(n + 1) + 1 }\nfn main() -> Int { f(0) }", "trap StackOverflow")
        val("fn main() { while true { } }", "trap Timeout")
        val("fn main() { for i in 0..1000000000 { } }", "trap Timeout")
        val("var a = b()\nvar c = 1\nfn b() -> Int { c }", "trap UninitializedGlobal")
        let (v, o) = exec("fn main() { print(\"before\")\n let z = 0\n print(1 / z) }")
        t.check(v == "trap DivideByZero" && o == "before\n", "\(v) / \(o)")
        let sov = exec("fn f(n: Int) -> Int { if n == 0 { 0 } else { 1 + f(n - 1) } }\nfn main() -> Int { f(9000) }")
        t.check(sov.0 == "9000", sov.0)
        let sov2 = exec("fn f(n: Int) -> Int { if n == 0 { 0 } else { 1 + f(n - 1) } }\nfn main() -> Int { f(10001) }")
        t.check(sov2.0 == "trap StackOverflow", sov2.0)
    }
    t.test("interp.strings.print") {
        val("fn main() -> String { \"ab\" + \"c\" }", "\"abc\"")
        val("fn main() -> Int { len(\"h\u{e9}llo\") }", "6")
        val("fn main() -> Bool { \"a\" + \"b\" == \"ab\" }", "true")
        val("fn main() -> String { toString(42) + toString(1.5) + toString(true) }", "\"421.5true\"")
        let (_, o) = exec("fn main() { print(1)\n print(2.5)\n print(true)\n print(\"s\")\n print(0.1 + 0.2) }")
        t.check(o == "1\n2.5\ntrue\ns\n0.30000000000000004\n", o)
    }
    t.test("interp.control") {
        val("fn main() -> Int { var s = 0\n for i in 0..10 {\n if i % 2 == 0 { continue }\n if i > 7 { break }\n s += i\n }\n s }", "16")
        val("fn main() -> Int { var a = 48\n var b = 18\n while b != 0 { let t = a % b\n a = b\n b = t }\n a }", "6")
        val("fn fib(n: Int) -> Int { if n < 2 { n } else { fib(n - 1) + fib(n - 2) } }\nfn main() -> Int { fib(20) }", "6765")
        val("fn find(a: [Int], x: Int) -> Int { for i in 0..len(a) { if a[i] == x { return i } }\n -1 }\nfn main() -> [Int] { [find([5, 6, 7], 7), find([5], 9)] }", "[2, -1]")
        val("fn main() -> Int { let x = 1\n let y = { let x = 2\n x + 10 }\n x + y }", "13")
        val("fn main() -> Int { var n = 0\n for i in 0..3 { for j in 0..3 { if j == 2 { break }\n n += 1 } }\n n }", "6")
        val("fn main() -> Int { var n = 5\n while true { n -= 1\n if n < 0 { break } }\n n }", "-1")
        val("fn main() -> Int { for i in 5..2 { return 1 }\n 0 }", "0")
        val("fn main() -> Int { if 1 > 2 { 10 } else if 2 > 3 { 20 } else { 30 } }", "30")
        val("fn main() { }", "()")
    }
    t.test("interp.structs.arrays") {
        let p = "struct P { var x: Int; var y: Int }\n"
        val(p + "fn bump(q: P) { q.x += 1 }\nfn main() -> Int { let q = P(x: 1, y: 2)\n bump(q)\n bump(q)\n q.x }", "3")
        val(p + "fn main() -> P { P(y: 2, x: 1) }", "P(x: 1, y: 2)")
        val(p + "fn main() -> Bool { let a = P(x: 1, y: 2)\n let b = a\n b.y = 9\n a.y == 9 }", "true")
        val("fn main() -> [Int] { let a = [3, 1, 2]\n push(a, 9)\n a[1] += 5\n a[0] = a[0] * 2\n a }", "[6, 6, 2, 9]")
        val("fn main() -> Int { let a = [1, 2, 3]\n let b = a\n push(b, 4)\n pop(a) + len(a) }", "7")
        val("fn main() -> [[Int]] { let g = [[1], [2, 3]]\n g[1][0] = 7\n g }", "[[1], [7, 3]]")
        val("fn main() -> (Int, Float) { (1, 2.5) }", "(1, 2.5)")
        val("fn main() -> Float { let p = (1, 2.5)\n p.1 }", "2.5")
        val("fn main() -> Float { let v = Vec2(x: 1.0, y: 2.0)\n v.x = v.y * 2.0\n v.x + v.y }", "6.0")
        val("fn main() -> Vec3 { Vec3(z: 3.0, x: 1.0, y: 2.0) }", "Vec3(x: 1.0, y: 2.0, z: 3.0)")
        let sort = """
        fn sort(a: [Int]) {
            let n = len(a)
            for i in 0..n {
                for j in 0..(n - 1 - i) {
                    if a[j] > a[j + 1] {
                        let t = a[j]
                        a[j] = a[j + 1]
                        a[j + 1] = t
                    }
                }
            }
        }
        fn main() -> [Int] { let a = [5, 2, 9, 1, 5, 6, -3]\n sort(a)\n a }
        """
        val(sort, "[-3, 1, 2, 5, 5, 6, 9]")
        let sieve = """
        fn main() -> Int {
            let n = 100
            var flags: [Bool] = []
            for i in 0..n + 1 { push(flags, true) }
            var count = 0
            for i in 2..n + 1 {
                if flags[i] {
                    count += 1
                    var j = i * i
                    while j <= n { flags[j] = false\n j += i }
                }
            }
            count
        }
        """
        val(sieve, "25")
    }
    let shape = "enum Shape { Circle(Float); Rect(Float, Float); Empty }\n"
    t.test("interp.enums.match") {
        val(shape + "fn area(s: Shape) -> Float { match s { Circle(r) => 3.0 * r * r, Rect(w, h) => w * h, Empty => 0.0 } }\nfn main() -> [Float] { [area(Circle(2.0)), area(Rect(2.0, 3.0)), area(Empty)] }", "[12.0, 6.0, 0.0]")
        val(shape + "fn main() -> Shape { Shape.Rect(1.0, 2.0) }", "Rect(1.0, 2.0)")
        val(shape + "fn main() -> Shape { Shape.Empty }", "Empty")
        val(shape + "fn main() -> Shape { let g = Circle\n g(4.0) }", "Circle(4.0)")
        val(shape + "fn f(s: Shape) -> Float { match s { Circle(r) | Rect(r, _) => r, Empty => 0.0 } }\nfn main() -> [Float] { [f(Circle(1.0)), f(Rect(2.0, 3.0)), f(Empty)] }", "[1.0, 2.0, 0.0]")
        val("fn sign(n: Int) -> Int { match n { x if x < 0 => -1, 0 => 0, _ => 1 } }\nfn main() -> [Int] { [sign(-5), sign(0), sign(9)] }", "[-1, 0, 1]")
        let opt = "enum Opt<T> { Some(T); None }\n"
        val(opt + "fn f(o: Opt<Opt<Int>>) -> Int { match o { Some(Some(x)) => x, Some(None) => 0, None => 1 } }\nfn main() -> [Int] { [f(Some(Some(7))), f(Some(None)), f(None)] }", "[7, 0, 1]")
        val("fn f(p: (Bool, Int)) -> Int { match p { (true, n) => n, (false, _) => 0 } }\nfn main() -> [Int] { [f((true, 5)), f((false, 5))] }", "[5, 0]")
        val("fn f(s: String) -> Int { match s { \"a\" => 1, \"b\" => 2, _ => 3 } }\nfn main() -> [Int] { [f(\"a\"), f(\"b\"), f(\"zz\")] }", "[1, 2, 3]")
        val("struct V { var x: Int; var y: Int }\nfn f(v: V) -> Int { match v { V(x: 0, y: b) => b, V(x: a, y: _) => a } }\nfn main() -> [Int] { [f(V(x: 0, y: 9)), f(V(x: 4, y: 9))] }", "[9, 4]")
        val("fn f(x: Float) -> Int { match x { 0.5 => 1, _ => 0 } }\nfn main() -> [Int] { [f(0.5), f(0.25)] }", "[1, 0]")
        val("fn f(b: Bool) -> Int { match b { true => 1, false => 0 } }\nfn main() -> Int { f(true) + f(false) }", "1")
        val(opt + "fn first(a: [Int]) -> Opt<Int> { if len(a) == 0 { None } else { Some(a[0]) } }\nfn main() -> [Int] { [match first([4]) { Some(x) => x, None => -1 }, match first([]) { Some(x) => x, None => -1 }] }", "[4, -1]")
        let sum = """
        enum List { Cons(Int, List); Nil }
        fn sum(l: List) -> Int { match l { Cons(h, t) => h + sum(t), Nil => 0 } }
        fn main() -> Int { sum(Cons(1, Cons(2, Cons(3, Nil)))) }
        """
        val(sum, "6")
    }
    t.test("interp.closures.generics") {
        val("fn id<T>(x: T) -> T { x }\nfn main() -> (Int, String) { (id(1), id(\"s\")) }", "(1, \"s\")")
        val("fn main() -> Int { var c = 0\n let inc = { () in c += 1 }\n inc()\n inc()\n c }", "2")
        val("fn main() -> Int { var fs: [() -> Int] = []\n for i in 0..3 { push(fs, { () in i }) }\n fs[0]() + fs[1]() * 10 + fs[2]() * 100 }", "210")
        val("fn adder(n: Int) -> (Int) -> Int { { x in x + n } }\nfn main() -> Int { adder(5)(3) }", "8")
        val("fn dbl(x: Int) -> Int { x * 2 }\nfn apply(f: (Int) -> Int, x: Int) -> Int { f(x) }\nfn main() -> Int { apply(dbl, 4) + apply({ x in x + 1 }, 4) }", "13")
        let mapFn = "fn map<T, U>(a: [T], f: (T) -> U) -> [U] { var out: [U] = []\n for i in 0..len(a) { push(out, f(a[i])) }\n out }\n"
        val(mapFn + "fn main() -> [Int] { map([1, 2, 3], { x in x * x }) }", "[1, 4, 9]")
        val(mapFn + "fn main() -> [String] { map([1, 2], { x in toString(x) + \"!\" }) }", "[\"1!\", \"2!\"]")
        val("struct Box<T> { var v: T }\nfn get<T>(b: Box<T>) -> T { b.v }\nfn main() -> Float { get(Box(v: 2.5)) }", "2.5")
        val("fn twice(f: (Int) -> Int) -> (Int) -> Int { { x in f(f(x)) } }\nfn main() -> Int { twice({ x in x + 3 })(10) }", "16")
        val("fn main() -> Int { let make = { (start: Int) -> () -> Int in\n var n = start\n { () in n += 1\n n } }\n let c = make(10)\n c()\n c() }", "12")
        val("fn main() -> Int { let f = { x in return x + 1\n 0 }\n f(1) }", "2")
    }
    t.test("interp.globals.order") {
        val("var counter = 0\nfn bump() { counter += 1 }\nfn main() -> Int { bump()\n bump()\n counter }", "2")
        val("fn sq(x: Int) -> Int { x * x }\nlet k = sq(7)\nfn main() -> Int { k }", "49")
        val("let a = 2\nlet b = a * 10\nfn main() -> Int { b }", "20")
        let (v, o) = exec("fn t(n: Int) -> Int { print(n)\n n }\nfn main() -> Int { t(1) + t(2) * t(3) }")
        t.check(v == "7" && o == "1\n2\n3\n", "\(v) \(o)")
        let (v2, o2) = exec("fn t(n: Int) -> Int { print(n)\n n }\nfn f(a: Int, b: Int, c: Int) -> Int { a + b + c }\nfn main() -> Int { f(t(3), t(1), t(2)) }")
        t.check(v2 == "6" && o2 == "3\n1\n2\n", "\(v2) \(o2)")
        let (v3, o3) = exec("fn t(n: Int) -> Bool { print(n)\n n > 0 }\nfn main() -> Bool { t(0) && t(1) || t(2) }")
        t.check(v3 == "true" && o3 == "0\n2\n", "\(v3) \(o3)")
        val("var g: [Int] = [10]\nfn f() -> Int { g[0] = 100\n 1 }\nfn main() -> Int { g[0] += f()\n g[0] }", "11")
        val("fn main() -> Int { let r = [0]\n r[0] = 5\n r[0] += r[0]\n r[0] }", "10")
    }
    t.test("interp.builtins") {
        val("fn main() -> [Float] { [sqrt(16.0), floor(-1.5), fract(1.25), mix(0.0, 10.0, 0.5), clamp(5.0, 0.0, 1.0), clamp(-5.0, 0.0, 1.0), abs(-2.5), min(1.5, 0.5), max(1.5, 0.5)] }",
            "[4.0, -2.0, 0.25, 5.0, 1.0, 0.0, 2.5, 0.5, 1.5]")
        val("fn main() -> [Int] { [abs(-4), min(3, 9), max(3, 9), abs(-9223372036854775807 - 1)] }", "[4, 3, 9, -9223372036854775808]")
        val("fn main() -> Float { sin(0.0) + cos(0.0) }", "1.0")
    }
    t.test("interp.entry.args") {
        let (v, _) = exec("fn add(a: Int, b: Int) -> Int { a + b }", entry: "add", args: [.int(2), .int(40)])
        t.check(v == "42", v)
        let bad = interpretSource("fn main() -> Int { 1.5 }")
        t.check(bad.1 == nil && bad.0.hasErrors)
        let (m, _) = exec("fn other() {}", entry: "main")
        t.check(m.hasPrefix("trap InternalError"), m)
    }
    t.test("interp.differential.int_expr") {
        // Random fully parenthesised integer expressions, evaluated by an independent Swift model.
        indirect enum E { case lit(Int64), bin(String, E, E) }
        var seed: UInt64 = 424242
        func rnd(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(n))
        }
        let lits: [Int64] = [0, 1, -1, 2, 3, 7, -9, 63, 64, 65, 1000, Int64.max, Int64.min, 123456789012]
        let ops = ["+", "-", "*", "/", "%", "&", "|", "^", "<<", ">>"]
        func gen(_ d: Int) -> E {
            if d == 0 || rnd(5) == 0 { return .lit(lits[rnd(lits.count)]) }
            return .bin(ops[rnd(ops.count)], gen(d - 1), gen(d - 1))
        }
        func text(_ e: E) -> String {
            switch e {
            case .lit(let v):
                if v == Int64.min { return "(-9223372036854775807 - 1)" }
                return v < 0 ? "(\(v))" : "\(v)"
            case .bin(let o, let a, let b): return "(\(text(a)) \(o) \(text(b)))"
            }
        }
        func model(_ e: E) -> Int64? {
            switch e {
            case .lit(let v): return v
            case .bin(let o, let a, let b):
                guard let x = model(a), let y = model(b) else { return nil }
                switch o {
                case "+": return x &+ y
                case "-": return x &- y
                case "*": return x &* y
                case "/": return y == 0 ? nil : x.dividedReportingOverflow(by: y).partialValue
                case "%": return y == 0 ? nil : (y == -1 ? 0 : x % y)
                case "&": return x & y
                case "|": return x | y
                case "^": return x ^ y
                case "<<": return x << (y & 63)
                default: return x >> (y & 63)
                }
            }
        }
        var mismatches = 0
        for _ in 0..<400 {
            let e = gen(4)
            let src = "fn main() -> Int { \(text(e)) }"
            let prog = checkSource(src)
            if prog.hasErrors { mismatches += 1; t.check(false, "did not compile: \(src) \(prog.diagnostics.map { $0.message })"); continue }
            let r = Interpreter(prog).run()
            let expected: String = model(e).map { "\($0)" } ?? "trap DivideByZero"
            let got: String = r.trap.map { "trap \($0)" } ?? (r.value?.show(prog) ?? "?")
            if got != expected { mismatches += 1; t.check(false, "\(src): expected \(expected), got \(got)") }
        }
        t.check(mismatches == 0, "\(mismatches) mismatches")
    }
}
