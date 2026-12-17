import Foundation

enum RunReply: Equatable {
    /// The program ran to the end, or stopped with a trap (`trap` is set then).
    case finished(DebugOutcomeWire)
    case compileErrors(SwapReportWire)
    /// The worker died or ran too long and was ended.
    case workerLost(String)
}

/// A plain run of a program in its own worker process. `run` blocks until the program is done, so call it off the
/// main thread; `cancel` may be called from any thread and ends the program at once.
final class RunHost {
    private let executable: String
    private let environment: [String: String]
    private let lock = NSLock()
    private var client: WorkerClient?
    private var cancelled = false

    /// How long a program may run before it is ended.
    var timeout: TimeInterval = 10.0

    init(executable: String, environment: [String: String] = [:]) {
        self.executable = executable
        self.environment = environment
    }

    var workerPid: pid_t? { lock.lock(); defer { lock.unlock() }; return client?.pid }

    func run(source: String) -> RunReply {
        let c: WorkerClient
        do { c = try WorkerClient(executable: executable, environment: environment) }
        catch { return .workerLost("could not start the worker: \(error)") }
        lock.lock(); client = c; cancelled = false; lock.unlock()
        let result = c.request(.run(source: source), timeout: timeout)
        lock.lock()
        let wasCancelled = cancelled
        client = nil
        lock.unlock()
        c.terminate()
        if wasCancelled { return .workerLost("the run was stopped") }
        switch result {
        case .success(.debugDone(let o)): return .finished(o)
        case .success(.started(let r)): return .compileErrors(r)
        case .success(.error(let m)): return .workerLost(m)
        case .success: return .workerLost("unexpected answer from the worker")
        case .failure(.timeout(let s)): return .workerLost("the program ran for \(Int(s)) seconds without finishing, so it was ended")
        case .failure(let f): return .workerLost("\(f)")
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let c = client
        lock.unlock()
        c?.interrupt()      // the thread inside `run` sees the pipe close and cleans up
    }
}
