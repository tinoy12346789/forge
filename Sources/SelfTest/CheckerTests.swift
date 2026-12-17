import Foundation

private func msgs(_ s: String) -> [String] { checkSource(s).diagnostics.map { $0.message } }

private func sig(_ s: String, _ name: String) -> String {
    guard let f = checkSource(s).fns[name] else { return "?" }
    return "(" + f.params.map { $0.description }.joined(separator: ", ") + ") -> \(f.ret)"
}

func checkerTests(_ t: TestRunner) {
    func clean(_ s: String) {
        let m = msgs(s)
        t.check(m.isEmpty, "expected no errors, got \(m) for: \(s)")
    }
    func fails(_ s: String, _ frag: String) {
        let m = msgs(s)
        t.check(m.contains { $0.contains(frag) }, "expected '\(frag)' in \(m) for: \(s)")
    }

    t.test("checker.inference") {
        t.check(sig("fn f() { 1 + 2 }", "f") == "() -> Int", sig("fn f() { 1 + 2 }", "f"))
        t.check(sig("fn g(x: Float) -> Float { x * 2.0 }", "g") == "(Float) -> Float")
        t.check(sig("fn h(a: Int) { let b = a + 1\n b }", "h") == "(Int) -> Int")
        t.check(sig("fn u() { let x = 1 }", "u") == "() -> Unit")
        t.check(sig("fn s() { \"a\" + \"b\" }", "s") == "() -> String")
        t.check(sig("fn c(a: Int) { a > 1 && a < 5 }", "c") == "(Int) -> Bool")
        t.check(sig("fn f() -> Float { let x = 1\n let x = 2.5\n x }", "f") == "() -> Float")
        clean("fn f() -> Float { let x = 1\n let x = 2.5\n x }")
    }
    t.test("checker.mismatch") {
        fails("fn f() -> Int { 1.5 }", "expected Int, found Float")
        fails("fn f(x: Int) -> Float { x * 2.0 }", "expected Int, found Float")
        fails("fn f() { let x: Int = true }", "expected Int, found Bool")
        fails("fn f() -> Int { if true { 1 } else { 2.0 } }", "type mismatch")
        fails("fn f() { 1 + true }", "type mismatch")
        fails("fn f() { !1 }", "expected Bool, found Int")
        fails("fn f() { if 1 { } }", "expected Bool, found Int")
        fails("fn f(x: Int) -> Int { if x > 0 { 1 } }", "type mismatch")
        fails("fn f() { let a = [1, 2.0] }", "type mismatch")
        fails("fn f() -> Int { return 1.5 }", "type mismatch")
        t.check(msgs("fn f() -> Int { 1.5 }").first == "type mismatch: expected Int, found Float")
    }
    t.test("checker.names") {
        fails("fn f() { y }", "unknown name 'y'")
        fails("fn f() { g() }", "unknown name 'g'")
        fails("fn f(x: Foo) {}", "unknown type 'Foo'")
        fails("fn f() { let x = Foo(a: 1) }", "unknown name 'Foo'")
    }
    t.test("checker.mutability") {
        fails("fn f() { let x = 1\n x = 2 }", "declared with let")
        clean("fn f() { var x = 1\n x = 2\n x += 1 }")
        fails("let g = 1\nfn f() { g = 2 }", "declared with let")
        clean("var g = 1\nfn f() { g += 1 }")
        fails("struct S { let a: Int }\nfn f(s: S) { s.a = 1 }", "field 'a'")
        clean("struct S { var a: Int }\nfn f(s: S) { s.a = 1 }")
        fails("fn f(x: Int) { x = 1 }", "declared with let")
        fails("fn f() { for i in 0..3 { i = 1 } }", "declared with let")
        clean("fn f(a: [Int]) { a[0] = 1 }")
        fails("fn f() { f() = 1 }", "can't be assigned")
    }
    t.test("checker.calls") {
        fails("fn f(a: Int) {}\nfn g() { f() }", "expected 1 argument, found 0")
        fails("fn f(a: Int) {}\nfn g() { f(1, 2) }", "expected 1 argument, found 2")
        fails("fn f(a: Int) {}\nfn g() { f(a: 1) }", "labels")
        fails("fn f(a: Int) {}\nfn g() { f(1.5) }", "expected Int, found Float")
        fails("fn f() { let x = 1\n x(2) }", "not a function")
        clean("fn f(a: Int, b: Float) -> Float { b }\nfn g() { f(1, 2.0) }")
    }
    t.test("checker.generics") {
        let id = "fn id<T>(x: T) -> T { x }\n"
        clean(id + "fn f() { id(1)\n id(2.0)\n id(\"s\") }")
        t.check(sig(id + "fn f() { id(1)\n id(2.0)\n id(\"s\") }", "f") == "() -> String")
        fails(id + "fn f() -> Int { id(true) }", "expected Int, found Bool")
        let pair = "fn pair<A, B>(a: A, b: B) -> (A, B) { (a, b) }\n"
        t.check(sig(pair + "fn f() { pair(1, \"x\") }", "f") == "() -> (Int, String)")
        fails("fn bad<T>(x: T) -> Int { x }", "expected Int, found T")
        fails("fn add<T>(a: T, b: T) -> T { a + b }", "'+' doesn't work on T")
        fails("fn two<T>(a: T, b: T) {}\nfn f() { two(1, 2.0) }", "type mismatch")
        let box = "struct Box<T> { var v: T }\n"
        t.check(sig(box + "fn f() { let b = Box(v: 1)\n b.v }", "f") == "() -> Int")
        fails(box + "fn f(b: Box) {}", "takes 1 type argument")
        fails("fn f(x: Int<Int>) {}", "doesn't take type arguments")
        clean(box + "fn get<T>(b: Box<T>) -> T { b.v }\nfn f() -> Float { get(Box(v: 2.0)) }")
        fails("fn z<T>() -> Int { 1 }\nfn f() { z() }", "cannot infer")
    }
    t.test("checker.structs") {
        let v = "struct V { var x: Float; var y: Float }\n"
        clean(v + "fn f() -> V { V(x: 1.0, y: 2.0) }")
        fails(v + "fn f() { V(x: 1.0) }", "missing field 'y'")
        fails(v + "fn f() { V(x: 1.0, y: 2.0, z: 3.0) }", "no field 'z'")
        fails(v + "fn f() { V(1.0, 2.0) }", "must be labeled")
        fails(v + "fn f() { V(x: 1, y: 2.0) }", "expected Float, found Int")
        fails(v + "fn f() { V(x: 1.0, x: 2.0, y: 1.0) }", "given twice")
        fails(v + "fn f(a: V) { a.z }", "no field 'z'")
        fails(v + "fn f() { let a = V }", "is a struct")
        clean("fn f() -> Float { let v = Vec2(x: 1.0, y: 2.0)\n v.x + v.y }")
        clean("fn f() -> Float { let c = Vec4(r: 1.0, g: 0.0, b: 0.0, a: 1.0)\n c.a }")
        fails("struct S { let a: Int; let a: Int }", "duplicate field")
        fails("struct S { let a: Foo }", "unknown type")
    }
    t.test("checker.enums") {
        let opt = "enum Opt<T> { Some(T); None }\n"
        clean(opt + "fn f() -> Opt<Int> { Opt.Some(1) }")
        clean(opt + "fn f() -> Opt<Int> { Some(1) }")
        clean(opt + "fn f() -> Opt<Int> { None }")
        fails(opt + "fn f() -> Opt<Int> { Some(1.5) }", "expected Opt<Int>, found Opt<Float>")
        fails(opt + "fn f() -> Opt<Int> { Some() }", "expected 1 argument")
        fails(opt + "fn f() { None }", "cannot infer")
        fails(opt + "fn f() { None() }", "no values")
        fails(opt + "fn f() { Opt.Nope }", "no case 'Nope'")
        fails(opt + "fn f(o: Opt<Int>) { o.x }", "is an enum")
        clean(opt + "fn wrap<T>(x: T) -> Opt<T> { Some(x) }\nfn g() -> Opt<Float> { wrap(1.0) }")
        clean(opt + "fn f() { let g = Some\n g(1) }")
        fails("enum E { A; A }", "duplicate case")
        fails("enum A { X }\nenum B { X }\nfn f() { X }", "more than one enum")
        clean("enum A { X }\nenum B { X }\nfn f() { A.X\n B.X }")
    }
    let shape = "enum Shape { Circle(Float); Rect(Float, Float); Empty }\n"
    t.test("checker.match.basic") {
        clean(shape + "fn area(s: Shape) -> Float { match s { Circle(r) => r * r, Rect(w, h) => w * h, Empty => 0.0 } }")
        clean(shape + "fn f(s: Shape) -> Int { match s { Circle(_) => 1, _ => 2 } }")
        fails(shape + "fn f(s: Shape) -> Float { match s { Circle(r) => r, Empty => 0.0 } }", "doesn't cover")
        fails(shape + "fn f(s: Shape) -> Float { match s { Circle(r) => 1, Empty => 2.0, _ => 3.0 } }", "type mismatch")
        fails(shape + "fn f(s: Shape) -> Int { match s { Foo => 1, _ => 2 } }", "'Foo' is not a case of Shape")
        fails(shape + "fn f(s: Shape) -> Int { match s { Circle(a, b) => 1, _ => 2 } }", "has 1 value")
        fails(shape + "fn f(s: Shape) -> Int { match s { 1 => 1, _ => 2 } }", "expected Shape, found Int")
        clean(shape + "fn f(s: Shape) -> Int { match s { Shape.Circle(_) | Shape.Empty => 1, Rect(_, _) => 2 } }")
        fails(shape + "fn f(s: Shape) -> Int { match s { Circle(r) | Empty => 1, _ => 2 } }", "same names")
        fails(shape + "fn f(s: Shape) -> Int { match s { Rect(a, a) => 1, _ => 2 } }", "bound more than once")
        clean(shape + "fn f(s: Shape) -> Float { match s { Circle(r) | Rect(r, _) => r, Empty => 0.0 } }")
        clean(shape + "fn f(s: Shape) -> Float { match s { Circle(r) if r > 1.0 => r, other => 0.0 } }")
    }
    t.test("checker.match.exhaustive") {
        let opt = "enum Opt<T> { Some(T); None }\n"
        clean(opt + "fn f(o: Opt<Opt<Int>>) -> Int { match o { Some(Some(x)) => x, Some(None) => 0, None => 1 } }")
        fails(opt + "fn f(o: Opt<Opt<Int>>) -> Int { match o { Some(Some(x)) => x, None => 1 } }", "doesn't cover")
        clean("fn f(b: Bool) -> Int { match b { true => 1, false => 0 } }")
        fails("fn f(b: Bool) -> Int { match b { true => 1 } }", "doesn't cover")
        fails("fn f(n: Int) -> Int { match n { 0 => 1, 1 => 2 } }", "doesn't cover")
        clean("fn f(n: Int) -> Int { match n { 0 => 1, k => k } }")
        clean("fn f(n: Int) -> Int { match n { 0 => 1, _ => 2 } }")
        fails("fn f(s: String) -> Int { match s { \"a\" => 1 } }", "doesn't cover")
        clean("fn f(p: (Bool, Bool)) -> Int { match p { (true, true) => 1, (true, false) => 2, (false, _) => 3 } }")
        fails("fn f(p: (Bool, Bool)) -> Int { match p { (true, true) => 1, (false, _) => 3 } }", "doesn't cover")
        fails("fn f(n: Int) -> Int { match n { x if x > 0 => 1 } }", "doesn't cover")
        t.check(msgs("fn f(n: Int) -> Int { match n { x if x > 0 => 1 } }").count == 1)
        let v = "struct V { var x: Float; var y: Float }\n"
        clean(v + "fn f(a: V) -> Float { match a { V(x: p, y: q) => p + q } }")
        fails(v + "fn f(a: V) -> Float { match a { V(x: 0.0, y: q) => q } }", "doesn't cover")
        clean(v + "fn f(a: V) -> Float { match a { V(x: 0.0, y: q) => q, V(x: p, y: _) => p } }")
        fails(v + "fn f(a: V) -> Float { match a { V(x: p) => p, V(z: p) => p } }", "no field 'z'")
        fails(v + "fn f(a: V) -> Float { match a { V(1.0) => 1.0, _ => 0.0 } }", "need field labels")
        clean("fn f(u: Unit) -> Int { match u { () => 1 } }")
        // Recursive types: the coverage check must terminate.
        let list = "enum L { Cons(Int, L); Nil }\n"
        clean(list + "fn f(l: L) -> Int { match l { Cons(h, t) => h, Nil => 0 } }")
        fails(list + "fn f(l: L) -> Int { match l { Cons(h, t) => h } }", "doesn't cover")
        fails(list + "fn f(l: L) -> Int { match l { Cons(h, Cons(a, b)) => h, Nil => 0 } }", "doesn't cover")
        clean(list + "fn f(l: L) -> Int { match l { Cons(h, Cons(a, b)) => h, Cons(h, Nil) => 1, Nil => 0 } }")
        clean("struct N { var next: N2 }\nenum N2 { Some(N); No }\nfn f(n: N) -> Int { match n { N(next: _) => 1 } }")
    }
    t.test("checker.closures") {
        t.check(sig("fn f() { let g = { x in x + 1 }\n g(2) }", "f") == "() -> Int")
        clean("fn f() { let g = { (x: Int) -> Int in x }\n g(1) }")
        clean("fn apply(f: (Int) -> Int, x: Int) -> Int { f(x) }\nfn g() -> Int { apply({ x in x * 2 }, 3) }")
        clean("fn f() { var c = 0\n let inc = { () in c += 1 }\n inc() }")
        fails("fn f() { let g = { x in x } }", "cannot infer")
        fails("fn f() { let g = { (x: Int) -> Float in x } }", "type mismatch")
        let mapFn = "fn map<T, U>(a: [T], f: (T) -> U) -> [U] { var out: [U] = []\n for i in 0..len(a) { push(out, f(a[i])) }\n out }\n"
        clean(mapFn + "fn g() -> [Int] { map([1, 2, 3], { x in x * 2 }) }")
        clean(mapFn + "fn g() -> [String] { map([1, 2], { x in toString(x) }) }")
        fails(mapFn + "fn g() -> [Int] { map([1, 2, 3], { x in 1.5 }) }", "type mismatch")
        clean("fn mk() -> (Int) -> Int { { x in x + 1 } }")
        clean("fn twice(f: (Int) -> Int) -> (Int) -> Int { { x in f(f(x)) } }")
    }
    t.test("checker.control") {
        fails("fn f() { break }", "inside a loop")
        clean("fn f() { while true { break } }")
        clean("fn f() { while true { continue } }")
        fails("fn f() { let g = { x in break } }", "inside a loop")
        clean("fn f() -> Int { return 1 }")
        clean("fn f(x: Int) -> Int { if x > 0 { return 1 } else { return 2 } }")
        clean("fn f(x: Int) -> Int { if x > 0 { return 1 }\n 2 }")
        fails("let g = return 1", "inside a function")
        clean("fn f() { for i in 0..10 { print(i) } }")
        fails("fn f() { for i in 0..1.5 { } }", "expected Int, found Float")
        fails("fn f() { let r = 0..3 }", "only be used in a 'for' loop")
        clean("fn f() { return }")
        fails("fn f() -> Int { return }", "expected Int, found Unit")
    }
    t.test("checker.casts.ops") {
        clean("fn f(x: Int) -> Float { x as Float }")
        clean("fn f(x: Float) -> Int { x as Int }")
        fails("fn f(x: Int) { x as Bool }", "can only cast to Int or Float")
        fails("fn f() { true as Int }", "'as' doesn't work on Bool")
        clean("fn f() -> Bool { \"a\" == \"b\" }")
        fails("fn f() { \"a\" - \"b\" }", "'-' doesn't work on String")
        fails("fn f() { \"a\" < \"b\" }", "'<' doesn't work on String")
        fails("fn f() { true + false }", "'+' doesn't work on Bool")
        clean("fn f(a: Int) -> Int { (a << 2) | (a & 1) ^ 3 % 2 }")
        fails("fn f(a: Float) { a % 2.0 }", "expected Int, found Float")
        fails("fn f(a: [Int]) { a == a }", "'==' doesn't work on [Int]")
        clean("fn f(a: Int) -> Int { -a }")
        fails("fn f() { -true }", "'-' doesn't work on Bool")
    }
    t.test("checker.builtins") {
        clean("fn f(a: [Int]) -> Int { push(a, 1)\n pop(a) + len(a) }")
        clean("fn f(s: String) -> Int { len(s) }")
        fails("fn f() { len(5) }", "'len' doesn't work on Int")
        fails("fn f(a: [Int]) { print(a) }", "'print' doesn't work on [Int]")
        fails("fn f() { sqrt(1) }", "expected Float, found Int")
        fails("fn f() { min(1, 2.0) }", "type mismatch")
        clean("fn f() -> Float { min(1.0, 2.0) + abs(-3.0) + sqrt(4.0) + clamp(1.0, 0.0, 2.0) }")
        fails("fn f() { let x = len }", "can only be called")
        fails("fn len() {}", "built-in")
        fails("fn f(a: [Int]) { push(a, 1.5) }", "expected Int, found Float")
    }
    t.test("checker.globals") {
        clean("let k = 3\nvar n = k + 1\nfn f() -> Int { n }")
        clean("fn sq(x: Int) -> Int { x * x }\nlet k = sq(4)")
        fails("let k: Float = 1", "expected Float, found Int")
        fails("fn f() {}\nlet f = 1", "already declared")
        fails("let a = 1\nlet a = 2", "already declared")
        fails("let a = b", "unknown name 'b'")
    }
    t.test("checker.duplicates") {
        fails("fn a() {}\nfn a() {}", "already declared")
        fails("struct S {}\nstruct S {}", "type named 'S' already exists")
        fails("struct Int {}", "already exists")
        fails("fn f(a: Int, a: Int) {}", "duplicate parameter")
        fails("struct S {}\nenum S { A }", "already exists")
    }
    t.test("checker.recursion") {
        clean("fn fact(n: Int) -> Int { if n <= 1 { 1 } else { n * fact(n - 1) } }")
        clean("fn even(n: Int) -> Bool { if n == 0 { true } else { odd(n - 1) } }\nfn odd(n: Int) -> Bool { if n == 0 { false } else { even(n - 1) } }")
        t.check(sig("fn f(n: Int) { if n > 0 { f(n - 1) } }", "f") == "(Int) -> Unit")
        clean("fn a() -> Int { b() }\nfn b() -> Int { 1 }")
        t.check(sig("fn a() { b() }\nfn b() { 1 }", "a") == "() -> Int")
        clean("let k = twice(2)\nfn twice(x: Int) -> Int { x * 2 }")
    }
    t.test("checker.tuples.arrays") {
        clean("fn f(p: (Int, Float)) -> Float { match p { (a, b) => b } }")
        clean("fn f(p: (Int, Float)) -> Float { p.1 }")
        fails("fn f(p: (Int, Float)) -> Int { p.1 }", "expected Int, found Float")
        fails("fn f(p: (Int, Float)) { p.2 }", "no element")
        clean("fn f() -> [Int] { [] }")
        fails("fn f() { let a = [] }", "cannot infer")
        clean("fn f() { let a: [Int] = []\n a[0] }")
        fails("fn f(a: [Int]) { a[1.5] }", "expected Int, found Float")
        fails("fn f(a: Int) { a[0] }", "can't index")
        clean("fn f() -> (Int, [Float]) { (1, [2.0]) }")
        clean("fn f(a: [[Int]]) -> Int { a[0][1] }")
    }
    t.test("checker.annotations") {
        let src = "fn id<T>(x: T) -> T { x }\nfn f() { id(1) }"
        let prog = checkSource(src)
        t.check(prog.diagnostics.isEmpty)
        var found = false
        for item in prog.module.items {
            if case .fn(let d) = item, d.name == "f", let tail = d.body.tail, case .call(let callee, _) = tail.kind {
                found = true
                t.check(tail.ty.description == "Int", tail.ty.description)
                t.check(callee.typeArgs.map { $0.description } == ["Int"])
                if case .function(let n)? = callee.resolution { t.check(n == "id") } else { t.check(false, "resolution") }
            }
        }
        t.check(found)
        let p2 = checkSource("fn f() { let g = { x in x + 1.5 }\n g(2.0) }")
        t.check(p2.diagnostics.isEmpty)
        if case .fn(let d)? = p2.module.items.first, case .letStmt(_, _, _, let v, _, let box) = d.body.stmts[0] {
            t.check(v.ty.description == "(Float) -> Float", v.ty.description)
            t.check(box.info?.type.description == "(Float) -> Float")
            t.check(!v.ty.containsTypeVariable)
        } else { t.check(false, "shape") }
    }
    t.test("checker.messages.sorted") {
        let d = checkSource("fn a() { y }\nfn b() { z }\nlet q = w").diagnostics
        t.check(d.count == 3)
        t.check(zip(d, d.dropFirst()).allSatisfy { $0.range.start <= $1.range.start })
        let h = checkSource("fn f(n: Int) -> Int { match n { x if x > 0 => 1 } }").diagnostics
        t.check(h.first?.hint?.contains("guard") == true)
    }
    t.test("checker.full.program") {
        let src = """
        struct Vec { var x: Float; var y: Float }
        enum Shape { Circle(Float)  Rect(Float, Float)  Empty }
        enum Opt<T> { Some(T)  None }
        fn area(s: Shape) -> Float {
            match s {
                Circle(r) => 3.14159 * r * r,
                Rect(w, h) => w * h,
                Empty => 0.0,
            }
        }
        fn map<T, U>(a: [T], f: (T) -> U) -> [U] {
            var out: [U] = []
            for i in 0..len(a) { push(out, f(a[i])) }
            out
        }
        fn first<T>(a: [T]) -> Opt<T> { if len(a) == 0 { None } else { Some(a[0]) } }
        let scale = 2.0
        var counter = 0
        fn frame(t: Float) {
            counter += 1
            let v = Vec(x: t * scale, y: 1.0)
            if v.x > 10.0 { counter = 0 }
            let areas = map([Shape.Circle(1.0), Rect(2.0, 3.0)], { s in area(s) })
            match first(areas) { Some(a) => print(a), None => print("none") }
        }
        """
        let p = checkSource(src)
        t.check(p.diagnostics.isEmpty, p.diagnostics.map { $0.message }.joined(separator: "; "))
    }
    t.test("checker.fuzz.no_crash") {
        let pieces = ["fn", "let", "var", "struct", "enum", "match", "if", "else", "while", "for", "in", "return",
                      "{", "}", "(", ")", "[", "]", ",", ";", ":", ".", "..", "=>", "->", "=", "+", "-", "<", ">",
                      "x", "y", "f", "Foo", "Some", "None", "1", "2.5", "\"s\"", "true", "as", "_", "|", "\n", "Int", "T"]
        var seed: UInt64 = 987654321
        func next() -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33)
        }
        var errors = 0
        for _ in 0..<1500 {
            var s = ""
            for _ in 0..<(next() % 45) { s += pieces[next() % pieces.count] + " " }
            if CommandLine.arguments.contains("--trace") {
                FileHandle.standardError.write(Data(("SRC: " + s.replacingOccurrences(of: "\n", with: " NL ") + "\n").utf8))
            }
            errors += checkSource(s).diagnostics.count
        }
        t.check(errors >= 0)
        // Structured soup: valid-looking declarations with random bodies.
        let bodies = ["x", "x + 1", "f(x)", "match x { A => 1 }", "{ y in y }", "Foo(a: 1)", "[x, 1]", "x.a", "if x { 1 } else { 2 }",
                      "return x", "Some(x)", "None", "(x, x)", "x as Float", "for i in 0..x { }", "match x { Some(a) | None => a }"]
        for _ in 0..<600 {
            let b = bodies[next() % bodies.count], b2 = bodies[next() % bodies.count]
            let src = "enum E { A; B(Int) }\nstruct Foo { var a: Int }\nfn f(x: Int) { \(b) }\nfn g<T>(x: T) -> T { \(b2) }\nlet k = \(b)"
            if CommandLine.arguments.contains("--trace") {
                FileHandle.standardError.write(Data(("BODY: \(b) || \(b2)\n").utf8))
            }
            _ = checkSource(src)
        }
        t.check(true)
    }
}
