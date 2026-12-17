import Foundation

private func hostExe() -> String { Bundle.main.executablePath ?? CommandLine.arguments[0] }
private func gone(_ pid: pid_t) -> Bool {
    for _ in 0..<100 { if kill(pid, 0) != 0 { return true }; Thread.sleep(forTimeInterval: 0.02) }
    return false
}

func runHostTests(_ t: TestRunner) {
    t.test("run.messagesRoundTrip") {
        for r in [WorkerRequest.run(source: "fn main() {}"), .run(source: "")] { t.check(WorkerRequest.decode(r.encoded()) == r) }
        var o = DebugOutcomeWire(); o.finished = true; o.value = "3"; o.output = "x\n"; o.microseconds = 1234
        t.check(WorkerResponse.decode(WorkerResponse.debugDone(o).encoded()) == .debugDone(o))
        let b = WorkerRequest.run(source: "abc").encoded()
        t.check(WorkerRequest.decode(Array(b.dropLast())) == nil)
    }

    t.test("run.valueAndOutput") {
        let h = RunHost(executable: hostExe())
        let r = h.run(source: "fn fib(n: Int) -> Int { if n < 2 { n } else { fib(n - 1) + fib(n - 2) } }\nfn main() -> Int { print(\"hello\")\n print(fib(20))\n fib(25) }\n")
        guard case .finished(let o) = r else { t.check(false, "\(r)"); return }
        t.check(o.finished && o.trap == nil && o.value == "75025" && o.output == "hello\n6765\n", "\(o)")
        t.check(o.microseconds > 0)
        guard case .finished(let u) = h.run(source: "fn main() { print(1) }\n") else { t.check(false, "unit"); return }
        t.check(u.value == "()" && u.output == "1\n", "\(u)")
        guard case .finished(let f) = h.run(source: "fn main() -> Float { 1.5 * 2.0 }\n") else { t.check(false, "float"); return }
        t.check(f.value == "3.0" || f.value == "3", "\(String(describing: f.value))")
    }

    t.test("run.matchesTheInterpreter") {
        let programs = [
            "fn main() -> Int { var s = 0\n for i in 0..100 { s += i * i }\n s }\n",
            "struct P { var x: Int; var y: Int }\nfn main() -> Int { let ps = [P(x: 1, y: 2), P(x: 3, y: 4)]\n var t = 0\n for i in 0..2 { t += ps[i].x * ps[i].y }\n t }\n",
            "enum S { A; B(Int) }\nfn f(s: S) -> Int { match s { A => 1, B(n) => n * 2 } }\nfn main() -> Int { f(S.A) + f(S.B(20)) }\n",
        ]
        let h = RunHost(executable: hostExe())
        for src in programs {
            let (_, ref) = interpretSource(src)
            guard case .int(let want)? = ref?.value else { t.check(false, "the interpreter could not run: \(src)"); continue }
            let r = h.run(source: src)
            guard case .finished(let o) = r else { t.check(false, "\(r) for \(src)"); continue }
            t.check(o.trap == nil && o.value == "\(want)", "\(String(describing: o.value)) vs \(want)")
        }
    }

    t.test("run.trapsAreReported") {
        let h = RunHost(executable: hostExe())
        guard case .finished(let o) = h.run(source: "fn main() -> Int { let z = 0\n print(\"before\")\n return 5 / z }\n") else { t.check(false, "no result"); return }
        t.check(!o.finished && o.trap != nil && o.output == "before\n" && o.value == nil, "\(o)")
        t.check(o.trap?.lowercased().contains("zero") == true, "\(String(describing: o.trap))")
    }

    t.test("run.compileErrorsComeBackWithPositions") {
        let h = RunHost(executable: hostExe())
        let src = "fn main() -> Int {\n    let x: Int = \"no\"\n    x\n}\n"
        guard case .compileErrors(let w) = h.run(source: src) else { t.check(false, "should not compile"); return }
        t.check(!w.applied && !w.errors.isEmpty && w.errorRanges.count == w.errors.count, "\(w)")
        if let r = w.errorRanges.first, r.count == 2 { t.check(r[0] >= 19 && r[0] < src.utf8.count, "points into line 2: \(r)") }
        guard case .compileErrors(let w2) = h.run(source: "fn other() {}\n") else { t.check(false, "no main"); return }
        t.check(w2.errors.first?.contains("main") == true, "\(w2.errors)")
        guard case .compileErrors(let w3) = h.run(source: "fn main(a: Int) -> Int { a }\n") else { t.check(false, "main with args"); return }
        t.check(w3.errors.first?.contains("no arguments") == true, "\(w3.errors)")
    }

    t.test("run.runawayProgramIsEnded") {
        let h = RunHost(executable: hostExe())
        h.timeout = 0.6
        let t0 = Date()
        let r = h.run(source: "fn main() { var i = 0\n while true { i += 1 } }\n")
        guard case .workerLost(let why) = r else { t.check(false, "\(r)"); return }
        t.check(why.contains("ended"), why)
        t.check(Date().timeIntervalSince(t0) < 5, "ended in good time")
        t.check(h.workerPid == nil, "the host forgets the worker")
        // The host can run again afterwards.
        h.timeout = 10
        if case .finished(let o) = h.run(source: "fn main() -> Int { 7 }\n") { t.check(o.value == "7") } else { t.check(false, "second run") }
    }

    t.test("run.cancelFromAnotherThread") {
        let h = RunHost(executable: hostExe())
        h.timeout = 30
        var reply: RunReply?
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            reply = h.run(source: "fn main() { while true { } }\n")
            done.signal()
        }
        var pid: pid_t?
        for _ in 0..<200 { pid = h.workerPid; if pid != nil { break }; Thread.sleep(forTimeInterval: 0.02) }
        Thread.sleep(forTimeInterval: 0.2)
        h.cancel()
        t.check(done.wait(timeout: .now() + 5) == .success, "the run returned after cancel")
        if case .workerLost(let why)? = reply { t.check(why.contains("stopped"), why) } else { t.check(false, "\(String(describing: reply))") }
        if let p = pid { t.check(gone(p), "the worker process is gone") } else { t.check(false, "never saw the worker") }
    }

    t.test("run.crashesStayInTheWorker") {
        // The program recurses without end: the worker may die, the editor must not.
        let h = RunHost(executable: hostExe())
        h.timeout = 10
        let r = h.run(source: "fn f(n: Int) -> Int { f(n + 1) + 1 }\nfn main() -> Int { f(0) }\n")
        switch r {
        case .finished(let o): t.check(o.trap != nil, "a stack overflow is a trap: \(o)")
        case .workerLost: break
        case .compileErrors: t.check(false, "should compile")
        }
        if case .finished(let o) = h.run(source: "fn main() -> Int { 1 }\n") { t.check(o.value == "1") } else { t.check(false, "the next run works") }
    }

    t.test("run.debugHostCanBeInterrupted") {
        let h = DebugHost(executable: hostExe())
        h.runTimeout = 30
        var reply: DebugReply?
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            reply = h.start(source: "fn main() { while true { } }\n")
            done.signal()
        }
        var pid: pid_t?
        for _ in 0..<200 { pid = h.workerPid; if pid != nil { break }; Thread.sleep(forTimeInterval: 0.02) }
        Thread.sleep(forTimeInterval: 0.2)
        h.interrupt()
        t.check(done.wait(timeout: .now() + 5) == .success, "the start returned after the interrupt")
        if case .workerLost? = reply { } else { t.check(false, "\(String(describing: reply))") }
        h.stop()
        if let p = pid { t.check(gone(p)) } else { t.check(false, "never saw the worker") }
    }
}
