import Foundation

// The editor's side: starting a worker process, talking to it, and killing it.

enum WorkerFailure: Error, Equatable, CustomStringConvertible {
    case timeout(TimeInterval)
    case died(String)
    case protocolError(String)

    var description: String {
        switch self {
        case .timeout(let s): return "no answer within \(s) seconds"
        case .died(let how): return how
        case .protocolError(let m): return m
        }
    }
}

/// How a child process ended, in words.
func describeExit(_ status: Int32) -> String {
    let sig = status & 0x7f
    if sig == 0 { return "the worker exited with code \((status >> 8) & 0xff)" }
    let names: [Int32: String] = [SIGKILL: "was killed", SIGSEGV: "crashed (segmentation fault)", SIGILL: "crashed (illegal instruction)",
                                  SIGBUS: "crashed (bus error)", SIGABRT: "aborted", SIGTRAP: "crashed (trap)"]
    return "the worker " + (names[sig] ?? "stopped with signal \(sig)")
}

final class WorkerClient {
    private(set) var pid: pid_t = 0
    private var toWorker: Int32 = -1
    private var fromWorker: Int32 = -1
    private var reaped = false
    private var exitStatus: Int32 = 0

    init(executable: String, environment: [String: String] = [:]) throws {
        signal(SIGPIPE, SIG_IGN)
        var inPipe: [Int32] = [0, 0], outPipe: [Int32] = [0, 0]
        guard pipe(&inPipe) == 0 else { throw WorkerFailure.died("cannot create a pipe") }
        guard pipe(&outPipe) == 0 else { close(inPipe[0]); close(inPipe[1]); throw WorkerFailure.died("cannot create a pipe") }
        // The editor's ends must not leak into other children, or a worker would never see the pipe close.
        _ = fcntl(inPipe[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(outPipe[0], F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, inPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addclose(&actions, inPipe[0])
        posix_spawn_file_actions_addclose(&actions, outPipe[1])

        var env = ProcessInfo.processInfo.environment
        for (k, v) in environment { env[k] = v }
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(executable), strdup("--worker"), nil]
        var envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for p in argv { free(p) }; for p in envp { free(p) } }

        var child: pid_t = 0
        let rc = posix_spawn(&child, executable, &actions, nil, &argv, &envp)
        close(inPipe[0])
        close(outPipe[1])
        if rc != 0 {
            close(inPipe[1]); close(outPipe[0])
            throw WorkerFailure.died("cannot start the worker (\(String(cString: strerror(rc))))")
        }
        pid = child
        toWorker = inPipe[1]
        fromWorker = outPipe[0]
    }

    deinit { terminate() }

    /// True while the process exists and has not been reaped.
    var isAlive: Bool {
        if reaped || pid == 0 { return false }
        var st: Int32 = 0
        let r = waitpid(pid, &st, WNOHANG)
        if r == pid { reaped = true; exitStatus = st; return false }
        return r == 0
    }

    /// Waits briefly for a dying process, then describes how it ended.
    private func explainDeath() -> String {
        for _ in 0..<100 {
            if !isAlive { break }
            usleep(10_000)
        }
        if reaped { return describeExit(exitStatus) }
        return "the worker stopped answering"
    }

    func request(_ r: WorkerRequest, timeout: TimeInterval) -> Result<WorkerResponse, WorkerFailure> {
        if reaped || toWorker < 0 { return .failure(.died("the worker is not running")) }
        if !writeMessage(toWorker, r.encoded()) { return .failure(.died(explainDeath())) }
        return receive(timeout: timeout)
    }

    // Hooks for the isolation tests: things a healthy editor never does.
    func sendRawForTest(_ b: [UInt8]) -> Bool { toWorker >= 0 && writeAll(toWorker, b) }
    func readForTest(timeout: TimeInterval) -> Result<WorkerResponse, WorkerFailure> { receive(timeout: timeout) }
    func closeInputForTest() { if toWorker >= 0 { close(toWorker); toWorker = -1 } }

    private func receive(timeout: TimeInterval) -> Result<WorkerResponse, WorkerFailure> {
        if reaped || fromWorker < 0 { return .failure(.died("the worker is not running")) }
        switch readMessage(fromWorker, timeout: timeout) {
        case .timeout: return .failure(.timeout(timeout))
        case .closed: return .failure(.died(explainDeath()))
        case .tooLarge: return .failure(.protocolError("the worker sent an impossible message"))
        case .message(let b):
            guard let resp = WorkerResponse.decode(b) else { return .failure(.protocolError("the worker sent a message that cannot be read")) }
            return .success(resp)
        }
    }

    /// Kills the process without touching anything else, so it is safe to call from another thread while a request
    /// is waiting: the pipe then closes, the waiting thread wakes with a failure and tidies up with `terminate`.
    func interrupt() {
        if pid != 0 && !reaped { kill(pid, SIGKILL) }
    }

    /// Stops the process for good: closes the pipes, kills it and collects it. Safe to call again.
    func terminate() {
        if toWorker >= 0 { close(toWorker); toWorker = -1 }
        if fromWorker >= 0 { close(fromWorker); fromWorker = -1 }
        if pid != 0 && !reaped {
            kill(pid, SIGKILL)
            var st: Int32 = 0
            while waitpid(pid, &st, 0) < 0 && errno == EINTR { }
            reaped = true
            exitStatus = st
        }
    }

    /// Asks the worker to leave, and kills it if it does not.
    func quit() {
        if !reaped, toWorker >= 0 { _ = request(.quit, timeout: 1.0) }
        terminate()
    }
}

/// What happened to one frame, as the editor needs to show it.
struct FrameOutcome: Equatable {
    var trap: String?          // the program stopped with this trap (the worker is fine)
    var output: String
    var microseconds: UInt64
    var restarted: String?     // the worker was killed and restarted; this is why
    var halted = false         // restarts keep failing: waiting for an edit
}

/// Keeps a worker running: the watchdog, restarts from the last snapshot, and hot swap.
final class LiveHost {
    let executable: String
    let environment: [String: String]
    var frameTimeout: TimeInterval = 2.0
    var requestTimeout: TimeInterval = 10.0
    /// Starting compiles the program, so it gets more time than a frame.
    var startTimeout: TimeInterval = 20.0
    /// Seconds between state snapshots (0 snapshots after every frame).
    var snapshotInterval: TimeInterval = 1.0
    var maxConsecutiveRestarts = 3

