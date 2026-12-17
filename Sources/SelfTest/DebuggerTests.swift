import Foundation

private func lines(_ ls: [String]) -> String { ls.joined(separator: "\n") + "\n" }

/// Which engine the tests in this file run the program on. `debuggerTestsOnBothEngines` runs the suite on each.
var debugTestEngine: DebugEngine = .evaluator

func debuggerTestsOnBothEngines(_ t: TestRunner) {
    debugTestEngine = .evaluator
    debuggerTests(t)
    debugTestEngine = .jit
    debuggerTests(t)
    debugTestEngine = .evaluator
}

/// Runs `main` under the debugger. Each pause consumes the next scripted command; after the script, it resumes.
private func debugRun(_ t: TestRunner, _ src: String, breakpoints: Set<Int> = [], script: [DebugCommand] = [],
                      entry: Bool = false, heap: Heap = Heap(), line: Int = #line) -> (DebugOutcome, [DebugPause])? {
    do {
        let d = try Debugger(source: src, heap: heap, stepBudget: 50_000_000, engine: debugTestEngine)
        if debugTestEngine == .jit, !d.usesJIT { t.check(false, "the program did not run as machine code", line: line) }
        d.breakpoints = breakpoints
        d.stopOnEntry = entry
        var pauses: [DebugPause] = []
        var next = 0
        d.onPause = { p in
            pauses.append(p)
            defer { next += 1 }
            return next < script.count ? script[next] : .resume
        }
        return (d.runProgram(), pauses)
    } catch {
        t.check(false, "could not start under the debugger: \(error)", line: line)
        return nil
    }
}

private func variable(_ p: DebugPause, _ name: String, frame: Int = 0) -> StateValue? {
    guard frame < p.frames.count else { return nil }
    return p.frames[frame].variables.first { $0.name == name }?.value
}

private func names(_ p: DebugPause, frame: Int = 0) -> [String] {
    p.frames[frame].variables.map { $0.name }.sorted()
}

private let stepSource = lines([
    "fn square(x: Int) -> Int {",          // 1
    "    let y = x * x",                   // 2
    "    y + 1",                           // 3
    "}",                                   // 4
    "fn main() -> Int {",                  // 5
    "    var total = 0",                   // 6
    "    for i in 0..3 {",                 // 7
    "        total += square(i)",          // 8
    "    }",                               // 9
    "    let done = total * 2",            // 10
    "    done",                            // 11
    "}",                                   // 12
])

