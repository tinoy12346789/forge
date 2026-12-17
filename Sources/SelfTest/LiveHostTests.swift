import Foundation

// Isolation tests: the worker is a real child process (this same executable started with --worker).

private func exePath() -> String { Bundle.main.executablePath ?? CommandLine.arguments[0] }
private func processExists(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

private func newHost() -> LiveHost {
    let h = LiveHost(executable: exePath(), environment: ["FORGE_WORKER_TEST": "1"])
    h.frameTimeout = 0.6
    h.requestTimeout = 3.0
    h.snapshotInterval = 0
    return h
}

private func intState(_ h: LiveHost, _ name: String) -> Int64? {
    if case .int(let v)? = h.snapshotNow()?[name] { return v }
    return nil
}

private func waitUntil(_ seconds: Double, _ cond: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: seconds)
    while Date() < end {
        if cond() { return true }
        usleep(20_000)
    }
    return cond()
}

private let counter = "var n = 0\nfn frame(t: Float) { n += 1\n print(n) }\n"
private let hangsOnBigT = "var n = 0\nfn frame(t: Float) { n += 1\n if t > 100.0 { while true { } } }\n"
private let alwaysHangs = "var n = 0\nfn frame(t: Float) { while true { } }\n"

/// Child mode for the orphan test: starts a worker that is stuck in an endless frame, tells its pid, and dies abruptly.
func orphanParentForTest() -> Never {
    do {
        let c = try WorkerClient(executable: exePath(), environment: ["FORGE_WORKER_TEST": "1"])
        _ = c.request(.start(source: alwaysHangs, snapshot: nil), timeout: 10)
        _ = c.request(.frame(t: 0), timeout: 0.2)      // the worker never answers this one
        print(c.pid)
        fflush(stdout)
    } catch {
        print("error")
        fflush(stdout)
    }
    kill(getpid(), SIGKILL)
    exit(1)
}

