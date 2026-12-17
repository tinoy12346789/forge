import Foundation

// The editor's side of debugging: one worker process per debug session. The program runs in the worker, so a
// program that crashes, hangs or eats memory while being debugged only costs the session, never the editor.

enum DebugReply: Equatable {
    /// Stopped; waiting for a command.
    case paused(DebugPause)
    /// The program ended or was stopped. The worker is gone.
    case finished(DebugOutcomeWire)
    /// The program did not compile; nothing ran.
    case compileErrors(SwapReportWire)
    /// The worker died or hung. The session is over.
    case workerLost(String)
}

final class DebugHost {
    let executable: String
    let environment: [String: String]
    /// The longest the program may run before it stops at the next pause or ends. Past that, the worker is killed.
    var runTimeout: TimeInterval = 10.0

    private var client: WorkerClient?
    private(set) var isPaused = false
    var workerPid: pid_t? { client?.pid }
    var isActive: Bool { client != nil }

    init(executable: String, environment: [String: String] = [:]) {
        self.executable = executable
        self.environment = environment
    }

    deinit { client?.terminate() }

    /// Starts debugging. Any session that is still open is ended first.
    func start(source: String, live: Bool = false, frames: Int = 1, dt: Double = 1.0 / 60,
               breakpoints: Set<Int> = [], stopOnEntry: Bool = false) -> DebugReply {
        stop()
        let c: WorkerClient
        do { c = try WorkerClient(executable: executable, environment: environment) }
        catch { return .workerLost("could not start the worker: \(error)") }
        client = c
        let req = WorkerRequest.debugStart(source: source, live: live, frames: frames, dt: dt,
                                           breakpoints: breakpoints.sorted(), stopOnEntry: stopOnEntry)
        return handle(c.request(req, timeout: runTimeout))
    }

    /// Continues a stopped program. Breakpoints may have changed while it was stopped.
    func send(_ command: DebugCommand, breakpoints: Set<Int>) -> DebugReply {
        guard let c = client, isPaused else { return .workerLost("the program is not stopped") }
        isPaused = false
        return handle(c.request(.debugCommand(command: command.code, breakpoints: breakpoints.sorted()), timeout: runTimeout))
    }

    /// Kills the worker from another thread while a request is still waiting for its answer (a program that is
    /// running, not stopped). The waiting call then returns `.workerLost`; call `stop` afterwards to tidy up.
    func interrupt() { client?.interrupt() }

    /// Ends the session: the program is stopped where it is and the worker is killed. Safe to call at any time.
    func stop() {
        client?.terminate()
        client = nil
        isPaused = false
    }

    private func handle(_ r: Result<WorkerResponse, WorkerFailure>) -> DebugReply {
        switch r {
        case .success(.debugPaused(let p)):
            isPaused = true
            return .paused(p)
        case .success(.debugDone(let o)):
            stop()
            return .finished(o)
        case .success(.started(let w)):
            stop()
            return .compileErrors(w)
        case .success(.error(let m)):
            stop()
            return .workerLost(m)
        case .success:
            stop()
            return .workerLost("unexpected answer from the worker")
        case .failure(let f):
            stop()
            switch f {
            case .timeout(let s): return .workerLost("the program ran for \(Int(s)) seconds without stopping, so it was ended")
            default: return .workerLost("the worker stopped working: \(f)")
            }
        }
    }
}
