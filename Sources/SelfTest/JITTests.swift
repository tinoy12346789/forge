import Foundation

// Scalar programs on machine code. compareBackends runs each one on the interpreter, the IR and the JIT.

func jitTests(_ t: TestRunner) {
    t.test("jit.arithmetic") {
        let progs = [
            "fn main() -> Int { 9223372036854775807 + 1 }",
            "fn main() -> Int { let a = -9223372036854775807 - 1\n let b = -1\n a / b }",
            "fn main() -> Int { let a = -9223372036854775807 - 1\n let b = -1\n a % b }",
            "fn f(a: Int, b: Int) -> Int { a % b }\nfn main() -> Int { f(-17, 5) * 100 + f(17, -5) * 10 + f(-17, -5) }",
            "fn f(a: Int, b: Int) -> Int { a / b }\nfn main() -> Int { f(-17, 5) * 100 + f(17, -5) * 10 + f(-17, -5) }",
            "fn f(a: Int, b: Int) -> Int { a / b }\nfn main() -> Int { f(1, 0) }",
            "fn f(a: Int, b: Int) -> Int { a % b }\nfn main() -> Int { f(1, 0) }",
            "fn f(a: Int, s: Int) -> Int { (a << s) + (a >> s) }\nfn main() -> Int { f(-1000, 3) + f(12345, 64) + f(7, 65) + f(-8, 200) }",
            "fn f(a: Int, b: Int) -> Int { (a & b) + (a | b) * 2 + (a ^ b) * 3 }\nfn main() -> Int { f(0x0F0F, 0x00FF) }",
            "fn main() -> Int { -(5 * 7) }",
            "fn f(a: Int) -> Int { -a }\nfn main() -> Int { f(-9223372036854775807 - 1) }",
        ]
        for p in progs { compareBackends(t, p) }
    }
    t.test("jit.floats") {
        let progs = [
            "fn main() -> Float { 1.5 * 4.0 + 0.25 - 10.0 / 8.0 }",
            "fn f(x: Float) -> Float { -x }\nfn main() -> Float { f(0.0) }",
            "fn f(a: Float, b: Float) -> Bool { a < b }\nfn nan() -> Float { 0.0 / 0.0 }\nfn main() -> Int { var r = 0\n let n = nan()\n if f(n, 1.0) { r += 1 }\n if f(1.0, n) { r += 2 }\n if n == n { r += 4 }\n if n != n { r += 8 }\n if n <= 1.0 { r += 16 }\n if n >= 1.0 { r += 32 }\n if n > 1.0 { r += 64 }\n r }",
            "fn main() -> Int { var r = 0\n let a = 1.0\n let b = 2.0\n if a < b { r += 1 }\n if a <= b { r += 2 }\n if a > b { r += 4 }\n if a >= b { r += 8 }\n if a == b { r += 16 }\n if a != b { r += 32 }\n if a <= a { r += 64 }\n if a >= a { r += 128 }\n r }",
            "fn f(x: Float) -> Int { x as Int }\nfn main() -> Int { f(1e30) + f(-1e30) + f(0.0 / 0.0) + f(-7.9) + f(7.9) }",
            "fn main() -> Float { (-9223372036854775807 - 1) as Float + (3 as Float) }",
            "fn main() -> Float { sqrt(2.0) + sin(1.0) + cos(1.0) + floor(-2.5) + abs(-3.5) }",
            "fn main() -> Float { min(1.0, 2.0) + max(1.0, 2.0) + clamp(5.0, 0.0, 1.0) + mix(0.0, 10.0, 0.25) + fract(2.75) }",
            "fn main() { print(1.5)\n print(1.0 / 0.0)\n print(0.0 / 0.0)\n print(-0.0)\n print(1e21) }",
        ]
        for p in progs { compareBackends(t, p) }
    }
    t.test("jit.control") {
        let progs = [
            "fn fib(n: Int) -> Int { if n < 2 { n } else { fib(n - 1) + fib(n - 2) } }\nfn main() -> Int { fib(22) }",
            "fn even(n: Int) -> Bool { if n == 0 { true } else { odd(n - 1) } }\nfn odd(n: Int) -> Bool { if n == 0 { false } else { even(n - 1) } }\nfn main() -> Bool { even(100) && !odd(100) }",
            "fn main() -> Int { var s = 0\n var i = 0\n while true { i += 1\n if i > 1000 { break }\n if i % 2 == 0 { continue }\n s += i }\n s }",
            "fn main() { for i in 0..5 { print(i * i) }\n print(true)\n print(false) }",
            "fn f(n: Int) -> Int { if n > 3 { return n * 2 }\n var s = 0\n for i in 0..n { s += i }\n s }\nfn main() -> Int { f(2) + f(10) }",
            "fn side(x: Int) -> Bool { print(x)\n x > 0 }\nfn main() -> Bool { side(0) && side(1) || side(2) && !side(0) }",
            "fn main() -> Int { var a = 1\n var b = 2\n var c = 3\n for i in 0..7 { let t = a\n a = b\n b = c\n c = t + i }\n a * 100 + b * 10 + c }",
            "fn gcd(a: Int, b: Int) -> Int { if b == 0 { a } else { gcd(b, a % b) } }\nfn main() -> Int { gcd(1071, 462) * 1000 + gcd(17, 5) }",
        ]
        for p in progs { compareBackends(t, p) }
    }
    t.test("jit.depth") {
        let progs = [
            "fn down(n: Int) -> Int { if n == 0 { 0 } else { 1 + down(n - 1) } }\nfn main() -> Int { down(5000) }",
            "fn down(n: Int) -> Int { if n == 0 { 0 } else { 1 + down(n - 1) } }\nfn main() -> Int { down(9990) }",
            "fn down(n: Int) -> Int { if n == 0 { 0 } else { 1 + down(n - 1) } }\nfn main() -> Int { down(20000) }",
            "fn forever(n: Int) -> Int { forever(n + 1) + 1 }\nfn main() -> Int { forever(0) }",
        ]
        for p in progs { compareBackends(t, p) }
    }
    t.test("jit.gc") {
        // References held only in JIT frames must survive and be updated when the collector moves objects.
        let progs = [
            "struct P { var x: Int; var next: [P] }\nfn mk(n: Int) -> Int { if n == 0 { 0 } else { let p = P(x: n, next: [])\n let r = mk(n - 1)\n push(p.next, P(x: r, next: []))\n p.x + p.next[0].x } }\nfn main() -> Int { mk(300) }",
            "fn main() -> Int { var fs: [(Int) -> Int] = []\n for i in 0..60 { let k = [i, i * 2]\n push(fs, { x in x + k[0] + k[1] }) }\n var s = 0\n for i in 0..60 { s += fs[i](i) }\n s }",
            "fn tree(d: Int) -> [Int] { if d == 0 { [1] } else { let a = tree(d - 1)\n let b = tree(d - 1)\n var r: [Int] = []\n for i in 0..len(a) { push(r, a[i]) }\n for i in 0..len(b) { push(r, b[i] + 1) }\n r } }\nfn main() -> Int { let t = tree(7)\n var s = 0\n for i in 0..len(t) { s += t[i] }\n s }",
            "fn main() -> String { var s = \"\"\n for i in 0..120 { s += toString(i) }\n s }",
            "fn f(a: [Int]) -> Int { a[10] }\nfn main() -> Int { f([1, 2, 3]) }",
            "fn main() -> Int { var a: [Int] = []\n for i in 0..100000 { push(a, i) }\n len(a) }",
        ]
        for p in progs {
            let heap = Heap()
            heap.stress = .everyAllocation
            compareBackends(t, p, heap: heap)
            let heap2 = Heap()
            heap2.stress = .random(seed: 7, oneIn: 3)
            compareBackends(t, p, heap: heap2)
            compareBackends(t, p)
        }
    }
    t.test("jit.inlineAlloc") {
        // Records are allocated inline from the eden bump pointer. A tiny eden forces frequent trips through
        // the slow path, where the collector runs; the heap is verified after every collection.
        let progs = [
            "struct N { var v: Int\n var w: Float\n var b: Bool\n var next: [N] }\nfn main() -> Float { var ring: [N] = []\n for i in 0..40 { push(ring, N(v: i, w: 0.5, b: true, next: [])) }\n var s = 0.0\n for i in 0..20000 { let n = N(v: i, w: i as Float, b: i % 2 == 0, next: [])\n ring[i % 40] = n\n s += ring[(i + 7) % 40].w + (n.v as Float) }\n s }",
            "struct P { var x: Int\n var y: Int }\nfn main() -> Int { var s = 0\n for i in 0..50000 { let p = P(x: i, y: 2)\n s += p.x * p.y }\n s }",
            "struct P { var a: [Int]\n var n: Int }\nfn f(d: Int) -> Int { if d == 0 { 1 } else { let p = P(a: [d], n: d)\n let r = f(d - 1)\n r + p.a[0] + p.n } }\nfn main() -> Int { var s = 0\n for i in 0..200 { s += f(40) }\n s }",
        ]
        for p in progs {
            var cfg = HeapConfig()
            cfg.edenBytes = 32 << 10
            cfg.survivorBytes = 16 << 10
            let heap = Heap(cfg)
            heap.verifyAfterCollection = true
            compareBackends(t, p, heap: heap)
            t.check(heap.verifyFailures.isEmpty, "heap verification failed: \(heap.verifyFailures.prefix(2))")
            compareBackends(t, p)
        }
    }
    t.test("jit.inlineArray") {
        // Array literals allocate the array object and its storage in one bump. Check every size class
        // boundary (empty, tiny, the 1000-element limit and just past it), reference and float storage,
        // and a tiny eden so the slow path and the collector run in between.
        func lit(_ n: Int, float: Bool = false) -> String {
            "[" + (0..<n).map { float ? "\($0).5" : "\($0)" }.joined(separator: ", ") + "]"
        }
        var progs = [
            "fn main() -> Int { var s = 0\n for i in 0..3000 { let a: [Int] = []\n push(a, i)\n s += len(a) + a[0] }\n s }",
            "fn main() -> Int { var s = 0\n for i in 0..3000 { let a = [i, i + 1, i + 2]\n s += a[0] + a[1] * a[2] + len(a) }\n s }",
            "fn main() -> Float { var s = 0.0\n for i in 0..3000 { let a = [0.5, i as Float, 2.5]\n s += a[0] + a[1] + a[2] }\n s }",
            "fn main() -> Int { var s = 0\n for i in 0..2000 { let r = [[i], [i, 1], []]\n s += len(r) + r[0][0] + r[1][1] + len(r[2]) }\n s }",
            "fn main() -> Int { let a = \(lit(1000))\n var s = 0\n for i in 0..len(a) { s += a[i] }\n s + len(a) }",
            "fn main() -> Int { let a = \(lit(1001))\n var s = 0\n for i in 0..len(a) { s += a[i] }\n s + len(a) }",
            "fn main() -> Int { var s = 0\n for k in 0..40 { let a = \(lit(17))\n let b = \(lit(2))\n s += a[16] + b[1] + len(a) + k }\n s }",
            "fn main() -> Float { let a = \(lit(300, float: true))\n var s = 0.0\n for i in 0..len(a) { s += a[i] }\n s }",
        ]
        progs.append("fn main() -> Int { let a = [1, 2, 3]\n a[3] }")
        for p in progs {
            var cfg = HeapConfig()
            cfg.edenBytes = 32 << 10
            cfg.survivorBytes = 16 << 10
            let heap = Heap(cfg)
            heap.verifyAfterCollection = true
            compareBackends(t, p, heap: heap)
            t.check(heap.verifyFailures.isEmpty, "heap verification failed: \(heap.verifyFailures.prefix(2))")
            let stress = Heap()
            stress.stress = .random(seed: 11, oneIn: 3)
            compareBackends(t, p, heap: stress)
            compareBackends(t, p)
        }
    }
    t.test("jit.layout") {
        // Loop shapes that exercise block reordering: rotated loops, nested loops, break and continue from
        // several depths, loops that never run, and conditions with and without carried values.
        let progs = [
            "fn main() -> Int { var s = 0\n var i = 0\n while i < 100 { s += i\n i += 1 }\n s }",
            "fn main() -> Int { var s = 0\n var i = 10\n while i < 5 { s += i\n i += 1 }\n s }",
            "fn main() -> Int { var s = 0\n for i in 0..30 { for j in 0..i { if (i + j) % 3 == 0 { continue }\n if j > 20 { break }\n s += i * j } }\n s }",
            "fn main() -> Int { var s = 0\n var i = 0\n while true { i += 1\n if i % 2 == 0 { continue }\n if i > 99 { break }\n var j = 0\n while j < i { s += j\n j += 1\n if s > 100000 { break } } }\n s }",
            "fn f(n: Int) -> Int { var a = 0\n var b = 1\n var i = 0\n while i < n { let t = a + b\n a = b\n b = t % 1000003\n i += 1 }\n a }\nfn main() -> Int { f(0) + f(1) + f(2) + f(500) }",
            "fn main() -> Int { var s = 0\n for i in 0..50 { var k = i\n while k > 0 { if k % 7 == 0 { k -= 3 } else { k -= 1 }\n s += k }\n if s > 5000 { return s } }\n s }",
            "fn main() -> Float { var x = 1.0\n var n = 0\n while x < 1000.0 { x = x * 1.7 + 0.1\n n += 1 }\n x + (n as Float) }",
            "fn main() -> Int { var a = [3, 1, 2]\n var s = 0\n for i in 0..len(a) { var j = 0\n while j < len(a) { if a[j] > a[i] { s += 1 }\n j += 1 } }\n s + a[5] }",
        ]
        for p in progs { compareBackends(t, p) }
    }
    t.test("jit.regs") {
        // More simultaneously live values than registers, with calls in between, so values must spill and
        // callee-saved registers must survive nested calls (also through recursion and traps).
        var live = "fn id(x: Int) -> Int { x + 0 }\nfn main() -> Int {\n"
        for k in 0..<30 { live += "let a\(k) = id(\(k + 1))\n" }
        live += "var s = 0\nfor i in 0..5 {\n"
        for k in 0..<30 { live += "s += a\(k) * id(i + \(k))\n" }
        live += "}\n s"
        for k in 0..<30 { live += " + a\(k)" }
        live += " }"
        compareBackends(t, live)
        var fl = "fn half(x: Float) -> Float { x * 0.5 }\nfn main() -> Float {\n"
        for k in 0..<20 { fl += "let f\(k) = half(\(k).5)\n" }
        fl += "var s = 0.0\nfor i in 0..4 {\n"
        for k in 0..<20 { fl += "s += f\(k) * half(i as Float + \(k).0)\n" }
        fl += "}\n s"
        for k in 0..<20 { fl += " + f\(k)" }
        fl += " }"
        compareBackends(t, fl)
        let progs = [
            "fn f(n: Int, a: Int, b: Int, c: Int) -> Int { if n == 0 { a + b + c } else { let x = a * 3 + n\n let y = f(n - 1, b, c, x)\n y + x + a + b + c } }\nfn main() -> Int { f(40, 1, 2, 3) }",
            "fn g(a: Int, b: Int) -> Int { a / b }\nfn f(a: Int, b: Int, c: Int) -> Int { let t = a * b + c\n let u = g(t, c - 3)\n u + t + a + b }\nfn main() -> Int { f(5, 6, 3) }",
            "fn main() -> Int { var a = 0\n var b = 1\n var c = 2\n var d = 3\n var e = 4\n var f = 5\n var g = 6\n var h = 7\n var i = 8\n var j = 9\n var k = 10\n var l = 11\n var m = 12\n var n = 13\n var o = 14\n for it in 0..50 { let t = a + b\n a = b + c\n b = c + d\n c = d + e\n d = e + f\n e = f + g\n f = g + h\n g = h + i\n h = i + j\n i = j + k\n j = k + l\n k = l + m\n l = m + n\n m = n + o\n n = o + t\n o = t % 1000 + it }\n a + b + c + d + e + f + g + h + i + j + k + l + m + n + o }",
            "fn main() -> Int { var s = 0\n for i in 0..200 { for j in 0..200 { if (i * j) % 7 == 3 { s += i } else { s -= j } } }\n s }",
            "fn main() -> Float { var x = 0.0\n var y = 1.0\n for i in 0..300 { let t = x * 0.9 + y * 0.1\n y = y * 0.95 - x * 0.05 + 0.01\n x = t + sin(i as Float) * 0.001 }\n x + y }",
        ]
        for p in progs { compareBackends(t, p) }
    }
    t.test("jit.immediates") {
        // Division and remainder by powers of two (negative and extreme dividends), constants as immediates,
        // and compare-and-branch fusion with and without block arguments on the edges.
        let xs = "[0, 1, -1, 7, -7, 1023, -1023, 9223372036854775807, -9223372036854775807 - 1]"
        var body = "fn main() -> Int { let a = \(xs)\n var r = 0\n"
        for d in [2, 4, 8, 1024, 4611686018427387904] {
            body += "for i in 0..len(a) { r = r * 31 + a[i] / \(d)\n r = r * 31 + a[i] % \(d) }\n"
        }
        compareBackends(t, body + "r }")
        let progs = [
            "fn main() -> Int { var s = 0\n for i in -50..50 { s += i / 4 * 3 + i % 8 }\n s }",
            "fn main() -> Int { var s = 0\n for i in 0..100 { if i < 4095 { s += 4095 } else { s -= 4096 }\n if i >= 50 { s += i } }\n s }",
            "fn f(a: Int, b: Int) -> Int { if a == b { a } else if a < 4096 { b + 4095 } else { 4096 - b } }\nfn main() -> Int { f(3, 3) + f(2, 9) + f(5000, 7) + f(-1, 0) }",
            "fn main() -> Int { var a = 1\n var b = 2\n for i in 0..40 { if a < b { let t = a\n a = b\n b = t + i } else { a += 1 } }\n a * 100 + b }",
            "fn main() -> Bool { let a = 5\n let b = true\n a == 5 && b == true }",
            "fn main() -> Int { var s = 0\n for i in 0..30 { if i % 2 == 0 && i % 3 != 0 { s += i } }\n s }",
        ]
        for p in progs { compareBackends(t, p) }
    }
    t.test("jit.floatRegisters") {
        // Float values rotating and swapping through block parameters (cycles in the parallel move).
        var many = "fn main() -> Float {\n"
        for k in 0..<30 { many += "var f\(k) = \(k).5\n" }
        many += "var s = 0.0\nfor i in 0..40 {\n"
        for k in 0..<30 { many += "f\(k) = f\((k + 1) % 30) * 0.5 + f\(k) * 0.25 + (i as Float)\n" }
        many += "s += f0 + f29\n}\n s }"
        let progs = [
            "fn main() -> Float { var a = 1.5\n var b = 2.5\n var c = 3.5\n for i in 0..10 { let t = a\n a = b\n b = c\n c = t + 0.25 }\n a * 100.0 + b * 10.0 + c }",
            "fn main() -> Float { var a = 1.0\n var b = 2.0\n for i in 0..7 { let t = a\n a = b\n b = t }\n a * 10.0 + b }",
            "fn main() -> Int { let n = 0.0 / 0.0\n var r = 0\n var x = 1.0\n for i in 0..6 { if x < n { r += 1 } else { r += 10 }\n if n <= x { r += 100 }\n if x >= n { r += 1000 }\n if x != n { r += 10000 }\n if x == x { r += 100000 }\n x += 1.0 }\n r }",
            "fn main() -> Int { var r = 0\n var x = -2.0\n while x < 2.0 { if x > 0.5 { r += 3 } else if x <= -1.0 { r += 5 } else { r += 7 }\n x += 0.25 }\n r }",
            "struct P { var x: Float, var y: Float }\nfn main() -> Float { var p = P(x: 1.5, y: 2.5)\n var a: [Float] = []\n for i in 0..20 { push(a, p.x * (i as Float))\n p.x = p.y + 0.5\n p.y = p.y * 1.1 }\n var s = 0.0\n for i in 0..len(a) { s += a[i] }\n s + p.x + p.y }",
            "fn g(x: Float, y: Float) -> Float { x * y + 1.0 }\nfn main() -> Float { var a = 1.0\n var b = 2.0\n var c = 3.0\n for i in 0..12 { a = g(a, b) * 0.1\n b = g(b, c) * 0.1\n c = g(c, a) * 0.1 }\n a + b + c }",
            "fn main() -> Int { var s = 0\n var x = 0.5\n for i in 0..50 { s += (x * 100.0) as Int\n x = x * 1.07 - 0.01 }\n s }",
            "fn main() -> Float { var s = 0.0\n var x = -7.3\n for i in 0..60 { s += floor(x) + abs(x) * 0.5 + sqrt(abs(x))\n x += 0.31 }\n s }",
            "fn main() -> Float { let n = 0.0 / 0.0\n let z = 0.0\n return floor(n) + sqrt(0.0 - 1.0) + abs(0.0 - z) + floor(0.0 - 0.0) + sqrt(z) + abs(1e308 * 10.0) + floor(0.0 - 1e308 * 10.0) }",
            "fn g(x: Float) -> Float { x + 1.0 }\nfn main() -> Float { var a = 2.0\n var b = 3.0\n for i in 0..20 { let r = sqrt(a * b)\n let q = g(r)\n a = floor(q) + abs(b - a)\n b = q * 0.5 + sqrt(a) }\n a + b }",
            many,
        ]
        for p in progs { compareBackends(t, p) }
    }
    t.test("jit.shapes") {
        // many loop-carried variables: more than 12 block arguments on one edge
        var vars = "", step = "", sum = ""
        for k in 0..<20 { vars += "var v\(k) = \(k)\n"; step += "v\(k) = v\((k + 1) % 20) + \(k)\n"; sum += (k == 0 ? "" : " + ") + "v\(k) * \(k + 1)" }
        compareBackends(t, "fn main() -> Int { \(vars) for i in 0..9 { \(step) }\n \(sum) }")
        // a frame larger than the 32 KB direct-offset range
        var big = "fn main() -> Int { var s = 0\n"
        for k in 0..<5200 { big += "let a\(k) = s + \(k)\n s = a\(k) % 1000\n" }
        big += "s }"
        compareBackends(t, big)
        // a call from a function with a big frame
        compareBackends(t, big.replacingOccurrences(of: "fn main() -> Int {", with: "fn big() -> Int {") + "\nfn id(x: Int) -> Int { x }\nfn main() -> Int { id(big()) + id(1) }")
        // many parameters
        compareBackends(t, "fn f(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int) -> Int { a + b * 2 + c * 3 + d * 4 + e * 5 + f * 6 + g * 7 + h * 8 + i * 9 + j * 10 }\nfn main() -> Int { f(1, 2, 3, 4, 5, 6, 7, 8, 9, 10) }")
    }
}