    private(set) var client: WorkerClient?
    private(set) var restarts = 0
    private(set) var halted = false
    private(set) var lastCause: String?
    private var consecutiveFailures = 0

    private var currentSource: String?
    private var currentProven = false          // has the current code finished a frame?
    private var provenSource: String?          // the last code that did
    private var lastSnapshot: [UInt8]?
    private var snapshotBeforeSwap: [UInt8]?   // state to go back to together with `provenSource`
    private var lastSnapshotTime = Date.distantPast

    init(executable: String, environment: [String: String] = [:]) {
        self.executable = executable
        self.environment = environment
    }

    deinit { client?.quit() }

    var workerPid: pid_t? { client?.pid }
    var latestSnapshot: StateSnapshot? { lastSnapshot.flatMap { StateSnapshot.decode($0) } }

    private func spawn() throws -> WorkerClient {
        client?.terminate()
        let c = try WorkerClient(executable: executable, environment: environment)
        client = c
        return c
    }

    private func startWorker(source: String, snapshot: [UInt8]?) -> SwapReportWire {
        do {
            let c = try spawn()
            switch c.request(.start(source: source, snapshot: snapshot), timeout: startTimeout) {
            case .success(.started(let r)): return r
            case .success(.error(let m)): var w = SwapReportWire(); w.errors = [m]; return w
            case .success: var w = SwapReportWire(); w.errors = ["unexpected answer from the worker"]; return w
            case .failure(let f):
                c.terminate()
                var w = SwapReportWire(); w.errors = ["the worker could not start the program: \(f)"]; return w
            }
        } catch {
            var w = SwapReportWire(); w.errors = ["\(error)"]; return w
        }
    }

    /// First start. Returns the compile errors if the program does not compile.
    @discardableResult
    func start(source: String) -> SwapReportWire {
        halted = false
        consecutiveFailures = 0
        let r = startWorker(source: source, snapshot: nil)
        if r.applied {
            currentSource = source
            currentProven = false
            provenSource = nil
            lastSnapshot = nil
            snapshotBeforeSwap = nil
            lastSnapshotTime = Date()
        } else {
            client?.terminate()
            client = nil
        }
        return r
    }

    private func takeSnapshot() -> WorkerFailure? {
        guard let c = client else { return .died("the worker is not running") }
        switch c.request(.snapshot, timeout: requestTimeout) {
        case .success(.snapshot(let b)):
            lastSnapshot = b
            lastSnapshotTime = Date()
            return nil
        case .success(let other): return .protocolError("unexpected answer: \(other)")
        case .failure(let f): return f
        }
    }

