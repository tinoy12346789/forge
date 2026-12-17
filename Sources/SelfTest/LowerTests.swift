import Foundation

/// Runs a program on the tree interpreter and on lowered IR, and requires identical results.
/// Returns the rendered result (for extra checks) or nil if either side could not run.
var jitPrograms = 0
@discardableResult
func compareBackends(_ t: TestRunner, _ src: String, entry: String = "main", heap: Heap? = nil,
                     file: String = #fileID, line: Int = #line) -> String? {
    let (prog, res) = interpretSource(src, entry: entry, stepBudget: 20_000_000)
    guard let res = res else {
        t.check(false, "compile error: \(prog.diagnostics.map { $0.message }.joined(separator: "; ")) in: \(src)")
        return nil
    }
    let want = res.trap.map { "trap \($0)" } ?? (res.value ?? .unit).show(prog)
    let mod: IRModule
    do { mod = try Lowerer(prog).lower(entry: entry) }
    catch { t.check(false, "lowering failed: \(error) in: \(src)"); return nil }
    let problems = verifyIR(mod)
    if !problems.isEmpty { t.check(false, "invalid IR: \(problems.prefix(3).joined(separator: " | ")) in: \(src)"); return nil }
    func runIR(_ m: IRModule, _ h: Heap) -> (String, String) {
    let ev = IREvaluator(module: m, heap: h, stepBudget: 200_000_000)
    let r = ev.run(m.entry)
    let ret = prog.fns[entry]!.ret
    let got: String
    if let tr = r.trap { got = "trap \(tr)" }
    else {
        switch ret {
        case .int: got = "\(Int64(bitPattern: r.value ?? 0))"
        case .float: got = formatFloat(Double(bitPattern: r.value ?? 0))
        case .bool: got = (r.value ?? 0) != 0 ? "true" : "false"
        case .unit: got = "()"
        default: got = ev.render(r.value ?? 0, ret, prog)
        }
    }
    return (got, r.output)
    }
    let (got, out) = runIR(mod, heap ?? Heap())
    let opt = optimize(mod)
    let optProblems = verifyIR(opt)
    if !optProblems.isEmpty { t.check(false, "invalid optimized IR: \(optProblems.prefix(3).joined(separator: " | ")) in: \(src)"); return nil }
    let (ogot, oout) = runIR(opt, Heap())
    t.check(ogot == got && oout == out, "optimized: \(ogot) / \(oout.debugDescription), unoptimized: \(got) / \(out.debugDescription) for: \(src)")
    // Machine code: only for programs that finish on the interpreter and use instructions the JIT supports.
    let jitRet = prog.fns[entry]!.ret
    if res.trap != .timeout {
        for (label, m) in [("optimized", opt), ("unoptimized", mod)] where jitSupports(m) {
            do {
                let jh = Heap()
                jh.stress = heap?.stress ?? .none
                jh.verifyAfterCollection = heap != nil
                let jit = try JITBackend(module: m, heap: jh, stressSafepoints: heap != nil)
                let r = jit.run(m.entry)
                let jgot: String
                if let tr = r.trap { jgot = "trap \(tr)" }
                else {
                    switch jitRet {
                    case .int: jgot = "\(Int64(bitPattern: r.value ?? 0))"
                    case .float: jgot = formatFloat(Double(bitPattern: r.value ?? 0))
                    case .bool: jgot = (r.value ?? 0) != 0 ? "true" : "false"
                    case .unit: jgot = "()"
                    default: jgot = jit.ev.render(r.value ?? 0, jitRet, prog)
                    }
                }
                jitPrograms += 1
                t.check(jgot == got && r.output == out, "JIT (\(label)): \(jgot) / \(r.output.debugDescription), IR: \(got) / \(out.debugDescription) for: \(src)")
                t.check(jh.verifyFailures.isEmpty, "JIT (\(label)) left a damaged heap: \(jh.verifyFailures.prefix(2)) for: \(src)")
            } catch { t.check(false, "JIT could not compile (\(label)): \(error) for: \(src)") }
        }
    }
    t.check(got == want && out == res.output,
            "interpreter: \(want) / \(res.output.debugDescription), IR: \(got) / \(out.debugDescription) for: \(src)")
    return got
}