func liveHostTests(_ t: TestRunner) {
    t.test("worker.messageRoundTrip") {
        let reqs: [WorkerRequest] = [.start(source: "fn frame(t: Float) {}", snapshot: nil), .start(source: "é", snapshot: [1, 2, 3]),
                                     .swap(source: "x"), .frame(t: 0.25), .snapshot, .quit, .misbehave(kind: 4)]
        for r in reqs { t.check(WorkerRequest.decode(r.encoded()) == r, "\(r)") }
        var rep = SwapReportWire()
        rep.applied = true; rep.errors = ["a", "b"]; rep.errorRanges = [[1, 2], [3, 4]]; rep.kept = ["x"]; rep.dropped = ["y", "z"]
        let resps: [WorkerResponse] = [.started(rep), .swapped(SwapReportWire()), .frameDone(WorkerFrameResult(trap: "Timeout", output: "hi\n", microseconds: 42)),
                                       .frameDone(WorkerFrameResult(trap: nil, output: "", microseconds: 0)), .snapshot([9, 8]), .error("no"), .bye]
        for r in resps { t.check(WorkerResponse.decode(r.encoded()) == r, "\(r)") }
        // damaged messages never decode into something else, and never crash
        var rng = TestRNG(5)
        for _ in 0..<2000 {
            var b = (reqs[rng.below(reqs.count)].encoded())
            if rng.below(2) == 0 { b = Array(b.prefix(rng.below(b.count + 1))) } else if !b.isEmpty { b[rng.below(b.count)] = UInt8(rng.below(256)) }
            _ = WorkerRequest.decode(b)
            _ = WorkerResponse.decode(b)
        }
        t.check(WorkerRequest.decode([]) == nil && WorkerRequest.decode([99]) == nil && WorkerRequest.decode([5, 0]) == nil)
    }

    t.test("worker.runsFramesAndStops") {
        let h = newHost()
        let r = h.start(source: counter)
        t.check(r.applied, "\(r.errors)")
        guard let pid = h.workerPid else { t.check(false, "no worker"); return }
        t.check(processExists(pid) && pid != getpid())
        for i in 1...3 {
            let o = h.frame(t: 0)
            t.check(o.trap == nil && o.restarted == nil && o.output == "\(i)\n", "frame \(i): \(o)")
        }
        t.check(intState(h, "n") == 3)
        h.shutdown()
        t.check(waitUntil(1.0) { !processExists(pid) }, "the worker should be gone after shutdown")
    }

    t.test("worker.compileErrorsComeBack") {
        let h = newHost()
        let r = h.start(source: "fn frame(t: Float) { let x: Int = \"a\" }\n")
        t.check(!r.applied && !r.errors.isEmpty && !r.errorRanges.isEmpty, "\(r)")
        t.check(h.frame(t: 0).halted, "nothing is running")
        let ok = h.edit(source: counter)
        t.check(ok.applied, "\(ok.errors)")
        t.check(h.frame(t: 0).output == "1\n")
        h.shutdown()
    }

    t.test("worker.hotSwapKeepsState") {
        let h = newHost()
        h.start(source: counter)
        for _ in 0..<4 { h.frame(t: 0) }
        let r = h.edit(source: "var n = 0\nfn frame(t: Float) { n += 100\n print(n) }\n")
        t.check(r.applied && r.kept == ["n"], "\(r)")
        t.check(h.frame(t: 0).output == "104\n")
        // an edit that does not compile changes nothing
        let bad = h.edit(source: "var n = 0\nfn frame(t: Float) { n += \"x\" }\n")
        t.check(!bad.applied && !bad.errors.isEmpty)
        t.check(h.frame(t: 0).output == "204\n" && h.restarts == 0)
        h.shutdown()
    }

    t.test("worker.endlessLoopIsKilledAndRestarted") {
        let h = newHost()
        h.start(source: hangsOnBigT)
        for _ in 0..<3 { h.frame(t: 0) }
        guard let old = h.workerPid else { t.check(false); return }
        let t0 = Date()
        let o = h.frame(t: 1000)
        let took = Date().timeIntervalSince(t0)
        t.check(o.restarted?.contains("did not finish a frame") == true && !o.halted, "\(o)")
        t.check(took > 0.5 && took < 5.0, "watchdog took \(took) s")
        t.check(!processExists(old), "the stuck worker must be dead")
        t.check(h.workerPid != nil && h.workerPid != old && processExists(h.workerPid!))
        t.check(h.restarts == 1)
        // the state came back from the last snapshot, and the program carries on
        t.check(intState(h, "n") == 3, "n after restart: \(String(describing: intState(h, "n")))")
        t.check(h.frame(t: 0).restarted == nil && intState(h, "n") == 4)
        h.shutdown()
    }

    t.test("worker.hangAfterEditGoesBackToOldCode") {
        let h = newHost()
        h.start(source: counter)
        for _ in 0..<3 { h.frame(t: 0) }
        let r = h.edit(source: alwaysHangs)
        t.check(r.applied, "an endless loop compiles fine: \(r.errors)")
        let o = h.frame(t: 0)
        t.check(o.restarted != nil && !o.halted, "\(o)")
        // the new code is not tried again; the old code and its state are back
        let next = h.frame(t: 0)
        t.check(next.restarted == nil && next.output == "4\n", "\(next)")
        h.shutdown()
    }

    t.test("worker.hangWhileStartingNewCode") {
        let h = newHost()
        h.start(source: counter)
        for _ in 0..<2 { h.frame(t: 0) }
        let r = h.edit(source: "var n = 0\nvar a = spin()\nfn spin() -> Int { while true { }\n 1 }\nfn frame(t: Float) { n += 1 }\n")
        t.check(!r.applied && r.errors.first?.contains("did not start") == true, "\(r)")
        t.check(h.restarts == 1)
        let o = h.frame(t: 0)
        t.check(o.restarted == nil && o.output == "3\n", "old program continues with its state: \(o)")
        h.shutdown()
    }

    t.test("worker.killedFromOutside") {
        let h = newHost()
        h.start(source: counter)
        for _ in 0..<2 { h.frame(t: 0) }
        guard let pid = h.workerPid else { t.check(false); return }
        kill(pid, SIGKILL)
        let o = h.frame(t: 0)
        t.check(o.restarted?.contains("killed") == true, "\(o)")
        t.check(h.frame(t: 0).output == "3\n", "state came back from the snapshot")
        h.shutdown()
    }

    t.test("worker.exitsOnItsOwn") {
        let h = newHost()
        h.start(source: counter)
        h.frame(t: 0)
        let r = h.client!.request(.misbehave(kind: 1), timeout: 2)
        if case .failure(.died(let how)) = r { t.check(how.contains("exited with code 3"), how) } else { t.check(false, "\(r)") }
        let o = h.frame(t: 0)
        t.check(o.restarted != nil && h.frame(t: 0).output == "2\n", "\(o)")
        h.shutdown()
    }

    t.test("worker.crashLoopStopsRestarting") {
        let h = newHost()
        h.frameTimeout = 0.3
        h.start(source: alwaysHangs)
        var last = FrameOutcome(trap: nil, output: "", microseconds: 0, restarted: nil)
        var frames = 0
        while !last.halted && frames < 10 { last = h.frame(t: 0); frames += 1 }
        t.check(last.halted && h.halted && frames == 4, "halted after \(frames) frames")
        let quick = Date()
        t.check(h.frame(t: 0).halted && Date().timeIntervalSince(quick) < 0.2, "a halted host answers at once")
        // an edit with working code starts it again
        let r = h.edit(source: counter)
        t.check(r.applied && !h.halted, "\(r)")
        t.check(h.frame(t: 0).output == "1\n")
        h.shutdown()
    }

    t.test("worker.protocolAbuse") {
        // without the test switch the worker refuses to misbehave
        if let c = try? WorkerClient(executable: exePath()) {
            let r = c.request(.misbehave(kind: 1), timeout: 2)
            if case .success(.error(let m)) = r { t.check(m == "not allowed") } else { t.check(false, "\(r)") }
            c.quit()
        } else { t.check(false, "could not start a worker") }
        guard let c = try? WorkerClient(executable: exePath(), environment: ["FORGE_WORKER_TEST": "1"]) else { t.check(false); return }
        // a frame before any program, and an unreadable message, get answers and leave the worker alive
        if case .success(.error) = c.request(.frame(t: 0), timeout: 2) {} else { t.check(false, "frame without program") }
        if case .success(.error(let m)) = c.request(.start(source: counter, snapshot: [1, 2, 3]), timeout: 2) { t.check(m.contains("snapshot"), m) } else { t.check(false, "bad snapshot") }
        if case .success(.started(let r)) = c.request(.start(source: counter, snapshot: nil), timeout: 5) { t.check(r.applied) } else { t.check(false, "start") }
        t.check(c.sendRawForTest([3, 0, 0, 0, 0xEE, 0xEE, 0xEE]))
        if case .success(.error) = c.readForTest(timeout: 2) {} else { t.check(false, "unreadable message answer") }
        if case .success(.frameDone(let f)) = c.request(.frame(t: 0), timeout: 2) { t.check(f.output == "1\n") } else { t.check(false, "frame after garbage") }
        // a worker that writes an impossible length is reported as a protocol failure
        let r = c.request(.misbehave(kind: 5), timeout: 2)
        if case .failure(.protocolError) = r {} else { t.check(false, "\(r)") }
        c.terminate()
        // an impossible length from the editor ends the worker instead of hanging it
        guard let d = try? WorkerClient(executable: exePath()) else { t.check(false); return }
        t.check(d.sendRawForTest([0xFF, 0xFF, 0xFF, 0x7F]))
        t.check(waitUntil(3.0) { !d.isAlive }, "worker should leave after an impossible length")
        // closing the pipe is how the editor says goodbye when it dies: the worker leaves by itself
        guard let e = try? WorkerClient(executable: exePath()) else { t.check(false); return }
        t.check(e.isAlive)
        e.closeInputForTest()
        t.check(waitUntil(3.0) { !e.isAlive }, "worker should leave when its input closes")
        d.terminate(); e.terminate()
    }

    t.test("worker.diesWithItsParent") {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exePath())
        p.arguments = ["--orphan-parent"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { t.check(false, "could not start the helper"); return }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        p.waitUntilExit()
        guard let wpid = pid_t(text) else { t.check(false, "helper said: \(text)"); return }
        // the helper was killed while its worker sat in an endless frame
        t.check(waitUntil(4.0) { !processExists(wpid) }, "the orphaned worker must exit by itself")
        if processExists(wpid) { kill(wpid, SIGKILL) }
    }
}