    /// Kills the worker and starts a new one. If the current code never finished a frame, it is the likely
    /// culprit, so the code and state from before the last edit come back instead.
    private func recover(_ cause: String) {
        restarts += 1
        lastCause = cause
        client?.terminate()
        guard currentSource != nil else { halted = true; return }
        let goBack = !currentProven && provenSource != nil
        let source = goBack ? provenSource! : currentSource!
        let snap = goBack ? snapshotBeforeSwap : lastSnapshot
        var r = startWorker(source: source, snapshot: snap)
        if !r.applied && snap != nil { r = startWorker(source: source, snapshot: nil) }
        if r.applied {
            if goBack { currentSource = source; currentProven = true; lastSnapshot = snap }
            lastSnapshotTime = Date()
        } else {
            halted = true
        }
    }

    @discardableResult
    func frame(t: Double) -> FrameOutcome {
        guard let c = client, currentSource != nil else {
            return FrameOutcome(trap: nil, output: "", microseconds: 0, restarted: nil, halted: true)
        }
        if halted { return FrameOutcome(trap: nil, output: "", microseconds: 0, restarted: nil, halted: true) }
        switch c.request(.frame(t: t), timeout: frameTimeout) {
        case .success(.frameDone(let f)):
            consecutiveFailures = 0
            if !currentProven { currentProven = true; provenSource = currentSource }
            var out = FrameOutcome(trap: f.trap, output: f.output, microseconds: f.microseconds, restarted: nil)
            if Date().timeIntervalSince(lastSnapshotTime) >= snapshotInterval, let fail = takeSnapshot() {
                out.restarted = fail.description
                handleFailure(fail.description, &out)
            }
            return out
        case .success(let other):
            var out = FrameOutcome(trap: nil, output: "", microseconds: 0, restarted: nil)
            handleFailure("unexpected answer from the worker: \(other)", &out)
            return out
        case .failure(let f):
            var out = FrameOutcome(trap: nil, output: "", microseconds: 0, restarted: nil)
            let cause: String
            if case .timeout(let s) = f { cause = "the program did not finish a frame in \(s) seconds" } else { cause = f.description }
            handleFailure(cause, &out)
            return out
        }
    }

    private func handleFailure(_ cause: String, _ out: inout FrameOutcome) {
        consecutiveFailures += 1
        out.restarted = cause
        if consecutiveFailures > maxConsecutiveRestarts {
            client?.terminate()
            halted = true
            lastCause = cause
            out.halted = true
            return
        }
        recover(cause)
        out.halted = halted
    }

    /// Applies new code. Errors, or a worker that hangs while starting the new code, leave the old program running.
    @discardableResult
    func edit(source: String) -> SwapReportWire {
        if halted || client == nil || currentSource == nil {
            // The worker is stopped: try the new code on the last good state.
            let r = startWorker(source: source, snapshot: lastSnapshot)
            if r.applied {
                halted = false
                consecutiveFailures = 0
                if currentProven { provenSource = currentSource }
                snapshotBeforeSwap = lastSnapshot
                currentSource = source
                currentProven = false
                lastSnapshotTime = Date()
            } else {
                client?.terminate()
            }
            return r
        }
        if let fail = takeSnapshot() {
            var out = FrameOutcome(trap: nil, output: "", microseconds: 0, restarted: nil)
            handleFailure(fail.description, &out)
        }
        snapshotBeforeSwap = lastSnapshot
        guard let c = client else { var w = SwapReportWire(); w.errors = ["the worker is not running"]; return w }
        switch c.request(.swap(source: source), timeout: requestTimeout) {
        case .success(.swapped(let r)):
            if r.applied {
                if currentProven { provenSource = currentSource }
                currentSource = source
                currentProven = false
            }
            return r
        case .success(let other):
            var w = SwapReportWire(); w.errors = ["unexpected answer from the worker: \(other)"]; return w
        case .failure(let f):
            // The new code hung (or crashed) while starting. The old code comes back with its state.
            var out = FrameOutcome(trap: nil, output: "", microseconds: 0, restarted: nil)
            let wasProven = currentProven
            if wasProven { provenSource = currentSource }
            currentProven = false
            handleFailure("the new code did not start: \(f)", &out)
            var w = SwapReportWire()
            w.errors = ["the new code did not start: \(f)"]
            _ = wasProven
            return w
        }
    }

    /// Takes a snapshot now (the editor shows it in the state panel).
    func snapshotNow() -> StateSnapshot? {
        guard client != nil, !halted else { return latestSnapshot }
        if let fail = takeSnapshot() {
            var out = FrameOutcome(trap: nil, output: "", microseconds: 0, restarted: nil)
            handleFailure(fail.description, &out)
            return latestSnapshot
        }
        return latestSnapshot
    }

    func shutdown() {
        client?.quit()
        client = nil
    }
}