func lowerTests(_ t: TestRunner) {
    func same(_ srcs: [String]) { for s in srcs { compareBackends(t, s) } }

    t.test("lower.scalars") {
        same([
            "fn main() -> Int { 2 + 3 * 4 }",
            "fn main() -> Int { 9223372036854775807 + 1 }",
            "fn main() -> Int { let a = -9223372036854775807 - 1\n a / -1 }",
            "fn main() -> Int { let a = -9223372036854775807 - 1\n a % -1 }",
            "fn main() -> Int { -7 / 2 }", "fn main() -> Int { -7 % 3 }",
            "fn main() -> Int { 1 << 65 }", "fn main() -> Int { -8 >> 1 }",
            "fn main() -> Int { 12 & 10 | 1 ^ 3 }", "fn main() -> Int { -(-5) }",
            "fn main() -> Float { 1.5 * 2.0 + 0.25 }", "fn main() -> Float { 0.1 + 0.2 }",
            "fn main() -> Bool { let n = 0.0 / 0.0\n n == n }", "fn main() -> Bool { let n = 0.0 / 0.0\n n != n }",
            "fn main() -> Float { 1.0 / 0.0 }", "fn main() -> Float { -1.0 / 0.0 }",
            "fn main() -> Bool { 1 < 2 && 2.5 >= 2.5 && 3 != 4 }",
            "fn main() -> Bool { !(1 > 2) || false }",
            "fn main() -> Int { 3.9 as Int }", "fn main() -> Int { -3.9 as Int }",
            "fn main() -> Int { let n = 0.0 / 0.0\n n as Int }",
            "fn main() -> Int { let big = 1000000.0 * 1000000.0 * 1000000.0 * 1000000.0\n big as Int }",
            "fn main() -> Float { 7 as Float / 2.0 }",
        ])
    }
    t.test("lower.traps") {
        same([
            "fn main() -> Int { let z = 0\n 1 / z }", "fn main() -> Int { let z = 0\n 1 % z }",
            "fn f(n: Int) -> Int { f(n + 1) + 1 }\nfn main() -> Int { f(0) }",
            "fn main() { print(1)\n let z = 0\n print(1 / z) }",
        ])
    }
    t.test("lower.control") {
        same([
            "fn main() -> Int { var s = 0\n for i in 0..10 {\n if i % 2 == 0 { continue }\n if i > 7 { break }\n s += i\n }\n s }",
            "fn main() -> Int { var i = 0\n var s = 0\n while i < 100 { i += 1\n if i % 3 == 0 { continue }\n s += i\n if s > 500 { break } }\n s * 1000 + i }",
            "fn main() -> Int { var s = 0\n for i in 0..5 { for j in 0..5 { if j > i { break }\n s += i * j } }\n s }",
            "fn main() -> Int { var a = 1\n var b = 2\n var n = 0\n while n < 10 { let t = a\n a = b\n b = t + b\n n += 1 }\n a * 100 + b }",
            "fn f(x: Int) -> Int { if x > 5 { return x * 2 }\n x + 1 }\nfn main() -> Int { f(3) + f(9) * 100 }",
            "fn f(n: Int) -> Int { for i in 0..n { if i * i > 50 { return i } }\n -1 }\nfn main() -> Int { f(100) * 10 + f(3) }",
            "fn main() -> Int { let x = if 3 > 2 { 10 } else { 20 }\n let y = if x > 100 { 1 } else if x > 5 { 2 } else { 3 }\n x + y }",
            "fn main() -> Int { var n = 0\n let ok = n == 0 && { n += 5\n true }\n let bad = n == 0 && { n += 100\n true }\n n + (if ok { 1000 } else { 0 }) + (if bad { 1 } else { 0 }) }",
            "fn main() -> Int { var n = 0\n let a = n == 0 || { n += 100\n true }\n let b = n != 0 || { n += 7\n false }\n n }",
            "fn main() -> Int { var s = 0\n for i in 3..3 { s += 100 }\n for i in 5..2 { s += 100 }\n s }",
            "fn main() -> Int { var s = 0\n for i in 0..4 { var k = 0\n while k < i { k += 1\n s += k } }\n s }",
        ])
    }
    t.test("lower.functions.generics") {
        same([
            "fn fib(n: Int) -> Int { if n < 2 { n } else { fib(n - 1) + fib(n - 2) } }\nfn main() -> Int { fib(20) }",
            "fn isEven(n: Int) -> Bool { if n == 0 { true } else { isOdd(n - 1) } }\nfn isOdd(n: Int) -> Bool { if n == 0 { false } else { isEven(n - 1) } }\nfn main() -> Bool { isEven(101) }",
            "fn id<T>(x: T) -> T { x }\nfn main() -> Float { id(2.5) + id(1 as Float) }",
            "fn id<T>(x: T) -> T { x }\nfn main() -> Int { id(40) + id(2) }",
            "fn first<T>(a: T, b: T) -> T { a }\nfn main() -> Int { if first(true, false) { first(1, 2) } else { 0 } }",
            "fn twice<T>(x: T) -> T { id(id(x)) }\nfn id<T>(x: T) -> T { x }\nfn main() -> Int { twice(7) + (twice(1.5) as Int) }",
            "fn say(n: Int) { print(n) }\nfn main() { say(1)\n say(2)\n print(1.5)\n print(false) }",
            "fn main() -> Float { sqrt(16.0) + floor(2.7) + fract(1.25) + abs(-2.5) + mix(0.0, 10.0, 0.5) + clamp(5.0, 0.0, 1.0) }",
            "fn main() -> Int { abs(-5) + min(3, 9) + max(3, 9) + abs(0 - 9223372036854775807 - 1) }",
            "fn main() -> Float { min(2.5, 1.5) + max(2.5, 1.5) + sin(0.0) + cos(0.0) }",
        ])
    }
    t.test("lower.tuples.structs") {
        let p = "struct P { var x: Int; var y: Int }\n"
        same([
            "fn main() -> (Int, Float) { (1, 2.5) }",
            "fn main() -> Float { let p = (1, 2.5)\n p.1 }",
            "fn main() -> (Int, (Bool, Float), Int) { (1, (true, 0.5), 3) }",
            "fn swap(p: (Int, Int)) -> (Int, Int) { (p.1, p.0) }\nfn main() -> (Int, Int) { swap((3, 4)) }",
            p + "fn bump(q: P) { q.x += 1 }\nfn main() -> Int { let q = P(x: 1, y: 2)\n bump(q)\n bump(q)\n q.x }",
            p + "fn main() -> P { P(y: 2, x: 1) }",
            p + "fn main() -> Bool { let a = P(x: 1, y: 2)\n let b = a\n b.y = 9\n a.y == 9 }",
            p + "fn main() -> Int { var s = 0\n let q = P(x: 0, y: 5)\n for i in 0..5 { q.x += i\n q.y -= 1\n s += q.x * q.y }\n s }",
            "fn main() -> Float { let v = Vec2(x: 1.0, y: 2.0)\n v.x = v.y * 2.0\n v.x + v.y }",
            "fn main() -> Vec3 { Vec3(z: 3.0, x: 1.0, y: 2.0) }",
            "struct Box<T> { var v: T }\nfn get<T>(b: Box<T>) -> T { b.v }\nfn main() -> (Float, Int, Bool) { (get(Box(v: 2.5)), get(Box(v: 7)), get(Box(v: Box(v: true)).v)) }",
            "struct Pair<A, B> { var a: A; var b: B }\nfn main() -> Pair<Int, Pair<Float, Bool>> { Pair(a: 1, b: Pair(a: 2.5, b: false)) }",
            "struct Node { var v: Int; var next: Node? }\nfn main() -> Int { 1 }",
            "fn main() -> Int { let t = (1, 2)\n let u = ((), 5)\n t.0 + u.1 }",
        ].filter { !$0.contains("Node?") })
    }
    t.test("lower.enums.match") {
        let shape = "enum Shape { Circle(Float); Rect(Float, Float); Empty }\n"
        let opt = "enum Opt<T> { Some(T); None }\n"
        same([
            shape + "fn area(s: Shape) -> Float { match s { Circle(r) => 3.0 * r * r, Rect(w, h) => w * h, Empty => 0.0 } }\nfn main() -> (Float, Float, Float) { (area(Circle(2.0)), area(Rect(2.0, 3.0)), area(Empty)) }",
            shape + "fn main() -> Shape { Rect(1.5, 2.0) }",
            shape + "fn main() -> Shape { Shape.Empty }",
            shape + "fn f(s: Shape) -> Float { match s { Circle(r) | Rect(r, _) => r, Empty => 0.0 } }\nfn main() -> (Float, Float, Float) { (f(Circle(1.0)), f(Rect(2.0, 3.0)), f(Empty)) }",
            "fn sign(n: Int) -> Int { match n { x if x < 0 => -1, 0 => 0, _ => 1 } }\nfn main() -> (Int, Int, Int) { (sign(-5), sign(0), sign(9)) }",
            opt + "fn f(o: Opt<Opt<Int>>) -> Int { match o { Some(Some(x)) => x, Some(None) => 0, None => 1 } }\nfn main() -> (Int, Int, Int) { (f(Some(Some(7))), f(Some(None)), f(None)) }",
            opt + "fn main() -> Opt<(Int, Float)> { Some((1, 2.5)) }",
            opt + "fn main() -> Opt<Bool> { None }",
            "fn f(p: (Bool, Int)) -> Int { match p { (true, n) => n, (false, _) => 0 } }\nfn main() -> (Int, Int) { (f((true, 5)), f((false, 5))) }",
            "fn f(x: Float) -> Int { match x { 0.5 => 1, _ => 0 } }\nfn main() -> (Int, Int) { (f(0.5), f(0.25)) }",
            "fn f(b: Bool) -> Int { match b { true => 1, false => 0 } }\nfn main() -> Int { f(true) + f(false) * 10 }",
            "struct V { var x: Int; var y: Int }\nfn f(v: V) -> Int { match v { V(x: 0, y: b) => b, V(x: a, y: _) => a } }\nfn main() -> (Int, Int) { (f(V(x: 0, y: 9)), f(V(x: 4, y: 9))) }",
            "enum List { Cons(Int, List); Nil }\nfn sum(l: List) -> Int { match l { Cons(h, t) => h + sum(t), Nil => 0 } }\nfn main() -> Int { sum(Cons(1, Cons(2, Cons(3, Nil)))) }",
            "enum List { Cons(Int, List); Nil }\nfn build(n: Int) -> List { var l = Nil\n for i in 0..n { l = Cons(i, l) }\n l }\nfn len2(l: List) -> Int { var n = 0\n var c = l\n while true { match c { Cons(_, t) => { n += 1\n c = t }, Nil => { break } } }\n n }\nfn main() -> Int { len2(build(500)) }",
            "fn f(n: Int) -> Int { var r = 0\n match n { 1 | 2 | 3 => { r = 10 }, 4 => { r = 20 }, _ => { r = 30 } }\n r }\nfn main() -> (Int, Int, Int, Int) { (f(1), f(3), f(4), f(9)) }",
            "fn f(n: Int) -> Int { var hits = 0\n let r = match n { x if { hits += 1\n x > 5 } => 1, x if { hits += 10\n x > 2 } => 2, _ => 3 }\n r * 100 + hits }\nfn main() -> (Int, Int, Int) { (f(9), f(3), f(0)) }",
            "enum E { A(Int, Int); B(Int, Int); C }\nfn f(e: E) -> Int { match e { A(x, 0) | B(0, x) => x, A(a, b) => a + b, B(a, b) => a * b, C => -1 } }\nfn main() -> (Int, Int, Int, Int, Int) { (f(A(5, 0)), f(B(0, 6)), f(A(2, 3)), f(B(2, 3)), f(C)) }",
            "fn main() -> Int { let x = match 3 { 3 => { return 42 }, _ => 1 }\n x }",
            "fn main() -> Int { var s = 0\n for i in 0..10 { s += match i % 3 { 0 => continue, 1 => 1, _ => { if i > 6 { break }\n 100 } } }\n s }",
        ])
    }
    t.test("lower.strings.arrays") {
        let sort = "fn sort(a: [Int]) {\n let n = len(a)\n for i in 0..n { for j in 0..(n - 1 - i) { if a[j] > a[j + 1] { let t = a[j]\n a[j] = a[j + 1]\n a[j + 1] = t } } }\n}\n"
        same([
            "fn main() -> String { \"ab\" + \"c\" }",
            "fn main() -> Int { len(\"h\u{e9}llo\") }",
            "fn main() -> Bool { \"a\" + \"b\" == \"ab\" }",
            "fn main() -> Bool { \"a\" != \"a\" }",
            "fn main() -> String { toString(42) + toString(1.5) + toString(true) + toString(\"s\") }",
            "fn main() { print(1)\n print(2.5)\n print(true)\n print(\"s\")\n print(0.1 + 0.2)\n print(\"\") }",
            "fn main() -> String { var s = \"\"\n for i in 0..20 { s += toString(i) + \",\" }\n s }",
            "fn f(s: String) -> Int { match s { \"a\" => 1, \"b\" => 2, _ => 3 } }\nfn main() -> (Int, Int, Int) { (f(\"a\"), f(\"b\"), f(\"zz\")) }",
            "fn main() -> [Int] { [3, 1, 2] }",
            "fn main() -> [Int] { let a: [Int] = []\n a }",
            "fn main() -> [Int] { let a = [3, 1, 2]\n push(a, 9)\n a[1] += 5\n a[0] = a[0] * 2\n a }",
            "fn main() -> Int { let a = [1, 2, 3]\n let b = a\n push(b, 4)\n pop(a) + len(a) }",
            "fn main() -> [[Int]] { let g = [[1], [2, 3]]\n g[1][0] = 7\n g }",
            "fn main() -> [Float] { let a = [1.5, 2.5]\n push(a, 0.25)\n a[0] += a[2]\n a }",
            "fn main() -> [Bool] { [true, false, true] }",
            "fn main() -> [String] { let a = [\"x\"]\n push(a, \"y\" + \"z\")\n a }",
            "fn main() -> [(Int, String)] { [(1, \"a\"), (2, \"b\")] }",
            sort + "fn main() -> [Int] { let a = [5, 2, 9, 1, 5, 6, -3]\n sort(a)\n a }",
            "fn main() -> Int { let n = 100\n var flags: [Bool] = []\n for i in 0..n + 1 { push(flags, true) }\n var count = 0\n for i in 2..n + 1 { if flags[i] { count += 1\n var j = i * i\n while j <= n { flags[j] = false\n j += i } } }\n count }",
            "fn main() -> Int { var a: [Int] = []\n for i in 0..5000 { push(a, i) }\n var s = 0\n for i in 0..5000 { s += a[i] }\n while len(a) > 10 { pop(a) }\n s + len(a) }",
            "fn main() -> Int { var a: [String] = []\n for i in 0..300 { push(a, toString(i) + \"!\") }\n var n = 0\n for i in 0..300 { n += len(a[i]) }\n n }",
            "fn main() -> Int { let a = [1, 2]\n a[2] }", "fn main() -> Int { let a = [1, 2]\n a[-1] }",
            "fn main() { let a = [1]\n a[1] = 5 }", "fn main() { let a = [1]\n a[3] += 5 }",
            "fn main() -> Int { let a: [Int] = []\n pop(a) }",
            "fn main() -> Int { let a = [1, 2, 3]\n a[1] = { pop(a)\n pop(a)\n 5 }\n 0 }",
            "fn main() -> Int { let a = [1, 2, 3]\n a[2] += { pop(a)\n pop(a)\n 5 }\n 0 }",
            "fn main() { print(\"before\")\n let a = [1]\n print(a[5]) }",
            "struct S { var name: String; var tags: [String] }\nfn main() -> S { let s = S(name: \"n\", tags: [])\n push(s.tags, \"t\")\n s.name += \"!\"\n s }",
            "enum T { Leaf(String); Node([T]) }\nfn size(t: T) -> Int { match t { Leaf(s) => len(s), Node(c) => { var n = 0\n for i in 0..len(c) { n += size(c[i]) }\n n } } }\nfn main() -> Int { size(Node([Leaf(\"ab\"), Node([Leaf(\"c\"), Leaf(\"def\")])])) }",
        ])
    }
    t.test("lower.gc.stress") {
        // The same programs with a tiny heap and a collection at every allocation.
        let progs = [
            "fn main() -> Int { var a: [String] = []\n for i in 0..400 { push(a, toString(i) + \"!\") }\n var n = 0\n for i in 0..400 { n += len(a[i]) }\n n }",
            "enum List { Cons(Int, List); Nil }\nfn build(n: Int) -> List { var l = Nil\n for i in 0..n { l = Cons(i, l) }\n l }\nfn sum(l: List) -> Int { match l { Cons(h, t) => h + sum(t), Nil => 0 } }\nfn main() -> Int { sum(build(800)) }",
            "fn main() -> [String] { var a: [String] = []\n for i in 0..50 { push(a, \"k\" + toString(i * i)) }\n a }",
        ]
        for src in progs {
            let heap = Heap()
            heap.stress = .everyAllocation
            compareBackends(t, src, heap: heap)
        }
    }
    t.test("lower.closures") {
        let mapFn = "fn map<T, U>(a: [T], f: (T) -> U) -> [U] { var out: [U] = []\n for i in 0..len(a) { push(out, f(a[i])) }\n out }\n"
        let opt = "enum Opt<T> { Some(T); None }\n"
        same([
            "fn main() -> Int { var c = 0\n let inc = { () in c += 1 }\n inc()\n inc()\n c }",
            "fn main() -> Int { var fs: [() -> Int] = []\n for i in 0..3 { push(fs, { () in i }) }\n fs[0]() + fs[1]() * 10 + fs[2]() * 100 }",
            "fn adder(n: Int) -> (Int) -> Int { { x in x + n } }\nfn main() -> Int { adder(5)(3) }",
            "fn dbl(x: Int) -> Int { x * 2 }\nfn apply(f: (Int) -> Int, x: Int) -> Int { f(x) }\nfn main() -> Int { apply(dbl, 4) + apply({ x in x + 1 }, 4) }",
            mapFn + "fn main() -> [Int] { map([1, 2, 3], { x in x * x }) }",
            mapFn + "fn main() -> [String] { map([1, 2], { x in toString(x) + \"!\" }) }",
            mapFn + "fn main() -> ([Float], [Int]) { (map([1.5, 2.5], { x in x * 2.0 }), map([1, 2], { x in x + 1 })) }",
            "fn twice(f: (Int) -> Int) -> (Int) -> Int { { x in f(f(x)) } }\nfn main() -> Int { twice({ x in x + 3 })(10) }",
            "fn main() -> Int { let make = { (start: Int) -> () -> Int in\n var n = start\n { () in n += 1\n n } }\n let c = make(10)\n c()\n c() }",
            "fn main() -> Int { let f = { x in return x + 1\n 0 }\n f(1) }",
            "fn main() -> (Int, Int) { var n = 0\n let get = { () in n }\n let set = { (v: Int) in n = v }\n set(5)\n let a = get()\n n += 1\n (a, get()) }",
            "fn main() -> Int { var fs: [() -> Int] = []\n for i in 0..3 { var n = i\n push(fs, { () in n += 10\n n }) }\n fs[0]() + fs[0]() + fs[1]() + fs[2]() }",
            "fn main() -> Int { var s = 0\n let add = { (x: Int) in s += x }\n for i in 0..10 { if i % 2 == 0 { add(i) } else { s += 100 } }\n s }",
            "fn main() -> Int { var n = 1\n let outer = { () in var m = 10\n let inner = { () in n += 1\n m += n\n m }\n inner() + inner() }\n outer() + n }",
            "fn main() -> Int { var n = 5\n let f = { () in n }\n n = 6\n f() }",
            "fn main() -> Int { let x = 5\n let f = { () in x }\n f() + x }",
            "fn main() -> Int { var n = 1\n let f = { () in n += 1\n n }\n n += f() * 10\n n }",
            "fn mk<T>(x: T) -> () -> T { { () in x } }\nfn main() -> (Int, Float, String) { (mk(1)(), mk(2.5)(), mk(\"s\")()) }",
            "struct Counter { var n: Int }\nfn main() -> Int { let c = Counter(n: 0)\n let bump = { () in c.n += 1 }\n bump()\n bump()\n c.n }",
            "struct H { var f: (Int) -> Int }\nfn main() -> Int { let h = H(f: { x in x * 7 })\n h.f(6) }",
            "fn main() { let say = { (s: String) in print(s) }\n say(\"hi\")\n let nop = { () in }\n nop() }",
            "fn fib(n: Int) -> Int { if n < 2 { n } else { fib(n - 1) + fib(n - 2) } }\nfn main() -> Int { let f = fib\n f(15) }",
            "fn id<T>(x: T) -> T { x }\nfn main() -> (Int, String) { let g: (Int) -> Int = id\n (g(3), id(\"s\")) }",
            opt + mapFn + "fn main() -> [Opt<Int>] { map([1, 2], Some) }",
            "enum S { Rect(Float, Float); Circle(Float) }\nfn app(f: (Float, Float) -> S) -> S { f(2.0, 3.0) }\nfn main() -> S { app(S.Rect) }",
            "fn main() -> Int { let f = { (x: Int) in match x { 0 => 100, n => n } }\n f(0) + f(5) }",
            "fn main() -> Int { var total = 0\n let fs = [{ (x: Int) in x + 1 }, { (x: Int) in x * 2 }]\n for i in 0..len(fs) { total += fs[i](10) }\n total }",
            "fn main() -> Int { let f = { (x: Int) in x }\n f(1 / 0) }",
            "fn main() -> Int { var depth = 0\n let g = { () in depth += 1\n depth }\n g() + g() + g() }",
            "fn compose(f: (Int) -> Int, g: (Int) -> Int) -> (Int) -> Int { { x in g(f(x)) } }\nfn main() -> Int { compose({ x in x + 1 }, { x in x * 10 })(4) }",
            "fn main() -> String { var s = \"\"\n let add = { (x: String) in s += x }\n add(\"a\")\n add(\"b\")\n s }",
        ])
    }
    t.test("lower.globals") {
        same([
            "var counter = 0\nfn bump() { counter += 1 }\nfn main() -> Int { bump()\n bump()\n counter }",
            "fn sq(x: Int) -> Int { x * x }\nlet k = sq(7)\nfn main() -> Int { k }",
            "let a = 2\nlet b = a * 10\nfn main() -> Int { b }",
            "fn f() -> Int { b }\nlet a = f()\nlet b = 1\nfn main() -> Int { a }",
            "var b = 1\nfn f() { b = 2 }\nfn h() -> Int { f()\n 5 }\nlet a = h()\nfn main() -> Int { a + b }",
            "fn t(n: Int) -> Int { print(n)\n n }\nlet x = t(1) + t(2)\nlet y = t(3)\nfn main() -> Int { print(9)\n x + y }",
            "var log: [String] = []\nfn note(s: String) -> Int { push(log, s)\n len(log) }\nlet x = note(\"a\")\nlet y = note(\"b\")\nfn main() -> (Int, Int, [String]) { (x, y, log) }",
            "var g = 1.5\nfn main() -> Float { g *= 2.0\n g += 0.25\n g }",
            "var name = \"a\"\nfn main() -> String { name += \"b\"\n name }",
            "let f = { (x: Int) in x * 3 }\nfn main() -> Int { f(4) }",
            "fn dbl(x: Int) -> Int { x * 2 }\nlet f = dbl\nfn main() -> Int { f(21) }",
            "struct P { var x: Int }\nlet p = P(x: 1)\nfn main() -> Int { p.x += 4\n p.x }",
            "var flags = [true, false]\nfn main() -> Bool { flags[1] = true\n flags[0] && flags[1] }",
            "var n = 0\nfn main() -> Int { n = 1\n let f = { () in n += 10\n n }\n f() + n }",
            "let scale = 2.5\nlet shifted = scale + 1.0\nfn main() -> (Float, Float) { (scale, shifted) }",
            "fn main() -> Int { x = 1\n x }\nvar x = 0",
        ])
    }
    t.test("lower.closures.gc") {
        let progs = [
            "fn main() -> Int { var fs: [() -> Int] = []\n for i in 0..200 { var n = i\n push(fs, { () in n += 1\n n }) }\n var s = 0\n for i in 0..200 { s += fs[i]() + fs[i]() }\n s }",
            "var names: [String] = []\nlet add = { (s: String) in push(names, s + \"!\") }\nfn main() -> Int { for i in 0..100 { add(toString(i)) }\n var n = 0\n for i in 0..100 { n += len(names[i]) }\n n }",
            "enum Opt<T> { Some(T); None }\nfn map<T, U>(a: [T], f: (T) -> U) -> [U] { var out: [U] = []\n for i in 0..len(a) { push(out, f(a[i])) }\n out }\nfn main() -> [Opt<String>] { map([\"a\", \"b\", \"c\"], { s in Some(s + s) }) }",
        ]
        for src in progs {
            let heap = Heap()
            heap.stress = .everyAllocation
            compareBackends(t, src, heap: heap)
        }
    }
}
