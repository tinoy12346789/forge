import Foundation

private func mod(_ s: String) -> Module { parseSource(SourceFile(s)) }

private func ex(_ s: String) -> String {
    let m = mod("let x = \(s)")
    if case .global(let g)? = m.items.first, m.diagnostics.isEmpty { return ASTPrinter.expr(g.value) }
    return "ERR(\(m.diagnostics.count))"
}

private func body(_ s: String) -> String {
    let m = mod("fn f() { \(s) }")
    if case .fn(let f)? = m.items.first, m.diagnostics.isEmpty { return ASTPrinter.block(f.body) }
    return "ERR(\(m.diagnostics.count))"
}

private func item(_ s: String) -> String {
    let m = mod(s)
    if m.diagnostics.isEmpty, let i = m.items.first { return ASTPrinter.item(i) }
    return "ERR(\(m.diagnostics.count))"
}

func parserTests(_ t: TestRunner) {
    t.test("parser.precedence") {
        t.check(ex("1 + 2 * 3") == "(+ 1 (* 2 3))", ex("1 + 2 * 3"))
        t.check(ex("(1 + 2) * 3") == "(* (+ 1 2) 3)")
        t.check(ex("a - b - c") == "(- (- a b) c)")
        t.check(ex("a || b && c") == "(|| a (&& b c))")
        t.check(ex("a + b < c") == "(< (+ a b) c)")
        t.check(ex("-a * b") == "(* (neg a) b)")
        t.check(ex("!a && b") == "(&& (not a) b)")
        t.check(ex("a | b ^ c & d") == "(| a (^ b (& c d)))")
        t.check(ex("a << 1 + 2") == "(<< a (+ 1 2))")
        t.check(ex("a == b && c != d") == "(&& (== a b) (!= c d))")
        t.check(ex("a % b / c") == "(/ (% a b) c)")
    }
    t.test("parser.postfix") {
        t.check(ex("f(1, 2)") == "(call f 1 2)")
        t.check(ex("f()") == "(call f)")
        t.check(ex("f(x: 1, y: 2)") == "(call f x:1 y:2)")
        t.check(ex("f(1,)") == "(call f 1)")
        t.check(ex("a[i][j]") == "(index (index a i) j)")
        t.check(ex("a.b.c") == "(. (. a b) c)")
        t.check(ex("a.b(1)") == "(call (. a b) 1)")
        t.check(ex("t.0") == "(. t 0)")
        t.check(ex("x as Float + 1") == "(+ (as x Float) 1)")
        t.check(ex("-x as Float") == "(neg (as x Float))")
        t.check(ex("f(1)(2)") == "(call (call f 1) 2)")
    }
    t.test("parser.range") {
        t.check(ex("0..10") == "(.. 0 10)")
        t.check(ex("1 + 2..3") == "(.. (+ 1 2) 3)")
    }
    t.test("parser.literals") {
        t.check(ex("42") == "42")
        t.check(ex("3.5") == "3.5")
        t.check(ex("true") == "true")
        t.check(ex("\"hi\"") == "\"hi\"")
        t.check(ex("()") == "(tuple )")
        t.check(ex("(1, 2)") == "(tuple 1 2)")
        t.check(ex("(1, 2, 3,)") == "(tuple 1 2 3)")
        t.check(ex("[1, 2, 3]") == "[1 2 3]")
        t.check(ex("[]") == "[]")
        t.check(ex("[1, 2,]") == "[1 2]")
    }
    t.test("parser.assignment") {
        t.check(body("x = 1") == "{=>(= x 1)}")
        t.check(body("x = y = 1") == "{=>(= x (= y 1))}")
        t.check(body("x += 1") == "{=>(+= x 1)}")
        t.check(body("a[i] -= 2") == "{=>(-= (index a i) 2)}")
        t.check(body("s.f = 1 + 2") == "{=>(= (. s f) (+ 1 2))}")
    }
    t.test("parser.statements") {
        t.check(body("let a = 1\nlet b = 2\na + b") == "{(let a 1) (let b 2) =>(+ a b)}")
        t.check(body("var a: Int = 1; a = 2;") == "{(var a:Int 1) (= a 2);}")
        t.check(body("") == "{}")
        t.check(body(";;") == "{}")
        t.check(body("f(1)\nf(2)") == "{(call f 1); =>(call f 2)}")
    }
    t.test("parser.newline.rules") {
        t.check(body("a\n-b") == "{a; =>(neg b)}")
        t.check(body("f\n(1)") == "{f; =>1}")
        t.check(body("a\n[1]") == "{a; =>[1]}")
        t.check(body("a +\nb") == "{=>(+ a b)}")
        t.check(body("a\n.b") == "{=>(. a b)}")
    }
    t.test("parser.control") {
        t.check(ex("if a { 1 } else { 2 }") == "(if a {=>1} {=>2})")
        t.check(ex("if a { 1 } else if b { 2 } else { 3 }") == "(if a {=>1} (if b {=>2} {=>3}))")
        t.check(body("if a { f() }") == "{=>(if a {=>(call f)})}")
        t.check(body("while a { x += 1 }") == "{=>(while a {=>(+= x 1)})}")
        t.check(body("for i in 0..n { f(i) }") == "{=>(for i 0 n {=>(call f i)})}")
        t.check(body("while a { break; continue }") == "{=>(while a {(break); =>(continue)})}")
        t.check(body("return 1") == "{=>(return 1)}")
        t.check(body("return\nx") == "{(return); =>x}")
        t.check(body("if a { return } else { 1 }") == "{=>(if a {=>(return)} {=>1})}")
        t.check(body("if a { 1 }\nif b { 2 }") == "{(if a {=>1}); =>(if b {=>2})}")
    }
    t.test("parser.closures") {
        t.check(ex("{ x in x + 1 }") == "(fn [x] {=>(+ x 1)})")
        t.check(ex("{ a, b in a }") == "(fn [a b] {=>a})")
        t.check(ex("{ (x: Int) -> Int in x }") == "(fn [x:Int]->Int {=>x})")
        t.check(ex("{ (x: Int, y: Float) in x }") == "(fn [x:Int y:Float] {=>x})")
        t.check(ex("{ () in 1 }") == "(fn [] {=>1})")
        t.check(ex("{ 1 }") == "{=>1}")
        t.check(ex("{ (1, 2) }") == "{=>(tuple 1 2)}")
        t.check(ex("{ x }") == "{=>x}")
        t.check(ex("map(a, { x in x })") == "(call map a (fn [x] {=>x}))")
        t.check(ex("{ x in let y = x\ny }") == "(fn [x] {(let y x) =>y})")
    }
    t.test("parser.match") {
        t.check(ex("match s { Circle(r) => r, Empty => 0 }") == "(match s [(Circle r) => r] [Empty => 0])")
        t.check(ex("match x {\n 1 => 10\n 2 => 20\n _ => 0\n}") == "(match x [1 => 10] [2 => 20] [_ => 0])")
        t.check(ex("match x { n if n > 0 => 1, _ => 0 }") == "(match x [n if (> n 0) => 1] [_ => 0])")
        t.check(ex("match x { A | B => 1, _ => 2 }") == "(match x [(or A B) => 1] [_ => 2])")
        t.check(ex("match x { -1 => 1, true => 2 }") == "(match x [-1 => 1] [true => 2])")
        t.check(ex("match p { (a, b) => a }") == "(match p [(tuple a b) => a])")
        t.check(ex("match p { (a) => a }") == "(match p [a => a])")
        t.check(ex("match p { Shape.Rect(w, h) => w }") == "(match p [(Shape.Rect w h) => w])")
        t.check(ex("match p { Shape.Empty => 1 }") == "(match p [(Shape.Empty) => 1])")
        t.check(ex("match p { Vec2(x: a, y: 0.0) => a }") == "(match p [(Vec2 x:a y:0.0) => a])")
        t.check(ex("match p { Some(Some(x)) => x, _ => 0 }") == "(match p [(Some (Some x)) => x] [_ => 0])")
        t.check(ex("match p { \"a\" => 1, _ => 2 }") == "(match p [\"a\" => 1] [_ => 2])")
        t.check(ex("match p { A => { 1 } B => 2 }") == "(match p [A => {=>1}] [B => 2])")
    }
    t.test("parser.types") {
        t.check(item("fn f(a: [Int], g: (Int, Int) -> Int) {}") == "(fn f [a:[Int] g:(Int,Int)->Int] {})")
        t.check(item("fn f(h: Pair<A, B>) -> (Int, Float) {}") == "(fn f [h:Pair<A,B>]->(Int,Float) {})")
        t.check(item("fn f(c: Option<Option<Int>>) {}") == "(fn f [c:Option<Option<Int>>] {})")
        t.check(item("fn f(c: [Option<Int>]) -> () {}") == "(fn f [c:[Option<Int>]]->() {})")
        t.check(item("fn f(g: (Int) -> (Int) -> Int) {}") == "(fn f [g:(Int)->(Int)->Int] {})")
        t.check(item("fn f(x: (Int)) {}") == "(fn f [x:Int] {})")
        t.check(item("fn f() -> [[Int]] {}") == "(fn f []->[[Int]] {})")
    }
    t.test("parser.items") {
        t.check(item("fn id<T>(x: T) -> T { x }") == "(fn id<T> [x:T]->T {=>x})")
        t.check(item("fn m<T, U>(a: [T], f: (T) -> U) -> [U] { a }") == "(fn m<T,U> [a:[T] f:(T)->U]->[U] {=>a})")
        t.check(item("struct V { var x: Float; var y: Float }") == "(struct V var x:Float var y:Float)")
        t.check(item("struct P<A, B> { let first: A\n let second: B }") == "(struct P<A,B> let first:A let second:B)")
        t.check(item("struct E {}") == "(struct E )")
        t.check(item("enum S { Circle(Float)\n Rect(Float, Float)\n Empty }") == "(enum S Circle(Float) Rect(Float,Float) Empty)")
        t.check(item("enum O<T> { Some(T); None }") == "(enum O<T> Some(T) None)")
        t.check(item("let scale = 2.0") == "(let scale 2.0)")
        t.check(item("var counter: Int = 0") == "(var counter:Int 0)")
        t.check(mod("fn a() {}\nfn b() {}\nstruct S {}\nlet g = 1").items.count == 4)
    }
    t.test("parser.ranges") {
        let src = "fn foo() { 1 }"
        let m = mod(src)
        if case .fn(let f)? = m.items.first {
            t.check(f.range == SourceRange(start: 0, end: src.utf8.count))
            t.check(f.nameRange == SourceRange(start: 3, end: 6))
        } else { t.check(false, "no fn") }
        let e = mod("let x = a + bc")
        if case .global(let g)? = e.items.first {
            t.check(g.value.range == SourceRange(start: 8, end: 14))
        } else { t.check(false, "no global") }
    }
    t.test("parser.full.program") {
        let src = """
        struct Vec2 { var x: Float; var y: Float }
        enum Shape { Circle(Float)  Rect(Float, Float)  Empty }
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
        let scale = 2.0
        var counter = 0
        fn frame(t: Float) {
            counter += 1
            let v = Vec2(x: t * scale, y: 1.0)
            if v.x > 10.0 { counter = 0 }
        }
        """
        let m = mod(src)
        t.check(m.diagnostics.isEmpty, m.diagnostics.map { $0.message }.joined(separator: "; "))
        t.check(m.items.count == 7)
    }
    t.test("parser.recovery.statement") {
        let a = mod("fn a() { let x = ; let y = 2 }\nfn b() {}")
        t.check(a.diagnostics.count == 1, "\(a.diagnostics.count)")
        t.check(a.items.count == 2)
        let b = mod("fn a() { 1 + }\nfn b() {}")
        t.check(b.diagnostics.count >= 1)
        t.check(b.items.count == 2)
        let c = mod("fn a() { f(1, ) ; g(] ; h() }\nfn b() {}")
        t.check(c.diagnostics.count >= 1)
        t.check(c.items.count == 2)
        let d = mod("fn a() { a b }\nfn b() {}")
        t.check(d.diagnostics.count >= 1)
        t.check(d.items.count == 2)
    }
    t.test("parser.recovery.partial.ast") {
        let m = mod("fn a() { let x = 1; let y = ; let z = 3 }")
        if case .fn(let f)? = m.items.first {
            t.check(f.body.stmts.count == 3)
            let printed = ASTPrinter.block(f.body)
            t.check(printed.contains("(let x 1)") && printed.contains("(let z 3)"), printed)
            t.check(printed.contains("<error>"))
        } else { t.check(false, "no fn") }
    }
    t.test("parser.recovery.items") {
        let a = mod("fn a() { let x = 1\nfn b() {}")
        t.check(a.diagnostics.count == 1)
        t.check(a.items.count == 2)
        let b = mod("garbage fn a() {}")
        t.check(b.diagnostics.count == 1)
        t.check(b.items.count == 1)
        let c = mod("} } fn a() {}")
        t.check(c.diagnostics.count >= 1)
        t.check(c.items.count == 1)
        let d = mod("fn (x) {}\nfn ok() {}")
        t.check(d.diagnostics.count >= 1)
        t.check(d.items.count >= 1)
        let e = mod("struct { }\nenum E { A }")
        t.check(e.diagnostics.count >= 1)
        t.check(e.items.count == 1)
    }
    t.test("parser.recovery.match") {
        let m = mod("fn f() { match x { 1 => , 2 => 3 } }\nfn g() {}")
        t.check(m.diagnostics.count >= 1)
        t.check(m.items.count == 2)
        let n = mod("fn f() { match x { 1 => 2 ")
        t.check(n.diagnostics.count >= 1)
    }
    t.test("parser.diagnostics.contents") {
        let m = mod("fn f() { let = 1 }")
        t.check(m.diagnostics.count == 1)
        t.check(m.diagnostics[0].message.contains("expected"), m.diagnostics[0].message)
        let l = mod("let x = \"abc")
        t.check(l.diagnostics.count >= 1)
        let f = mod("fn f() { for i in 5 { } }")
        t.check(f.diagnostics.count == 1)
        t.check(f.diagnostics[0].message.contains("range"))
    }
    t.test("parser.fuzz.terminates") {
        // Random token soup must never hang or crash; diagnostics are allowed.
        let pieces = ["fn", "let", "var", "struct", "enum", "match", "if", "else", "while", "for", "in", "return",
                      "{", "}", "(", ")", "[", "]", ",", ";", ":", ".", "..", "=>", "->", "=", "+", "-", "*", "<", ">",
                      "x", "y", "Foo", "1", "2.5", "\"s\"", "true", "as", "_", "|", "&&", "\n"]
        var seed: UInt64 = 12345
        func next() -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33)
        }
        var total = 0
        for _ in 0..<1500 {
            var s = ""
            for _ in 0..<(next() % 40) { s += pieces[next() % pieces.count] + " " }
            let m = mod(s)
            total += m.items.count
        }
        t.check(total >= 0)
    }
}
