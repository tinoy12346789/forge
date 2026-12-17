import Foundation

// The worker process: the same executable started with `--worker`. It owns the program's code and heap, takes
// requests on standard input and answers on standard output (nothing else is ever written there). Whatever the
// program does, it can only hurt this process: the editor kills it and starts another.

private let maxOutputPerFrame = 64 * 1024

func runWorker() -> Never {
    signal(SIGPIPE, SIG_IGN)
    // No orphans: if the editor goes away, this process goes away, even while stuck inside a frame.
    let parent = getppid()
    let guardThread = Thread {
        while true {
            Thread.sleep(forTimeInterval: 0.25)
            if getppid() != parent { _exit(0) }
        }
    }
    guardThread.start()

    let testMode = ProcessInfo.processInfo.environment["FORGE_WORKER_TEST"] != nil
    var session: LiveSession?

    func reply(_ r: WorkerResponse) {
        if !writeMessage(1, r.encoded()) { _exit(0) }
    }

    while true {
        switch readMessage(0, timeout: nil) {
        case .closed, .tooLarge:
            _exit(0)     // the editor closed the pipe, or sent something that cannot be skipped
        case .timeout:
            continue
        case .message(let bytes):
            guard let req = WorkerRequest.decode(bytes) else { reply(.error("unreadable message")); continue }
            switch req {
            case .start(let source, let snap):
                var restore: StateSnapshot?
                if let snap = snap {
                    guard let s = StateSnapshot.decode(snap) else { reply(.error("unreadable snapshot")); continue }
                    restore = s
                }
                do {
                    let s = try LiveSession(source: source, restore: restore)
                    session = s
                    var report = s.startReport
                    report.applied = true
                    reply(.started(SwapReportWire(report)))
                } catch let e as LiveCompileError {
                    var wire = SwapReportWire()
                    wire.errors = e.messages
                    wire.errorRanges = e.diagnostics.map { [$0.range.start, $0.range.end] }
                    reply(.started(wire))
                } catch {
                    reply(.error("\(error)"))
                }
            case .swap(let source):
                guard let s = session else { reply(.error("no program is running")); continue }
                reply(.swapped(SwapReportWire(s.swap(to: source))))
            case .frame(let t):
                guard let s = session else { reply(.error("no program is running")); continue }
                let t0 = DispatchTime.now().uptimeNanoseconds
                let trap = s.runFrame(t: t)
                let micros = (DispatchTime.now().uptimeNanoseconds - t0) / 1000
                var out = s.takeOutput()
                if out.utf8.count > maxOutputPerFrame {
                    out = String(decoding: Array(out.utf8.prefix(maxOutputPerFrame)), as: UTF8.self) + "\n[output cut]\n"
                }
                reply(.frameDone(WorkerFrameResult(trap: trap.map { "\($0)" }, output: out, microseconds: micros)))
            case .snapshot:
                guard let s = session else { reply(.error("no program is running")); continue }
                reply(.snapshot(s.snapshot().encoded()))
            case .debugStart(let source, let live, let frames, let dt, let bps, let stopOnEntry):
                do {
                    let d = try Debugger(source: source, live: live, engine: .jit)
                    d.breakpoints = Set(bps)
                    d.stopOnEntry = stopOnEntry
                    d.onPause = { pause in
                        // The reply to the request that is being answered is "stopped here". Then wait for the editor's
                        // next request, which must be a command. Anything else ends the run.
                        var p = pause
                        p.output = cutOutput(p.output, maxOutputPerFrame)
                        reply(.debugPaused(p))
                        while true {
                            switch readMessage(0, timeout: nil) {
                            case .closed, .tooLarge: _exit(0)
                            case .timeout: continue
                            case .message(let b):
                                if case .debugCommand(let code, let newBreakpoints)? = WorkerRequest.decode(b),
                                   let command = DebugCommand(code: code) {
                                    d.breakpoints = Set(newBreakpoints)
                                    return command
                                }
                                return .stop
                            }
                        }
                    }
                    // The evaluator recurses on the host stack, so it runs on a thread with a big one.
                    let outcome = onBigStack { live ? d.runFrames(frames, dt: dt) : d.runProgram() }
                    reply(.debugDone(DebugOutcomeWire(outcome, outputLimit: maxOutputPerFrame)))
                } catch let e as LiveCompileError {
                    var wire = SwapReportWire()
                    wire.errors = e.messages
                    wire.errorRanges = e.diagnostics.map { [$0.range.start, $0.range.end] }
                    reply(.started(wire))
                } catch {
                    reply(.error("\(error)"))
                }
            case .run(let source):
                reply(onBigStack { runProgramCompiled(source, outputLimit: maxOutputPerFrame) })
            case .debugCommand:
                reply(.error("the program is not stopped"))
            case .quit:
                reply(.bye)
                _exit(0)
            case .misbehave(let kind):
                guard testMode else { reply(.error("not allowed")); continue }
                switch kind {
                case 1: _exit(3)
                case 2: kill(getpid(), SIGKILL)
                case 3: while true { _ = getpid() }
                case 4: while true { sleep(1000) }
                case 5: _ = writeAll(1, [0xFF, 0xFF, 0xFF, 0x7F, 1, 2, 3])   // an impossible length, then silence
                default: reply(.error("unknown test"))
                }
            }
        }
    }
}
