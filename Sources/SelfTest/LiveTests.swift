import Foundation

private func sv(_ fields: (String, StateValue)...) -> [StateField] { fields.map { StateField(name: $0.0, value: $0.1) } }

private func progOf(_ src: String) -> CheckedProgram { checkSource(src) }

private func session(_ src: String, _ t: TestRunner, line: Int = #line) -> LiveSession? {
    do { return try LiveSession(source: src) }
    catch { t.check(false, "could not start: \(error)", line: line); return nil }
}

func liveTests(_ t: TestRunner) {
    t.test("live.stateBinaryRoundTrip") {
        let big: StateValue = .structure(name: "P", fields: sv(
            ("a", .int(-5)), ("b", .float(2.5)), ("c", .bool(true)), ("d", .string("héllo \u{1F600}")),
            ("e", .array([.int(1), .int(2)])), ("f", .tuple([.unit, .string("")])),
            ("g", .enumCase(enumName: "M", caseName: "Run", payload: [.int(3), .float(-0.0)])),
            ("h", .opaque), ("nan", .float(.nan)), ("inf", .float(-.infinity))))
        var snap = StateSnapshot()
        snap.globals = [("x", big), ("y", .array([]))]
        let bytes = snap.encoded()
        let back = StateSnapshot.decode(bytes)
        t.check(back == snap, "round trip")
        t.check(back?["x"]?.containsOpaque == true && StateValue.int(1).containsOpaque == false)
        // every strictly shorter input is rejected, and so is trailing data
        var rejected = 0
        for n in 0..<bytes.count where StateSnapshot.decode(Array(bytes.prefix(n))) == nil { rejected += 1 }
        t.check(rejected == bytes.count, "truncated inputs rejected: \(rejected) of \(bytes.count)")
        t.check(StateSnapshot.decode(bytes + [0]) == nil)
        // damaged input never crashes
        var rng = TestRNG(77)
        for _ in 0..<500 {
            var b = bytes
            for _ in 0..<(1 + rng.below(4)) { b[rng.below(b.count)] = UInt8(rng.below(256)) }
            if rng.below(3) == 0 { b = Array(b.prefix(rng.below(b.count))) }
            _ = StateSnapshot.decode(b)
        }
        // hostile lengths: an array that claims a billion elements
        var w = StateWriter()
        w.u32(1); w.string("x"); w.u8(5); w.u32(1_000_000_000)
        t.check(StateSnapshot.decode(w.bytes) == nil)
        // deep nesting is refused instead of overflowing the stack
        var deep = StateWriter()
        deep.u32(1); deep.string("x")
        for _ in 0..<5000 { deep.u8(5); deep.u32(1) }
        deep.u8(0)
        t.check(StateSnapshot.decode(deep.bytes) == nil)
    }

    t.test("live.migrate") {
        let p = progOf("struct P { var x: Int; var z: Float }\nenum M { A; B(Int); C(Float, Bool) }\nenum N { Q(Int) }\nstruct W { var m: M; var items: [P] }\nfn frame(t: Float) { }\n")
        let mg = StateMigrator(prog: p)
        let P = Type.adt("P", []), M = Type.adt("M", [])
        // new field gets a zero, removed field disappears, same field is kept
        let old = StateValue.structure(name: "P", fields: sv(("x", .int(5)), ("y", .bool(true))))
        t.check(mg.migrate(old, to: P) == .structure(name: "P", fields: sv(("x", .int(5)), ("z", .float(0)))))
        // a retyped field falls back to zero, the others stay
        let retyped = StateValue.structure(name: "P", fields: sv(("x", .float(1.5)), ("z", .float(3))))
        t.check(mg.migrate(retyped, to: P) == .structure(name: "P", fields: sv(("x", .int(0)), ("z", .float(3)))))
        // a different type, or a different struct name, cannot be carried over
        t.check(mg.migrate(.int(1), to: .float) == nil && mg.migrate(.string("a"), to: .int) == nil)
        t.check(mg.migrate(old, to: .adt("W", [])) == nil)
        // enum: same case, same payload shape
        t.check(mg.migrate(.enumCase(enumName: "M", caseName: "B", payload: [.int(4)]), to: M) == .enumCase(enumName: "M", caseName: "B", payload: [.int(4)]))
        t.check(mg.migrate(.enumCase(enumName: "M", caseName: "B", payload: [.float(4)]), to: M) == nil)
        t.check(mg.migrate(.enumCase(enumName: "M", caseName: "Gone", payload: []), to: M) == nil)
        t.check(mg.migrate(.enumCase(enumName: "M", caseName: "C", payload: [.float(1), .bool(true)]), to: M) != nil)
        // containers migrate element by element, and fail as a whole if one element cannot move
        t.check(mg.migrate(.array([old, old]), to: .array(P)) == .array([mg.migrate(old, to: P)!, mg.migrate(old, to: P)!]))
        t.check(mg.migrate(.array([.int(1), .float(1)]), to: .array(.int)) == nil)
        t.check(mg.migrate(.tuple([.int(1)]), to: .tuple([.int, .int])) == nil)
        // zero values
        t.check(mg.zero(M) == .enumCase(enumName: "M", caseName: "A", payload: []))
        t.check(mg.zero(.adt("N", [])) == .enumCase(enumName: "N", caseName: "Q", payload: [.int(0)]))
        t.check(mg.zero(.fn([], .int)) == nil)
        t.check(mg.zero(.tuple([.int, .string, .array(.bool)])) == .tuple([.int(0), .string(""), .array([])]))
        // a struct with a field that has no zero (a closure) cannot get one
        let cp = progOf("struct H { var f: () -> Int }\nfn frame(t: Float) { }\n")
        t.check(StateMigrator(prog: cp).zero(.adt("H", [])) == nil)
    }

    t.test("live.framesAndState") {
        guard let s = session("var count = 0\nvar total = 0.0\nfn frame(t: Float) { count += 1\n total += t }\n", t) else { return }
        t.check(s.snapshot()["count"] == .int(0) && s.snapshot()["total"] == .float(0))
        for _ in 0..<3 { t.check(s.runFrame(t: 0.5) == nil) }
        t.check(s.snapshot()["count"] == .int(3) && s.snapshot()["total"] == .float(1.5), s.snapshot().globals.map { $0.value.text }.joined(separator: ","))
        t.check(s.frameCount == 3 && s.generation == 1)
        // print output is collected per call
        guard let p = session("var n = 0\nfn frame(t: Float) { n += 1\n print(n) }\n", t) else { return }
        p.runFrame(t: 0); p.runFrame(t: 0)
        t.check(p.takeOutput() == "1\n2\n" && p.takeOutput() == "")
    }

    let shapes = "struct P { var x: Int; var y: Float }\nenum Mode { Idle; Run(Int, String) }\n"
        + "var ps: [P] = [P(x: 1, y: 2.0)]\nvar mode = Idle\nvar name = \"hi\"\nvar pair = (1, \"a\")\nvar flags = [true, false]\nvar words = [\"a\", \"bb\"]\nvar nested = [[1], [2, 3]]\n"
    let shapesFrame = "fn frame(t: Float) {\n push(ps, P(x: len(ps) + 1, y: t))\n mode = Run(len(ps), name)\n name = name + \"!\"\n push(flags, len(ps) > 2)\n push(words, name)\n push(nested[0], len(ps))\n}\n"

    t.test("live.snapshotOfEveryShape") {
        guard let s = session(shapes + shapesFrame, t) else { return }
        s.runFrame(t: 1.0); s.runFrame(t: 2.0)
        let snap = s.snapshot()
        func p(_ x: Int64, _ y: Double) -> StateValue { .structure(name: "P", fields: sv(("x", .int(x)), ("y", .float(y)))) }
        t.check(snap["ps"] == .array([p(1, 2.0), p(2, 1.0), p(3, 2.0)]), snap["ps"]?.text ?? "nil")
        t.check(snap["mode"] == .enumCase(enumName: "Mode", caseName: "Run", payload: [.int(3), .string("hi!")]), snap["mode"]?.text ?? "nil")
        t.check(snap["name"] == .string("hi!!"))
        t.check(snap["pair"] == .tuple([.int(1), .string("a")]))
        t.check(snap["flags"] == .array([.bool(true), .bool(false), .bool(false), .bool(true)]), snap["flags"]?.text ?? "nil")
        t.check(snap["words"] == .array([.string("a"), .string("bb"), .string("hi!"), .string("hi!!")]), snap["words"]?.text ?? "nil")
        t.check(snap["nested"] == .array([.array([.int(1), .int(2), .int(3)]), .array([.int(2), .int(3)])]), snap["nested"]?.text ?? "nil")
        // a restart from the saved bytes continues exactly where it stopped
        guard let bytes = Optional(snap.encoded()), let saved = StateSnapshot.decode(bytes) else { t.check(false); return }
        guard let r = try? LiveSession(source: shapes + shapesFrame, restore: saved) else { t.check(false, "restore failed"); return }
        t.check(r.snapshot() == snap, "restored state differs")
        s.runFrame(t: 3.0); r.runFrame(t: 3.0)
        t.check(r.snapshot() == s.snapshot(), "restarted program diverged")
    }

    t.test("live.swapKeepsState") {
        guard let s = session("var count = 0\nfn frame(t: Float) { count += 1 }\n", t) else { return }
        for _ in 0..<5 { s.runFrame(t: 0) }
        let r = s.swap(to: "var count = 0\nfn frame(t: Float) { count += 10 }\n")
        t.check(r.applied && r.kept == ["count"] && r.reinitialised.isEmpty && r.dropped.isEmpty, "\(r)")
        t.check(s.generation == 2 && s.snapshot()["count"] == .int(5))
        s.runFrame(t: 0)
        t.check(s.snapshot()["count"] == .int(15), "new code runs on the old state")
    }

    t.test("live.swapChangesShapes") {
        guard let s = session("struct P { var x: Int }\nvar p = P(x: 7)\nvar gone = 1\nvar v = 3\nfn frame(t: Float) { p.x += 1 }\n", t) else { return }
        s.runFrame(t: 0)
        let r = s.swap(to: "struct P { var x: Int; var y: Float }\nvar p = P(x: 0, y: 9.0)\nvar extra = 5\nvar v = \"three\"\nfn frame(t: Float) { p.x += 1\n p.y += 0.5 }\n")
        t.check(r.applied, "\(r.errors)")
        t.check(r.kept == ["p"] && Set(r.reinitialised) == ["extra", "v"] && r.dropped == ["gone"], "\(r)")
        let snap = s.snapshot()
        t.check(snap["p"] == .structure(name: "P", fields: sv(("x", .int(8)), ("y", .float(0)))), snap["p"]?.text ?? "nil")
        t.check(snap["extra"] == .int(5) && snap["v"] == .string("three") && snap["gone"] == nil)
        s.runFrame(t: 0)
        t.check(s.snapshot()["p"] == .structure(name: "P", fields: sv(("x", .int(9)), ("y", .float(0.5)))))
    }

    t.test("live.swapEnums") {
        guard let s = session("enum M { A; B(Int) }\nvar m = B(4)\nfn frame(t: Float) { }\n", t) else { return }
        let r1 = s.swap(to: "enum M { A; B(Int); C }\nvar m = C\nfn frame(t: Float) { }\n")
        t.check(r1.applied && r1.kept == ["m"] && s.snapshot()["m"] == .enumCase(enumName: "M", caseName: "B", payload: [.int(4)]), "\(r1)")
        // the case the value used is gone: the global starts again from its initialiser
        let r2 = s.swap(to: "enum M { A; C }\nvar m = C\nfn frame(t: Float) { }\n")
        t.check(r2.applied && r2.reinitialised == ["m"] && s.snapshot()["m"] == .enumCase(enumName: "M", caseName: "C", payload: []), "\(r2)")
    }

    t.test("live.badSwapKeepsOldCode") {
        guard let s = session("var count = 0\nfn frame(t: Float) { count += 1 }\n", t) else { return }
        s.runFrame(t: 0)
        // a type error, a missing frame, a wrong frame signature, a trapping initialiser
        let bad = ["var count = 0\nfn frame(t: Float) { count += \"x\" }\n",
                   "var count = 0\nfn other(t: Float) { }\n",
                   "var count = 0\nfn frame(t: Int) { }\n",
                   "var a = [1]\nvar b = a[5]\nvar count = 0\nfn frame(t: Float) { }\n",
                   "fn frame(t: Float) {\n"]
        for src in bad {
            let r = s.swap(to: src)
            t.check(!r.applied && !r.errors.isEmpty, "should be rejected: \(src)")
        }
        t.check(s.generation == 1)
        s.runFrame(t: 0)
        t.check(s.snapshot()["count"] == .int(2), "the old code and state are untouched")
        t.check(s.swap(to: "var count = 0\nfn frame(t: Float) { }\n").applied, "a good swap still works after rejected ones")
    }

    t.test("live.trapInFrame") {
        guard let s = session("var n = 0\nvar d = 0\nfn frame(t: Float) { n += 1\n let z = 10 / d\n n += z }\n", t) else { return }
        t.check(s.runFrame(t: 0) == .divideByZero)
        // the program stays usable: state keeps what was written before the trap, and the next frame runs
        t.check(s.snapshot()["n"] == .int(1) && s.snapshot()["d"] == .int(0))
        t.check(s.runFrame(t: 0) == .divideByZero && s.snapshot()["n"] == .int(2))
        let r = s.swap(to: "var n = 0\nvar d = 1\nfn frame(t: Float) { n += 100 }\n")
        t.check(r.applied && s.runFrame(t: 0) == nil && s.snapshot()["n"] == .int(102))
    }

    t.test("live.largeStateSurvivesSwap") {
        // enough data that building the new heap runs the collector while objects are half built
        let src = "struct P { var x: Int; var s: String }\nvar big: [P] = []\nvar names: [String] = []\nfn frame(t: Float) {\n for i in 0..1000 { push(big, P(x: len(big), s: \"item\")) }\n push(names, \"n\")\n}\n"
        guard let s = session(src, t) else { return }
        for _ in 0..<120 { s.runFrame(t: 0) }
        let before = s.snapshot()
        guard case .array(let items)? = before["big"] else { t.check(false); return }
        t.check(items.count == 120_000)
        let r = s.swap(to: src + "var more = 1\n")
        t.check(r.applied && r.kept == ["big", "names"], "\(r.errors)")
        t.check(s.snapshot()["big"] == before["big"] && s.snapshot()["names"] == before["names"], "state changed in the swap")
        t.check(s.backend.heap.stats.minorCollections > 0, "the collector should have run while writing")
        s.runFrame(t: 0)
        if case .array(let after)? = s.snapshot()["big"] { t.check(after.count == 121_000) } else { t.check(false) }
    }

    t.test("live.manySwaps") {
        guard let s = session("var n = 0\nvar log: [Int] = []\nfn frame(t: Float) { n += 1\n push(log, n) }\n", t) else { return }
        for i in 0..<30 {
            s.runFrame(t: 0)
            let r = s.swap(to: "var n = 0\nvar log: [Int] = []\nfn frame(t: Float) { n += 1\n push(log, n + \(i % 2)) }\n")
            t.check(r.applied, "swap \(i): \(r.errors)")
        }
        t.check(s.generation == 31 && s.snapshot()["n"] == .int(30))
        if case .array(let l)? = s.snapshot()["log"] { t.check(l.count == 30) } else { t.check(false) }
    }
}
