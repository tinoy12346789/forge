import Foundation

/// Builds a document from text with one `|` marking the caret.
private func setup(_ marked: String) -> (Document, CompletionEngine) {
    let parts = marked.components(separatedBy: "|")
    let d = Document(parts.joined())
    d.setCaret(parts[0].utf8.count)
    return (d, CompletionEngine(d))
}

private func labels(_ r: CompletionResult?) -> [String] { r?.items.map { $0.label } ?? [] }
private func find(_ r: CompletionResult?, _ label: String) -> CompletionItem? { r?.items.first { $0.label == label } }

private let shapes = """
struct Point { let x: Int; var y: Float }
struct Box<T> { let value: T }
struct Line { let a: Point; let b: Point }
enum Shape { Circle(Float); Rect(Float, Float); Empty }
let origin = Point(x: 0, y: 0.0)
fn area(s: Shape) -> Float { 0.0 }

"""

func completionTests(_ t: TestRunner) {
    t.test("complete.locals") {
        let (_, e) = setup("""
        fn main() {
            let count = 1
            let total = 2.5
            co|
        }
        """)
        let r = e.complete()
        t.check(r != nil && r!.prefix == "co" && !r!.isMember)
        t.check(find(r, "count")?.detail == "Int" && find(r, "count")?.kind == .variable, "\(labels(r))")
        t.check(find(r, "total") == nil, "total doesn't match the prefix")
        t.check(find(r, "cos")?.kind == .builtin && find(r, "continue")?.kind == .keyword)
        t.check(labels(r).first == "count", "locals come before built-ins: \(labels(r))")
        let (_, e2) = setup("fn main() {\n    let count = 1\n    let total = 2.5\n    |\n}")
        let all = e2.complete()
        t.check(find(all, "total")?.detail == "Float" && find(all, "count") != nil && find(all, "main")?.kind == .function)
    }
    t.test("complete.scopes") {
        let (_, a) = setup("fn f(alpha: Int, beta: Float) -> Int {\n    let gamma = 1\n    al|\n}")
        t.check(find(a.complete(), "alpha")?.kind == .parameter)
        // declared after the caret
        let (_, b) = setup("fn f() {\n    la|\n    let later = 1\n}")
        t.check(find(b.complete(), "later") == nil)
        // not visible in its own initialiser
        let (_, c) = setup("fn f() {\n    let own = ow|\n}")
        t.check(find(c.complete(), "own") == nil, "\(labels(c.complete()))")
        // inner block names end with the block
        let (_, d) = setup("fn f() {\n    if true { let inner = 1 }\n    inn|\n}")
        t.check(find(d.complete(), "inner") == nil)
        let (_, e) = setup("fn f() {\n    if true {\n        let inner = 1\n        inn|\n    }\n}")
        t.check(find(e.complete(), "inner") != nil)
        // loop variable
        let (_, g) = setup("fn f() {\n    for idx in 0..10 {\n        id|\n    }\n}")
        t.check(find(g.complete(), "idx")?.detail == "Int", "\(labels(g.complete()))")
        let (_, g2) = setup("fn f() {\n    for idx in 0..10 { }\n    id|\n}")
        t.check(find(g2.complete(), "idx") == nil)
        // closure parameter
        let (_, h) = setup("fn f() {\n    let g = { (val: Int) -> Int in va| }\n}")
        t.check(find(h.complete(), "val")?.kind == .parameter, "\(labels(h.complete()))")
        // match binding
        let (_, m) = setup(shapes + "fn f(s: Shape) -> Float {\n    match s {\n        Circle(radius) => rad|\n        _ => 0.0\n    }\n}")
        t.check(find(m.complete(), "radius")?.detail == "Float", "\(labels(m.complete()))")
        // shadowing keeps one entry, the innermost
        let (_, s) = setup("fn f() {\n    let v = 1\n    let v = 2.5\n    v|\n}")
        let sr = s.complete()
        t.check(labels(sr).filter { $0 == "v" }.count == 1 && find(sr, "v")?.detail == "Float")
    }
    t.test("complete.members") {
        let (_, a) = setup(shapes + "fn f(p: Point) {\n    p.|\n}")
        let r = a.complete()
        t.check(r?.isMember == true && labels(r) == ["x", "y"], "\(labels(r))")
        t.check(find(r, "x")?.detail == "Int" && find(r, "y")?.detail == "Float")
        let (_, b) = setup(shapes + "fn f(p: Point) {\n    p.y|\n}")
        t.check(labels(b.complete()) == ["y"])
        let (_, c) = setup(shapes + "fn f(l: Line) {\n    l.a.|\n}")
        t.check(labels(c.complete()) == ["x", "y"], "\(labels(c.complete()))")
        let (_, d) = setup(shapes + "fn f() {\n    let b = Box(value: 3)\n    b.|\n}")
        t.check(find(d.complete(), "value")?.detail == "Int", "\(labels(d.complete()))")
        let (_, g) = setup(shapes + "fn f() {\n    let pair = (1, 2.5)\n    pair.|\n}")
        t.check(labels(g.complete()) == ["0", "1"] && find(g.complete(), "1")?.detail == "Float")
        let (_, h) = setup(shapes + "fn f() {\n    origin.|\n}")
        t.check(labels(h.complete()) == ["x", "y"])
        let (_, v) = setup("fn f(v: Vec3) {\n    v.|\n}")
        t.check(labels(v.complete()) == ["x", "y", "z"], "\(labels(v.complete()))")
        // a call result, and the caret in the middle of a field name
        let (_, i) = setup(shapes + "fn mk() -> Point { Point(x: 1, y: 2.0) }\nfn f() {\n    mk().|\n}")
        t.check(labels(i.complete()) == ["x", "y"], "\(labels(i.complete()))")
        let (_, j) = setup(shapes + "fn f(p: Point) {\n    p.x|y\n}")
        let jr = j.complete()
        t.check(jr != nil && jr!.replace.count == 2 && labels(jr) == ["x"], "\(labels(jr))")
        // fields are not offered on a plain Int
        let (_, k) = setup(shapes + "fn f(n: Int) {\n    n.|\n}")
        t.check(k.complete() == nil)
    }
    t.test("complete.enums") {
        let (_, a) = setup(shapes + "fn f() {\n    Shape.|\n}")
        let r = a.complete()
        t.check(labels(r) == ["Circle", "Rect", "Empty"], "\(labels(r))")
        t.check(find(r, "Rect")?.detail == "Shape(Float, Float)" && find(r, "Empty")?.detail == "Shape")
        let (_, b) = setup(shapes + "fn f() {\n    Shape.Ci|\n}")
        t.check(labels(b.complete()) == ["Circle"])
        let (_, c) = setup(shapes + "fn f() {\n    Rec|\n}")
        t.check(find(c.complete(), "Rect")?.kind == .enumCase, "bare case names too: \(labels(c.complete()))")
    }
    t.test("complete.contexts") {
        t.check(setup("fn f() {\n    let s = \"ab|c\"\n}").1.complete() == nil, "inside a string")
        t.check(setup("fn f() {\n    // comme|nt\n}").1.complete() == nil, "inside a comment")
        t.check(setup("fn f() {\n    /* a\n b| */\n}").1.complete() == nil, "inside a block comment")
        t.check(setup("fn f() {\n    let n = 12|\n}").1.complete() == nil, "inside a number")
        t.check(setup("fn f() {\n    let n = 1.|\n}").1.complete() == nil)
        t.check(setup("fn f() {\n    for i in 0..|\n}").1.complete() == nil, "after a range operator")
        t.check(setup("fn f() {\n    let na|\n}").1.complete() == nil, "naming a variable")
        t.check(setup("fn na|() {}").1.complete() == nil, "naming a function")
        t.check(setup("struct Po| { }").1.complete() == nil)
        // types
        let (_, a) = setup(shapes + "fn f() {\n    let x: |\n}")
        let ar = a.complete()
        t.check(find(ar, "Int")?.kind == .type && find(ar, "Point") != nil && find(ar, "Shape") != nil && find(ar, "area") == nil, "\(labels(ar))")
        let (_, b) = setup(shapes + "fn g(a: Po|) {}")
        t.check(labels(b.complete()) == ["Point"], "\(labels(b.complete()))")
        let (_, c) = setup(shapes + "fn g() -> Sh| {}")
        t.check(labels(c.complete()) == ["Shape"])
        let (_, d) = setup(shapes + "fn g(n: Int) {\n    let f = n as Fl|\n}")
        t.check(labels(d.complete()) == ["Float"], "\(labels(d.complete()))")
        let (_, e) = setup("struct S {\n    let v: |\n}")
        t.check(find(e.complete(), "Int") != nil)
        let (_, g) = setup("fn id<T>(x: T) -> T {\n    let y: |\n    x\n}")
        t.check(find(g.complete(), "T")?.detail == "type parameter", "\(labels(g.complete()))")
        // a label inside a call is a value position, not a type
        let (_, h) = setup(shapes + "fn f() {\n    let p = Point(x: |)\n}")
        t.check(find(h.complete(), "Int") == nil, "\(labels(h.complete()))")
        // `else` after a closing brace, `as` after an expression
        let (_, i) = setup("fn f(x: Int) {\n    if x > 0 { }\n    el|\n}")
        t.check(find(i.complete(), "else") != nil)
        let (_, j) = setup("fn f(x: Int) {\n    let y = x |\n}")
        t.check(find(j.complete(), "as") != nil, "\(labels(j.complete()))")
        let (_, k) = setup("fn f(x: Int) {\n    let y = x + |\n}")
        t.check(find(k.complete(), "as") == nil && find(k.complete(), "x") != nil)
    }
    t.test("complete.ranking") {
        t.check(CompletionEngine.matchTier("getCount", "get") == 4)
        t.check(CompletionEngine.matchTier("getCount", "GET") == 3)
        t.check(CompletionEngine.matchTier("getCount", "gc") == 2)
        t.check(CompletionEngine.matchTier("get_count", "gc") == 2)
        t.check(CompletionEngine.matchTier("getCount", "gnt") == 1)
        t.check(CompletionEngine.matchTier("getCount", "xyz") == nil)
        t.check(CompletionEngine.matchTier("anything", "") == 0)
        let (_, e) = setup("fn f() {\n    let getCount = 1\n    let gcd = 2\n    let big = 3\n    gc|\n}")
        let r = e.complete()
        t.check(labels(r).first == "gcd" && labels(r).contains("getCount"), "\(labels(r))")
        t.check(find(r, "big") == nil)
        let (_, f) = setup("fn f() {\n    let abcd = 1\n    let ab = 2\n    let abc = 3\n    ab|\n}")
        t.check(Array(labels(f.complete()).prefix(3)) == ["ab", "abc", "abcd"], "shorter first: \(labels(f.complete()))")
    }
    t.test("complete.apply") {
        let (d, e) = setup("fn add(a: Int, b: Int) -> Int { a + b }\nfn zero() -> Int { 0 }\nfn f() {\n    ad|\n}")
        var r = e.complete()!
        e.apply(find(r, "add")!, to: r)
        t.check(d.text.hasSuffix("    add()\n}") && render(d) == "add(|)", render(d))
        d.undoStep()
        t.check(d.text.hasSuffix("    ad\n}"))
        // already followed by a parenthesis: only the name
        let (d2, e2) = setup("fn add(a: Int) -> Int { a }\nfn f() {\n    ad|(1)\n}")
        r = e2.complete()!
        e2.apply(find(r, "add")!, to: r)
        t.check(d2.text.hasSuffix("    add(1)\n}"), d2.text)
        // the whole word is replaced when the caret is in the middle
        let (d4, e4) = setup("fn f() {\n    let value = 1\n    va|lu\n}")
        r = e4.complete()!
        e4.apply(find(r, "value")!, to: r)
        t.check(d4.text.hasSuffix("    value\n}"), d4.text)
        // functions without parameters get plain parentheses with the caret after them
        let (d5, e5) = setup("fn zero() -> Int { 0 }\nfn f() {\n    ze|\n}")
        r = e5.complete()!
        e5.apply(find(r, "zero")!, to: r)
        t.check(d5.text.hasSuffix("    zero()\n}"))
        // a field completes without parentheses
        let (d6, e6) = setup(shapes + "fn f(p: Point) {\n    p.|\n}")
        r = e6.complete()!
        e6.apply(find(r, "y")!, to: r)
        t.check(d6.text.hasSuffix("    p.y\n}"))
    }
    t.test("complete.unfinishedCode") {
        // the parser can't place the caret in a function; names from the file are offered instead
        let (_, a) = setup("fn main() {\n    let counter = 1\n    foo(cou|\n")
        let r = a.complete()
        t.check(r != nil && find(r, "counter") != nil, "\(labels(r))")
        let (_, b) = setup("fn f() {\n    let alpha = 1\n    let beta = (alp|\n}")
        t.check(find(b.complete(), "alpha") != nil)
    }
    t.test("complete.stubBodies") {
        func stub(_ s: String, _ caret: Int, _ th: Int = 0) -> (String, Int) {
            let r = CompletionEngine.stubBodies(Array(s.utf8), keepAt: caret, threshold: th)
            return (String(decoding: r.bytes, as: UTF8.self), r.shift)
        }
        let two = "fn a() -> Int { 1 + 2 }\nfn b() -> Int { 3 + 4 }\nlet g = 1\n"
        // caret in the second function: the first body is cut, shift counts the removed bytes
        let inB = two.utf8.count - 15
        let (s1, sh1) = stub(two, inB)
        t.check(s1 == "fn a() -> Int {}\nfn b() -> Int { 3 + 4 }\nlet g = 1\n" && sh1 == 7, s1)
        // caret in the first: only the second is cut, nothing shifts
        let (s2, sh2) = stub(two, 18)
        t.check(s2 == "fn a() -> Int { 1 + 2 }\nfn b() -> Int {}\nlet g = 1\n" && sh2 == 0, s2)
        // braces inside strings and comments don't count, comments can nest
        let tricky = "fn a() -> Int {\n  let s = \"}\\\"}\" // }\n  /* } /* } */ } */\n  1\n}\nstruct S { let v: Int }\nfn b() { }\n"
        let (s3, _) = stub(tricky, tricky.utf8.count)
        t.check(s3 == "fn a() -> Int {}\nstruct S { let v: Int }\nfn b() {}\n", s3)
        // short bodies stay when under the threshold; structs and closures are never cut
        let (s4, _) = stub(two, 0, 100)
        t.check(s4 == two)
        let g = "let h = { (x: Int) -> Int in x + 1 }\nfn a() -> Int { 1 }\n"
        t.check(stub(g, g.utf8.count).0 == "let h = { (x: Int) -> Int in x + 1 }\nfn a() -> Int {}\n")
        // an unfinished function is kept whole
        let open = "fn a() -> Int { 1 }\nfn b() -> Int {\n    let q = 2\n"
        t.check(stub(open, 5).0 == "fn a() -> Int {}\nfn b() -> Int {\n    let q = 2\n")
        // a missing brace in one function must not stop later ones from being cut
        let broken = "fn a() -> Int {\n  1\n\nfn b() -> Int { 3 + 4 }\nfn c() -> Int { 5 }\n"
        t.check(stub(broken, broken.utf8.count).0 == "fn a() -> Int {\n  1\n\nfn b() -> Int {}\nfn c() -> Int {}\n", stub(broken, broken.utf8.count).0)
        // results do not depend on the cut: compare at every position of a multi-function file
        let src = shapes + """
        fn first(p: Point, n: Int) -> Int {
            let local = n + 1
            let other = p.x
            return local + other
        }
        fn second(s: Shape) -> Float {
            let big = 2.5
            match s {
                Circle(radius) => radius * big
                Rect(w, h) => w * h
                Empty => 0.0
            }
        }
        fn third(l: Line) -> Float {
            let w = l.a.y
            let pair = (1, 2.0)
            return w + pair.1
        }

        """
        let doc = Document(src)
        let e = CompletionEngine(doc)
        let saved = CompletionEngine.stubThreshold
        var compared = 0, differences = 0
        var at = 0
        while at <= doc.length {
            CompletionEngine.stubThreshold = Int.max
            let a = e.complete(at: at)
            CompletionEngine.stubThreshold = 0
            let b = e.complete(at: at)
            let la = a?.items.filter { $0.kind != .word }.map { $0.label + ":" + $0.detail } ?? [], lb = b?.items.filter { $0.kind != .word }.map { $0.label + ":" + $0.detail } ?? []
            compared += 1
            if la != lb { differences += 1; if differences < 4 { t.check(false, "at \(at) [\(String(decoding: doc.buffer.bytes(in: max(0, at - 12)..<at), as: UTF8.self).replacingOccurrences(of: "\n", with: "~"))]: only unstubbed \(Set(la).subtracting(lb)), only stubbed \(Set(lb).subtracting(la))") } }
            at += 3
        }
        CompletionEngine.stubThreshold = saved
        t.check(differences == 0 && compared > 50, "\(differences) of \(compared) differ")
    }
    t.test("analyzer.generatedProgramIsClean") {
        let doc = Document(generateBigProgram(lines: 600))
        let a = Analyzer(doc)
        a.refresh()
        t.check(a.diagnostics.isEmpty && doc.buffer.lineCount > 500, "\(a.diagnostics.prefix(3).map { $0.message }), \(doc.buffer.lineCount) lines")
    }
    t.test("complete.bigFile") {
        let doc = Document(generateBigProgram(lines: 1500))
        let text = doc.text
        let r = text.range(of: "    // adjust 40\n")!
        let at = text.utf8.distance(from: text.startIndex, to: r.upperBound)
        doc.setCaret(at)
        doc.insertText("    ")
        let e = CompletionEngine(doc)
        let res = e.complete()
        t.check(res != nil, "no result")
        t.check(find(res, "a")?.kind == .parameter && find(res, "a")?.detail == "Int", "\(labels(res).prefix(20))")
        t.check(find(res, "t")?.kind == .variable && find(res, "s")?.detail == "Int")
        // with so many names the list is cut at 100, so look names up by typing them
        func lookup(_ word: String) -> CompletionItem? {
            doc.insertText(word)
            defer { for _ in 0..<word.utf8.count { doc.deleteBackward() } }
            return find(e.complete(), word)
        }
        t.check(lookup("f39")?.kind == .function && lookup("f39")?.detail == "(a: Int, b: Int) -> Int")
        t.check(lookup("g12")?.kind == .global && lookup("g12")?.detail == "String" && lookup("Pt")?.kind == .type)
        t.check(labels(res).filter { $0 == "t" }.count == 1, "locals of other functions must not appear twice")
        // the same list with nothing cut
        let saved = CompletionEngine.stubThreshold
        CompletionEngine.stubThreshold = Int.max
        let full = e.complete()
        CompletionEngine.stubThreshold = saved
        t.check(labels(full) == labels(res), "cutting changes the result")
        // a member completion on a value declared far away
        doc.insertText("let pt = Pt(x: 1, y: 2.0)\n    pt.")
        let m = e.complete()
        t.check(labels(m) == ["x", "y"], "\(labels(m))")
    }
    t.test("parser.brokenMatchArmsTerminate") {
        // regression: a stray `)` in a pattern used to make the parser loop forever
        for src in ["fn f(s: Shape) { match s { Rect(w,__c h) => 1 } }",
                    "fn f(s: Shape) { match s { Rect(w h) => 1\n Empty => 2 } }",
                    "fn f() { match x { ) => 1 } }", "fn f() { match x { ] ] ) } }", "fn f() { match x { (a b) => 1, c => 2 } }"] {
            let p = checkSource(src)
            t.check(!p.diagnostics.isEmpty, src)
        }
        let pieces = ["match ", "x ", "{ ", "} ", "(", ")", "[", "]", ",", "=> ", "1 ", "a ", "Rect", "if ", "| ", "_ ", "\n", "fn f() ", "Shape.", "..", "-"]
        for seed in 1...400 {
            var rng = TestRNG(UInt64(seed) &+ 5500)
            let body = (0..<30).map { _ in pieces[rng.below(pieces.count)] }.joined()
            _ = checkSource("enum Shape { Rect(Int, Int); Empty }\nfn g(x: Shape) { match x { " + body)
            _ = checkSource("enum Shape { Rect(Int, Int); Empty }\nfn g(x: Shape) { " + body + " }")
        }
        t.check(true)
    }
    t.test("complete.randomRobustness") {
        let pieces = ["fn ", "f", "(", ")", "{", "}", "let ", "x", " = ", "1", ".", "\"", "//", "/*", "\n", "Point", "match ", "=>", "Shape", ",", ":", "->", "as ", "for i in 0..3 "]
        for seed in 1...60 {
            var rng = TestRNG(UInt64(seed) &+ 7000)
            let body = (0..<50).map { _ in pieces[rng.below(pieces.count)] }.joined()
            let d = Document(shapes + body)
            let e = CompletionEngine(d)
            for _ in 0..<6 {
                let at = d.snap(rng.below(d.length + 1))
                guard let r = e.complete(at: at) else { continue }
                var ok = r.replace.lowerBound <= at && at <= r.replace.upperBound && r.replace.upperBound <= d.length
                ok = ok && Set(r.items.map { $0.label }).count == r.items.count && !r.items.isEmpty
                ok = ok && r.items.allSatisfy { !$0.label.isEmpty && CompletionEngine.matchTier($0.label, r.prefix) != nil }
                t.check(ok, "seed \(seed) at \(at): bad result")
            }
        }
    }
}