func debuggerTests(_ t: TestRunner) {
    t.test("debug.runsWithoutStopping") {
        guard let (o, ps) = debugRun(t, stepSource) else { return }
        t.check(o.finished && o.value == "16" && ps.isEmpty && o.trap == nil, "\(o)")
    }

    t.test("debug.breakpointInALoop") {
        guard let (o, ps) = debugRun(t, stepSource, breakpoints: [8]) else { return }
        t.check(o.finished && o.value == "16")
        t.check(ps.count == 3 && ps.allSatisfy { $0.reason == .breakpoint && $0.line == 8 }, "pauses: \(ps.count)")
        if ps.count == 3 {
            t.check(variable(ps[0], "i") == .int(0) && variable(ps[0], "total") == .int(0))
            t.check(variable(ps[1], "i") == .int(1) && variable(ps[1], "total") == .int(1))
            t.check(variable(ps[2], "i") == .int(2) && variable(ps[2], "total") == .int(3))
            t.check(names(ps[0]) == ["i", "total"], "only what is in scope: \(names(ps[0]))")
        }
    }

    t.test("debug.callStackAndCallerVariables") {
        guard let (_, ps) = debugRun(t, stepSource, breakpoints: [2]) else { return }
        t.check(ps.count == 3)
        guard ps.count == 3 else { return }
        t.check(ps[1].frames.map { $0.function } == ["square", "main"], "\(ps[1].frames.map { $0.function })")
        t.check(ps[1].frames.map { $0.line } == [2, 8])
        t.check(variable(ps[1], "x") == .int(1))
        t.check(variable(ps[1], "total", frame: 1) == .int(1) && variable(ps[1], "i", frame: 1) == .int(1), "the caller's variables")
        t.check(variable(ps[1], "y") == nil, "y is declared on this very line, so it does not exist yet")
    }

    t.test("debug.stepIn.stepOver.stepOut") {
        guard let (o, ps) = debugRun(t, stepSource, breakpoints: [8], script: [.stepIn, .stepOver, .stepOut]) else { return }
        t.check(o.finished && o.value == "16")
        t.check(ps.count == 5, "pauses: \(ps.count)")
        guard ps.count == 5 else { return }
        t.check(ps[0].reason == .breakpoint && ps[0].line == 8)
        t.check(ps[1].reason == .step && ps[1].line == 2 && ps[1].frames[0].function == "square", "step in went into the call")
        t.check(ps[2].reason == .step && ps[2].line == 3 && variable(ps[2], "y") == .int(0), "step over moved to the next line")
        t.check(ps[3].reason == .step && ps[3].line == 8 && ps[3].frames[0].function == "main", "step out came back to the caller")
        t.check(variable(ps[3], "total") == .int(1) && variable(ps[3], "i") == .int(1), "with the call's result applied")
        t.check(ps[4].reason == .breakpoint && variable(ps[4], "i") == .int(2))
    }

    t.test("debug.stepOverSkipsCalls") {
        guard let (o, ps) = debugRun(t, stepSource, breakpoints: [10], script: [.stepOver, .stepOver]) else { return }
        t.check(o.finished && o.value == "16" && ps.count == 2, "pauses: \(ps.count)")
        guard ps.count == 2 else { return }
        t.check(ps[0].line == 10 && variable(ps[0], "total") == .int(8) && variable(ps[0], "done") == nil)
        t.check(ps[1].line == 11 && ps[1].reason == .step && variable(ps[1], "done") == .int(16))
        let (_, ps2) = debugRun(t, stepSource, breakpoints: [8], script: [.stepOver])!
        t.check(ps2.count >= 2 && ps2[1].line == 8 && ps2[1].frames.count == 1, "step over a call stays in the caller")
    }

    t.test("debug.stepIntoEveryLineOfAProgram") {
        var script: [DebugCommand] = []
        for _ in 0..<200 { script.append(.stepIn) }
        guard let (o, ps) = debugRun(t, stepSource, breakpoints: [6], script: script) else { return }
        t.check(o.finished && o.value == "16")
        let seq = ps.map { $0.line }
        t.check(seq == [6, 7, 8, 2, 3, 8, 2, 3, 8, 2, 3, 10, 11], "lines visited: \(seq)")
    }

    t.test("debug.stop") {
        guard let (o, ps) = debugRun(t, stepSource, breakpoints: [8], script: [.stop]) else { return }
        t.check(o.stopped && !o.finished && o.value == nil && o.trap == nil && ps.count == 1, "\(o)")
    }

    t.test("debug.stopOnEntry") {
        guard let (o, ps) = debugRun(t, stepSource, entry: true) else { return }
        t.check(o.finished && ps.count == 1 && ps[0].reason == .entry && ps[0].line == 6, "\(ps.map { $0.line })")
    }

    t.test("debug.scopeAndShadowing") {
        let src = lines([
            "fn main() -> Int {",       // 1
            "    let a = 1",            // 2
            "    let a = a + 10",       // 3
            "    if a > 5 {",           // 4
            "        let inner = a * 2",// 5
            "        inner",            // 6
            "    } else {",             // 7
            "        0",                // 8
            "    }",                    // 9
            "}",                        // 10
        ])
        guard let (o, ps) = debugRun(t, src, breakpoints: [2, 3, 5, 6]) else { return }
        t.check(o.value == "22" && ps.count == 4, "\(o.value ?? "-") \(ps.count)")
        guard ps.count == 4 else { return }
        t.check(names(ps[0]).isEmpty)
        t.check(names(ps[1]) == ["a"] && variable(ps[1], "a") == .int(1))
        t.check(names(ps[2]) == ["a"] && variable(ps[2], "a") == .int(11), "the later a hides the earlier one")
        t.check(names(ps[3]) == ["a", "inner"] && variable(ps[3], "inner") == .int(22))
    }

    t.test("debug.valuesOfEveryKind") {
        let src = lines([
            "struct P { var x: Int; var y: Float }",        // 1
            "enum Mode { Idle; Run(Int, String) }",         // 2
            "fn main() -> Int {",                           // 3
            "    let p = P(x: 3, y: 1.5)",                  // 4
            "    let m = Run(4, \"hi\")",                  // 5
            "    let t = (true, \"s\")",                    // 6
            "    let xs = [1, 2, 3]",                       // 7
            "    let n = len(xs)",                          // 8
            "    n",                                        // 9
            "}",                                            // 10
        ])
        guard let (o, ps) = debugRun(t, src, breakpoints: [9]) else { return }
        t.check(o.value == "3" && ps.count == 1, "\(o)")
        guard let p = ps.first else { return }
        t.check(variable(p, "p") == .structure(name: "P", fields: [StateField(name: "x", value: .int(3)), StateField(name: "y", value: .float(1.5))]))
        t.check(variable(p, "m") == .enumCase(enumName: "Mode", caseName: "Run", payload: [.int(4), .string("hi")]))
        t.check(variable(p, "t") == .tuple([.bool(true), .string("s")]))
        t.check(variable(p, "xs") == .array([.int(1), .int(2), .int(3)]))
        t.check(p.frames[0].variables.first { $0.name == "xs" }?.type == "[Int]", "type names are shown")
        t.check(p.frames[0].variables.first { $0.name == "p" }?.text == "P(x: 3, y: 1.5)", "\(p.frames[0].variables.first { $0.name == "p" }?.text ?? "")")
    }

    t.test("debug.longArraysAreCutShort") {
        let src = lines([
            "fn main() -> Int {",                       // 1
            "    var xs: [Int] = []",                   // 2
            "    for i in 0..500 { push(xs, i) }",      // 3
            "    len(xs)",                              // 4
            "}",
        ])
        guard let (o, ps) = debugRun(t, src, breakpoints: [4]) else { return }
        t.check(o.value == "500" && ps.count == 1)
        guard let v = ps.first?.frames[0].variables.first(where: { $0.name == "xs" }) else { return }
        if case .array(let a) = v.value { t.check(a.count == 100 && a[99] == .int(99)) } else { t.check(false, "not an array") }
        t.check(v.truncated)
    }

    t.test("debug.sharedVariablesAreReadThroughTheirBox") {
        let src = lines([
            "fn main() -> Int {",               // 1
            "    var n = 1",                    // 2
            "    let bump = { () in n += 10 }", // 3
            "    bump()",                       // 4
            "    bump()",                       // 5
            "    n",                            // 6
            "}",
        ])
        guard let (o, ps) = debugRun(t, src, breakpoints: [3, 5, 6]) else { return }
        t.check(o.value == "21", "\(o.value ?? "-")")
        t.check(ps.count == 5, "pauses \(ps.count): \(ps.map { "\($0.frames[0].function):\($0.line)" })")
        guard ps.count == 5 else { return }
        t.check(ps[0].frames[0].function == "main" && variable(ps[0], "n") == .int(1))
        t.check(ps[1].frames[0].function.hasPrefix("closure") && variable(ps[1], "n") == .int(1), "inside the closure")
        t.check(ps[2].line == 5 && variable(ps[2], "n") == .int(11), "after one call")
        t.check(ps[3].frames[0].function.hasPrefix("closure") && variable(ps[3], "n") == .int(11))
        t.check(ps[4].line == 6 && variable(ps[4], "n") == .int(21))
    }

    t.test("debug.globalsAreShown") {
        let src = lines([
            "var counter = 5",                  // 1
            "fn bump() { counter += 1 }",       // 2
            "fn main() -> Int {",               // 3
            "    bump()",                       // 4
            "    bump()",                       // 5
            "    counter",                      // 6
            "}",
        ])
        guard let (o, ps) = debugRun(t, src, breakpoints: [5, 6]) else { return }
        t.check(o.value == "7" && ps.count == 2, "\(o)")
        guard ps.count == 2 else { return }
        t.check(ps[0].globals.map { $0.name } == ["counter"] && ps[0].globals[0].value == .int(6))
        t.check(ps[1].globals[0].value == .int(7))
        t.check(ps[0].frames.map { $0.function } == ["main"], "the init wrapper is hidden: \(ps[0].frames.map { $0.function })")
    }

    t.test("debug.trapsAreReported") {
        guard let (o, ps) = debugRun(t, lines(["fn main() -> Int {", "    let a = [1, 2, 3]", "    a[5]", "}"]), breakpoints: [3]) else { return }
        t.check(o.trap == .indexOutOfRange && !o.finished && ps.count == 1 && variable(ps[0], "a") == .array([.int(1), .int(2), .int(3)]), "\(o)")
    }

    t.test("debug.liveFrames") {
        let src = lines([
            "var count = 0",                        // 1
            "var log: [Int] = []",                  // 2
            "fn frame(t: Float) -> Unit {",         // 3
            "    count += 1",                       // 4
            "    push(log, count * 10)",            // 5
            "}",
        ])
        do {
            let d = try Debugger(source: src, live: true, engine: debugTestEngine)
            d.breakpoints = [5]
            var seen: [(Int64?, Double?, Int)] = []
            d.onPause = { p in
                var c: Int64?, tv: Double?
                if case .int(let x)? = p.globals.first(where: { $0.name == "count" })?.value { c = x }
                if case .float(let x)? = p.frames[0].variables.first(where: { $0.name == "t" })?.value { tv = x }
                var logCount = 0
                if case .array(let a)? = p.globals.first(where: { $0.name == "log" })?.value { logCount = a.count }
                seen.append((c, tv, logCount))
                return .resume
            }
            let o = d.runFrames(3, dt: 0.5)
            t.check(o.finished && o.frames == 3 && o.trap == nil, "\(o)")
            t.check(seen.count == 3 && seen.map { $0.0 } == [1, 2, 3] && seen.map { $0.1 } == [0.0, 0.5, 1.0] && seen.map { $0.2 } == [0, 1, 2], "\(seen)")
        } catch { t.check(false, "live debug failed to start: \(error)") }
    }

    t.test("debug.pauseOnRequest") {
        let src = lines(["fn main() -> Int {", "    var i = 0", "    while true {", "        i += 1", "    }", "    0", "}"])
        do {
            let d = try Debugger(source: src, stepBudget: 200_000_000, engine: debugTestEngine)
            var reason: DebugStopReason?
            var seenI: Int64 = 0
            d.onPause = { p in
                reason = p.reason
                if case .int(let x)? = variable(p, "i") { seenI = x }
                return .stop
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { d.requestPause() }
            let o = d.runProgram()
            t.check(o.stopped && reason == .pauseRequest && seenI > 0, "\(o) \(String(describing: reason)) \(seenI)")
        } catch { t.check(false, "\(error)") }
    }

    t.test("debug.compileErrors") {
        do { _ = try Debugger(source: "fn main() -> Int { nope }\n"); t.check(false, "should not compile") }
        catch let e as LiveCompileError { t.check(!e.diagnostics.isEmpty) }
        catch { t.check(false, "\(error)") }
    }

    // A debug build must compute exactly what the normal one does, whether or not anything pauses.
    let corpus = [
        "fn main() -> Int { var c = 0\n let inc = { () in c += 1 }\n inc()\n inc()\n c }",
        "fn main() -> Int { var fs: [() -> Int] = []\n for i in 0..3 { push(fs, { () in i }) }\n fs[0]() + fs[1]() * 10 + fs[2]() * 100 }",
        "fn adder(n: Int) -> (Int) -> Int { { x in x + n } }\nfn main() -> Int { adder(5)(3) }",
        "enum List { Cons(Int, List); Nil }\nfn build(n: Int) -> List { var l = Nil\n for i in 0..n { l = Cons(i, l) }\n l }\nfn sum(l: List) -> Int { match l { Cons(h, t) => h + sum(t), Nil => 0 } }\nfn main() -> Int { sum(build(300)) }",
        "fn main() -> [String] { var a: [String] = []\n for i in 0..20 { push(a, \"k\" + toString(i * i)) }\n a }",
        "fn main() -> (Int, Int) { var n = 0\n let get = { () in n }\n let set = { (v: Int) in n = v }\n set(5)\n let a = get()\n n += 1\n (a, get()) }",
        "fn map<T, U>(a: [T], f: (T) -> U) -> [U] { var out: [U] = []\n for i in 0..len(a) { push(out, f(a[i])) }\n out }\nfn main() -> [Int] { map([1, 2, 3], { x in x * x }) }",
        "fn main() -> Int { var i = 0\n var s = 0\n while i < 50 { i += 1\n if i % 3 == 0 { continue }\n if i > 40 { break }\n s += i }\n s }",
        "fn main() -> Int { let a = [1, 2, 3]\n a[7] }",
        "fn main() -> Int { let z = 0\n 10 / z }",
        "var g = 3\nfn bump() { g += 2 }\nfn main() -> Int { bump()\n bump()\n g * 10 }",
        "fn main() -> Float { var x = 1.5\n for i in 0..4 { x = x * 2.0 + 1.0 }\n x }",
        "struct P { var x: Int; var y: Float }\nfn main() -> Float { var p = P(x: 1, y: 2.5)\n p.x += 4\n p.y * 2.0 }",
    ]
    t.test("debug.sameResultsAsNormalRun") {
        for src in corpus {
            let (prog, res) = interpretSource(src, stepBudget: 20_000_000)
            guard let res = res else { t.check(false, "compile error in: \(src)"); continue }
            let want = res.trap.map { "trap \($0)" } ?? (res.value ?? .unit).show(prog)
            for mode in 0..<3 {
                // 0: nothing pauses. 1: step into every statement. 2: step in with a collection at every allocation.
                let heap = Heap()
                if mode == 2 { heap.stress = .everyAllocation }
                if mode == 2 && src.contains("build(300)") { continue }
                guard let d = try? Debugger(source: src, heap: heap, stepBudget: 200_000_000, engine: debugTestEngine) else { t.check(false, "debug build failed for: \(src)"); continue }
                var pausesLeft = 5000
                d.stopOnEntry = mode > 0
                d.onPause = { _ in pausesLeft -= 1; return pausesLeft > 0 ? .stepIn : .resume }
                let o = d.runProgram()
                let got = o.trap.map { "trap \($0)" } ?? (o.value ?? "?")
                t.check(got == want && o.output == res.output, "mode \(mode): \(got) / \(o.output.debugDescription), normal: \(want) for: \(src)")
                if mode > 0 { t.check(o.pauses > 0, "mode \(mode) never paused for: \(src)") }
            }
        }
    }
}

// MARK: debugging in the worker process

private func hostExe() -> String { Bundle.main.executablePath ?? CommandLine.arguments[0] }
private func gone(_ pid: pid_t) -> Bool {
    for _ in 0..<100 { if kill(pid, 0) != 0 { return true }; Thread.sleep(forTimeInterval: 0.02) }
    return false
}
private func pauseOf(_ r: DebugReply) -> DebugPause? { if case .paused(let p) = r { return p }; return nil }
private func doneOf(_ r: DebugReply) -> DebugOutcomeWire? { if case .finished(let o) = r { return o }; return nil }

func debuggerHostTests(_ t: TestRunner) {
    t.test("debug.worker.messagesRoundTrip") {
        let v = DebugVariable(name: "xs", type: "[Int]", value: .array([.int(1), .opaque]), text: "[1, <closure>]", truncated: true)
        let p = DebugPause(reason: .breakpoint, line: 7,
                           frames: [DebugStackFrame(function: "main", line: 7, variables: [v])],
                           globals: [DebugVariable(name: "g", type: "Float", value: .float(2.5), text: "2.5", truncated: false)],
                           output: "hi\n")
        var o = DebugOutcomeWire(); o.finished = true; o.value = "16"; o.output = "x"; o.pauses = 3
        var o2 = DebugOutcomeWire(); o2.stopped = true; o2.trap = "timeout"
        let reqs: [WorkerRequest] = [
            .debugStart(source: "fn main() {}", live: true, frames: 5, dt: 0.25, breakpoints: [1, 9], stopOnEntry: true),
            .debugStart(source: "", live: false, frames: 0, dt: 0, breakpoints: [], stopOnEntry: false),
            .debugCommand(command: DebugCommand.stepOut.code, breakpoints: [3]),
        ]
        for r in reqs { t.check(WorkerRequest.decode(r.encoded()) == r, "\(r)") }
        for r in [WorkerResponse.debugPaused(p), .debugDone(o), .debugDone(o2)] { t.check(WorkerResponse.decode(r.encoded()) == r, "\(r)") }
        // Truncated or damaged bytes never decode.
        let b = WorkerResponse.debugPaused(p).encoded()
        for n in stride(from: 1, to: b.count, by: 3) { t.check(WorkerResponse.decode(Array(b.prefix(n))) == nil, "cut at \(n)") }
        t.check(WorkerResponse.decode(b + [0]) == nil)
        var bad = b; bad[1] = 99
        t.check(WorkerResponse.decode(bad) == nil, "unknown stop reason")
        for c: UInt8 in 0...4 { t.check(DebugCommand(code: c)?.code == c) }
        t.check(DebugCommand(code: 5) == nil)
    }

    t.test("debug.worker.steppingAcrossProcesses") {
        let h = DebugHost(executable: hostExe(), environment: ["FORGE_WORKER_TEST": "1"])
        defer { h.stop() }
        guard let p1 = pauseOf(h.start(source: stepSource, breakpoints: [8])), let pid = h.workerPid else { t.check(false, "no first pause"); return }
        t.check(p1.line == 8 && p1.reason == .breakpoint && variable(p1, "total") == .int(0))
        t.check(pid != getpid(), "runs in another process")
        guard let p2 = pauseOf(h.send(.stepIn, breakpoints: [8])) else { t.check(false, "no step"); return }
        t.check(p2.line == 2 && p2.frames.map { $0.function } == ["square", "main"] && p2.reason == .step)
        // Breakpoints can change while stopped: clear line 8 and set line 10.
        guard let p3 = pauseOf(h.send(.resume, breakpoints: [10])) else { t.check(false, "no pause at 10"); return }
        t.check(p3.line == 10 && variable(p3, "total") == .int(8), "line \(p3.line)")
        t.check(h.isPaused && h.isActive)
        guard let o = doneOf(h.send(.resume, breakpoints: [])) else { t.check(false, "did not finish"); return }
        t.check(o.finished && o.value == "16" && !o.stopped && o.trap == nil, "\(o)")
        t.check(!h.isActive && gone(pid), "the worker is gone when the program ends")
        if case .workerLost = h.send(.resume, breakpoints: []) {} else { t.check(false, "nothing is stopped any more") }
    }

    t.test("debug.worker.stopKillsTheWorker") {
        let h = DebugHost(executable: hostExe(), environment: ["FORGE_WORKER_TEST": "1"])
        guard pauseOf(h.start(source: stepSource, breakpoints: [8])) != nil, let pid = h.workerPid else { t.check(false, "no pause"); return }
        h.stop()
        t.check(gone(pid) && !h.isActive && !h.isPaused)
        guard pauseOf(h.start(source: stepSource, breakpoints: [8])) != nil, let pid2 = h.workerPid else { t.check(false, "no pause"); return }
        let o = doneOf(h.send(.stop, breakpoints: [8]))
        t.check(o?.stopped == true && o?.finished == false, "\(String(describing: o))")
        t.check(gone(pid2))
    }

    t.test("debug.worker.printedOutputComesAlong") {
        let src = lines(["fn main() -> Int {", "    print(\"one\")", "    print(\"two\")", "    7", "}"])
        let h = DebugHost(executable: hostExe(), environment: ["FORGE_WORKER_TEST": "1"])
        defer { h.stop() }
        guard let p = pauseOf(h.start(source: src, breakpoints: [3])) else { t.check(false, "no pause"); return }
        t.check(p.output == "one\n", "\(p.output.debugDescription)")
        let o = doneOf(h.send(.resume, breakpoints: []))
        t.check(o?.output == "one\ntwo\n" && o?.value == "7", "\(String(describing: o))")
    }

    t.test("debug.worker.liveFrames") {
        let src = lines(["var count = 0", "fn frame(t: Float) -> Unit {", "    count += 1", "    print(\"f\")", "}"])
        let h = DebugHost(executable: hostExe(), environment: ["FORGE_WORKER_TEST": "1"])
        defer { h.stop() }
        var counts: [StateValue] = []
        var r = h.start(source: src, live: true, frames: 3, dt: 0.5, breakpoints: [4])
        while let p = pauseOf(r) {
            if let g = p.globals.first(where: { $0.name == "count" }) { counts.append(g.value) }
            r = h.send(.resume, breakpoints: [4])
        }
        t.check(counts == [.int(1), .int(2), .int(3)], "\(counts)")
        t.check(doneOf(r)?.finished == true && doneOf(r)?.frames == 3, "\(r)")
    }

    t.test("debug.worker.compileErrorsComeBack") {
        let h = DebugHost(executable: hostExe(), environment: ["FORGE_WORKER_TEST": "1"])
        defer { h.stop() }
        if case .compileErrors(let w) = h.start(source: "fn main() -> Int { nope }\n") {
            t.check(!w.errors.isEmpty && w.errorRanges.count == w.errors.count)
        } else { t.check(false, "expected compile errors") }
        t.check(!h.isActive)
    }

    t.test("debug.worker.runawayProgramIsEnded") {
        let src = lines(["fn main() -> Int {", "    var i = 0", "    while true { i += 1 }", "    i", "}"])
        let h = DebugHost(executable: hostExe(), environment: ["FORGE_WORKER_TEST": "1"])
        h.runTimeout = 0.5
        let r = h.start(source: src)       // no breakpoint, so it never stops by itself
        if case .workerLost(let why) = r { t.check(why.contains("without stopping"), why) } else { t.check(false, "\(r)") }
        t.check(!h.isActive)
        // The same program does stop at a breakpoint, and ending the session from there works.
        guard pauseOf(h.start(source: src, breakpoints: [3])) != nil, let pid = h.workerPid else { t.check(false, "no pause"); return }
        h.stop()
        t.check(gone(pid))
    }

    t.test("debug.worker.deepValuesAreShownShallow") {
        let src = lines([
            "enum List { Cons(Int, List); Nil }",
            "fn main() -> Int {",
            "    var l = Nil",
            "    for i in 0..3000 { l = Cons(i, l) }",
            "    let n = 1",
            "    n",
            "}",
        ])
        let h = DebugHost(executable: hostExe(), environment: ["FORGE_WORKER_TEST": "1"])
        defer { h.stop() }
        guard let p = pauseOf(h.start(source: src, breakpoints: [6])) else { t.check(false, "the pause did not cross the pipe"); return }
        t.check(variable(p, "n") == .int(1) && variable(p, "l") != nil)
        guard let l = variable(p, "l") else { return }
        var depth = 0
        var cur = l
        while case .enumCase(_, _, let payload) = cur, payload.count == 2 { cur = payload[1]; depth += 1 }
        t.check(depth > 20 && depth < 100, "depth \(depth)")
        t.check(cur == .opaque, "cut off where it got too deep")
    }
}