private func render(_ d: Document) -> String {
    let s = d.selections[0].head
    let b = Array(d.text.utf8)
    let lineStart = (b[..<s].lastIndex(of: 10).map { $0 + 1 }) ?? 0
    return String(decoding: b[lineStart..<s], as: UTF8.self).trimmingCharacters(in: .whitespaces) + "|" + String(decoding: b[s...].prefix { $0 != 10 }, as: UTF8.self)
}

func analyzerTests(_ t: TestRunner) {
    t.test("analyzer.diagnostics") {
        let d = Document("fn main() {\n    let x: Int = \"no\"\n    let y = 1\n}\n")
        let a = Analyzer(d)
        t.check(a.isStale && a.diagnostics.isEmpty)
        t.check(a.refresh() && !a.isStale && a.runs == 1)
        t.check(!a.refresh() && a.runs == 1, "no change, no second run")
        t.check(a.diagnostics.count == 1 && a.program != nil, "\(a.diagnostics)")
        let diag = a.diagnostics[0]
        t.check(d.buffer.string(in: diag.range) == "\"no\"", d.buffer.string(in: diag.range))
        let sq = a.squiggles(forLine: 1)
        t.check(sq.count == 1 && sq[0].start == 17 && sq[0].end == 21 && a.squiggles(forLine: 0).isEmpty && a.squiggles(forLine: 2).isEmpty, "\(sq)")
        t.check(a.diagnostic(at: diag.range.lowerBound + 1) == diag && a.diagnostic(at: 0) == nil)
        // a clean program has none
        let ok = Analyzer(Document("fn main() { let a = 1\n print(a) }"))
        ok.refresh()
        t.check(ok.diagnostics.isEmpty, "\(ok.diagnostics)")
    }
    t.test("analyzer.followsEdits") {
        let d = Document("let a = 1\nfn main() {\n    let x: Int = \"no\"\n}\n")
        let a = Analyzer(d)
        a.refresh()
        let before = a.diagnostics[0]
        // typing above shifts the squiggle without a new analysis
        d.setCaret(0)
        d.insertText("// header\n")
        t.check(a.isStale && a.runs == 1)
        let moved = a.diagnostics[0]
        t.check(moved.range.lowerBound == before.range.lowerBound + 10 && d.buffer.string(in: moved.range) == "\"no\"")
        // typing inside the offending text widens it
        d.setCaret(moved.range.lowerBound + 1)
        d.insertText("xx")
        t.check(d.buffer.string(in: a.diagnostics[0].range) == "\"xxno\"", d.buffer.string(in: a.diagnostics[0].range))
        // deleting it entirely removes the diagnostic
        d.setSelections([Selection(a.diagnostics[0].range)])
        d.deleteBackward()
        t.check(a.diagnostics.isEmpty)
        // undo brings the text back; a refresh finds the error again
        d.undoStep()
        a.refresh()
        t.check(a.diagnostics.count == 1 && a.runs == 2)
    }
    t.test("analyzer.syntaxAndNavigation") {
        let d = Document("fn main() {\n    let = 5\n    let y = \n}\nfn g() { 1 +  }\n")
        let a = Analyzer(d)
        a.refresh()
        t.check(a.diagnostics.count >= 2, "\(a.diagnostics.map { $0.message })")
        for x in a.diagnostics { t.check(x.range.count >= 1 && x.range.upperBound <= d.length) }
        let first = a.diagnostics[0]
        let next = a.nextDiagnostic(after: first.range.lowerBound)
        t.check(next != nil && next!.range.lowerBound > first.range.lowerBound)
        let wrap = a.nextDiagnostic(after: d.length)
        t.check(wrap == first)
        // an error at the very end of the file is still visible
        let e = Document("fn main() {")
        let ea = Analyzer(e)
        ea.refresh()
        t.check(!ea.diagnostics.isEmpty && ea.diagnostics.allSatisfy { $0.range.upperBound <= e.length && $0.range.count >= 1 }, "\(ea.diagnostics)")
        // multi-line diagnostics are clipped per line
        let m = Document("/* open\nstill\nx")
        let ma = Analyzer(m)
        ma.refresh()
        t.check(!ma.squiggles(forLine: 0).isEmpty && !ma.squiggles(forLine: 2).isEmpty, "\(ma.diagnostics)")
    }
    t.test("analyzer.randomRemap") {
        // after any edits the stored ranges must stay inside the text
        let pieces = ["x", "\n", "let ", "\"", "(", " 1 ", "fn f() {", "}", "é"]
        for seed in 1...40 {
            var rng = TestRNG(UInt64(seed) &+ 3100)
            let d = Document("fn main() {\n    let a: Int = \"s\"\n    let b = unknown\n    print(1 + true)\n}\n")
            let a = Analyzer(d)
            a.refresh()
            for _ in 0..<40 {
                switch rng.below(4) {
                case 0, 1: d.setCaret(d.snap(rng.below(d.length + 1))); d.insertText(pieces[rng.below(pieces.count)])
                case 2: d.setCaret(d.snap(rng.below(d.length + 1))); d.deleteBackward()
                default: if rng.below(3) == 0 { a.refresh() } else { d.undoStep() }
                }
                var prev = -1
                for x in a.diagnostics {
                    t.check(x.range.lowerBound >= 0 && x.range.upperBound <= d.length && x.range.count >= 1, "seed \(seed): range \(x.range) of \(d.length)")
                    t.check(x.range.lowerBound >= prev, "seed \(seed): diagnostics out of order")
                    prev = x.range.lowerBound
                }
            }
        }
    }
}
