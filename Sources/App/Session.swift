import Foundation

// Runs what the editor holds: a program, a live program, a program under the debugger, or a shader preview.
// No views in here. It reports through callbacks (always on the main queue), so tests can drive it headlessly
// and the window just draws what it is told.

enum ProgramKind: Equatable {
    case program        // has `main`
    case live           // has `frame(t: Float)`
    case shader         // has a pixel function: fn name(x: Float, y: Float, t: Float) -> Vec4
}

/// What a program is, judged by the functions it defines. Works while the program still has errors elsewhere.
func detectKind(_ source: String) -> ProgramKind? {
    let prog = checkSource(source)
    if let name = pixelFunctionNames(prog).first, !name.isEmpty { return .shader }
    if let f = prog.fns["frame"], f.decl != nil, f.params == [.float] { return .live }
    if let m = prog.fns["main"], m.decl != nil { return .program }
    return nil
}

struct Problem: Equatable {
    var range: Range<Int>?      // bytes of the source, when known
    var message: String
}

/// 1-based line and column of a byte offset.
func lineAndColumn(of offset: Int, in source: String) -> (line: Int, column: Int) {
    var line = 1, col = 1, i = 0
    for b in source.utf8 {
        if i >= offset { break }
        if b == 10 { line += 1; col = 1 } else if (b & 0xC0) != 0x80 { col += 1 }
        i += 1
    }
    return (line, col)
}

func describe(_ problems: [Problem], in source: String) -> String {
    problems.map { p in
        if let r = p.range { let lc = lineAndColumn(of: r.lowerBound, in: source); return "line \(lc.line), column \(lc.column): \(p.message)" }
        return p.message
    }.joined(separator: "\n")
}

enum SessionState: Equatable {
    case idle
    case running            // a plain run is in progress
    case live
    case shader
    case debugging          // the program is running under the debugger
    case paused             // stopped at a breakpoint or step
}

final class SessionController {
    let executable: String
    var environment: [String: String] = [:]

    // Everything below is called on the main queue.
    var onState: ((SessionState) -> Void)?
    var onStatus: ((String) -> Void)?
    var onOutputSet: ((String) -> Void)?
    var onOutputAppend: ((String) -> Void)?
    var onProblems: (([Problem]) -> Void)?
    var onPause: ((DebugPause?) -> Void)?
    var onShaderFrame: ((ShaderImage, Double) -> Void)?

    private(set) var state = SessionState.idle { didSet { if state != oldValue { onState?(state) } } }
    private(set) var kind: ProgramKind?
    var shaderSize = (width: 320, height: 240)
    var frameRate = 60.0

    /// Where callbacks are delivered and where the controller's own state lives. The app uses the main queue.
    let callbackQueue: DispatchQueue
    private let queue = DispatchQueue(label: "forge.session")
    private var generation = 0
    private var runHost: RunHost?
    private var debugHost: DebugHost?
    private var liveHost: LiveHost?
    private var timer: DispatchSourceTimer?
    private var frameBusy = false
    private var startedAt = Date()
    private var source = ""
    private var lastTrap: String?
    private var shader: MetalShader?
    private var shaderEntry = ""
    private var debugLive = false

    init(executable: String, callbackQueue: DispatchQueue = .main) {
        self.executable = executable
        self.callbackQueue = callbackQueue
    }

    deinit { timer?.cancel() }

    private func report(_ w: SwapReportWire, source: String) {
        var ps: [Problem] = []
        for (i, m) in w.errors.enumerated() {
            let r = i < w.errorRanges.count && w.errorRanges[i].count == 2 ? w.errorRanges[i][0]..<max(w.errorRanges[i][0], w.errorRanges[i][1]) : nil
            ps.append(Problem(range: r, message: m))
        }
        problemsFound(ps, source: source)
    }

    private func problemsFound(_ ps: [Problem], source: String) {
        onProblems?(ps)
        onOutputSet?(describe(ps, in: source))
        onStatus?(ps.count == 1 ? "1 problem to fix" : "\(ps.count) problems to fix")
    }

    // MARK: stopping

    /// Ends whatever is running. Safe at any time; stale answers from the ended run are ignored.
    func stop() {
        generation += 1
        timer?.cancel(); timer = nil
        frameBusy = false
        runHost?.cancel()
        debugHost?.interrupt()
        liveHost?.client?.interrupt()
        let d = debugHost, l = liveHost
        runHost = nil; debugHost = nil; liveHost = nil; shader = nil
        queue.async { d?.stop(); l?.shutdown() }
        if state != .idle { onPause?(nil) }
        state = .idle
    }

    /// Ends the run and waits until its worker is gone (for tests and for quitting).
    func stopAndWait() {
        stop()
        queue.sync { }
    }

    // MARK: plain run

    func run(source: String) {
        stop()
        self.source = source
        kind = .program
        state = .running
        onOutputSet?("")
        onProblems?([])
        onStatus?("Running…")
        let host = RunHost(executable: executable, environment: environment)
        runHost = host
        let gen = generation, cq = callbackQueue
        queue.async {
            let r = host.run(source: source)
            cq.async { [weak self] in
                guard let self = self, self.generation == gen else { return }
                self.runHost = nil
                self.state = .idle
                switch r {
                case .finished(let o):
                    var text = o.output
                    if let t = o.trap {
                        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
                        text += "The program stopped: \(t)"
                        self.onStatus?("Stopped by an error")
                    } else {
                        let ms = Double(o.microseconds) / 1000
                        let value = o.value.map { $0 == "()" ? "" : " Result: \($0)." } ?? ""
                        self.onStatus?(String(format: "Finished in %.1f ms.", ms) + value)
                    }
                    self.onOutputSet?(text)
                case .compileErrors(let w): self.report(w, source: source)
                case .workerLost(let m): self.onStatus?(m); self.onOutputSet?(m)
                }
            }
        }
    }

    // MARK: live

    func startLive(source: String) {
        stop()
        self.source = source
        kind = .live
        state = .live
        lastTrap = nil
        onOutputSet?("")
        onProblems?([])
        onStatus?("Starting…")
        let host = LiveHost(executable: executable, environment: environment)
        liveHost = host
        let gen = generation, cq = callbackQueue
        queue.async {
            let w = host.start(source: source)
            cq.async { [weak self] in
                guard let self = self, self.generation == gen else { return }
                if w.applied {
                    self.startedAt = Date()
                    self.onStatus?("Live. Edit the code and the program updates as it runs.")
                    self.startTimer { [weak self] in self?.liveTick() }
                } else {
                    self.liveHost = nil
                    self.state = .idle
                    self.report(w, source: source)
                    queue_shutdown(host, self.queue)
                }
            }
        }
    }

    private func liveTick() {
        guard let host = liveHost, !frameBusy else { return }
        frameBusy = true
        let t = Date().timeIntervalSince(startedAt)
        let gen = generation, cq = callbackQueue
        queue.async {
            let o = host.frame(t: t)
            cq.async { [weak self] in
                guard let self = self, self.generation == gen else { return }
                self.frameBusy = false
                if !o.output.isEmpty { self.onOutputAppend?(o.output) }
                if o.halted {
                    self.timer?.cancel(); self.timer = nil
                    self.onStatus?("The program keeps failing\(o.restarted.map { ": \($0)" } ?? ""). Fix the code to continue.")
                } else if let why = o.restarted {
                    self.onStatus?("The program was restarted: \(why)")
                } else if let trap = o.trap {
                    if trap != self.lastTrap { self.onOutputAppend?("The program stopped this frame: \(trap)\n"); self.onStatus?("Error in frame: \(trap)") }
                    self.lastTrap = trap
                } else if self.lastTrap != nil {
                    self.lastTrap = nil
                    self.onStatus?("Live.")
                }
            }
        }
    }

    /// Hot swap: new code in a live program.
    func updateLive(source: String) {
        guard state == .live, let host = liveHost else { return }
        self.source = source
        let gen = generation, cq = callbackQueue
        queue.async {
            let w = host.edit(source: source)
            cq.async { [weak self] in
                guard let self = self, self.generation == gen else { return }
                if w.applied {
                    self.onProblems?([])
                    var bits: [String] = []
                    if !w.kept.isEmpty { bits.append("kept \(w.kept.joined(separator: ", "))") }
                    if !w.reinitialised.isEmpty { bits.append("reset \(w.reinitialised.joined(separator: ", "))") }
                    if !w.dropped.isEmpty { bits.append("dropped \(w.dropped.joined(separator: ", "))") }
                    self.onStatus?("Updated" + (bits.isEmpty ? "." : ": " + bits.joined(separator: "; ") + "."))
                    // A program that had given up (it kept failing) starts again with the fixed code.
                    if self.timer == nil { self.startTimer { [weak self] in self?.liveTick() } }
                } else {
                    var ps: [Problem] = []
                    for (i, m) in w.errors.enumerated() {
                        let r = i < w.errorRanges.count && w.errorRanges[i].count == 2 ? w.errorRanges[i][0]..<max(w.errorRanges[i][0], w.errorRanges[i][1]) : nil
                        ps.append(Problem(range: r, message: m))
                    }
                    self.onProblems?(ps)
                    self.onStatus?("Not updated, the program keeps running the last good code: " + (ps.first?.message ?? "unknown error"))
                }
            }
        }
    }

    // MARK: debugging

    func debug(source: String, breakpoints: Set<Int>, stopOnEntry: Bool) {
        stop()
        self.source = source
        let k = detectKind(source)
        guard k == .program || k == .live else {
            onStatus?(k == .shader ? "Shaders run on the GPU and can't be stepped through. Use Run to preview them." : "There is nothing to debug: add a main function.")
            return
        }
        kind = k
        debugLive = k == .live
        state = .debugging
        onOutputSet?("")
        onProblems?([])
        onStatus?("Debugging…")
        let host = DebugHost(executable: executable, environment: environment)
        debugHost = host
        let live = debugLive
        let gen = generation, cq = callbackQueue
        queue.async {
            let r = host.start(source: source, live: live, frames: 600, dt: 1.0 / 60, breakpoints: breakpoints, stopOnEntry: stopOnEntry)
            cq.async { [weak self] in
                guard let self = self, self.generation == gen else { return }
                self.handle(r)
            }
        }
    }

    func command(_ c: DebugCommand, breakpoints: Set<Int>) {
        guard state == .paused, let host = debugHost else { return }
        if c == .stop { stop(); onStatus?("Stopped."); return }
        state = .debugging
        onStatus?("Running…")
        let gen = generation, cq = callbackQueue
        queue.async {
            let r = host.send(c, breakpoints: breakpoints)
            cq.async { [weak self] in
                guard let self = self, self.generation == gen else { return }
                self.handle(r)
            }
        }
    }

    private func handle(_ r: DebugReply) {
        switch r {
        case .paused(let p):
            state = .paused
            onOutputSet?(p.output)
            onPause?(p)
            let why: String
            switch p.reason {
            case .entry: why = "Stopped at the start"
            case .breakpoint: why = "Stopped at a breakpoint"
            case .step: why = "Stepped"
            case .pauseRequest: why = "Paused"
            }
            onStatus?("\(why), line \(p.line).")
        case .finished(let o):
            onPause?(nil)
            onOutputSet?(o.trap.map { o.output + ($0.isEmpty ? "" : (o.output.isEmpty || o.output.hasSuffix("\n") ? "" : "\n") + "The program stopped: \($0)") } ?? o.output)
            onStatus?(o.trap != nil ? "Stopped by an error." : (o.stopped ? "Stopped." : "Finished" + (o.value.map { $0 == "()" ? "." : ". Result: \($0)." } ?? ".")))
            endDebugging()
        case .compileErrors(let w):
            report(w, source: source)
            endDebugging()
        case .workerLost(let m):
            onPause?(nil)
            onStatus?(m)
            onOutputSet?(m)
            endDebugging()
        }
    }

    private func endDebugging() {
        let d = debugHost
        debugHost = nil
        queue.async { d?.stop() }
        state = .idle
    }

    // MARK: shader preview

    /// Compiles a pixel function for the GPU. Problems (in the shader subset or in Metal) come back as a list.
    static func buildShader(source: String) -> (shader: MetalShader?, entry: String, problems: [Problem]) {
        let prog = checkSource(source)
        if prog.hasErrors {
            return (nil, "", prog.diagnostics.map { Problem(range: $0.range.start..<max($0.range.start, $0.range.end), message: $0.message) })
        }
        guard let entry = pixelFunctionNames(prog).first else { return (nil, "", [Problem(range: nil, message: "there is no pixel function, like fn shade(x: Float, y: Float, t: Float) -> Vec4")]) }
        let issues = checkShader(prog, entry: entry)
        if !issues.isEmpty {
            return (nil, entry, issues.map { Problem(range: $0.range.start..<max($0.range.start, $0.range.end), message: $0.message) })
        }
        do {
            let e = try emitMSL(prog, entry: entry)
            return (try MetalShader(e), entry, [])
        } catch {
            return (nil, entry, [Problem(range: nil, message: "\(error)")])
        }
    }

    func startShader(source: String) {
        stop()
        self.source = source
        kind = .shader
        let b = SessionController.buildShader(source: source)
        guard let s = b.shader else {
            problemsFound(b.problems, source: source)
            return
        }
        shader = s
        shaderEntry = b.entry
        state = .shader
        startedAt = Date()
        onProblems?([])
        onOutputSet?("")
        onStatus?("Showing \(b.entry) on the GPU. Edit the code and the picture updates.")
        startTimer { [weak self] in self?.shaderTick() }
    }

    func updateShader(source: String) {
        guard state == .shader else { return }
        self.source = source
        let b = SessionController.buildShader(source: source)
        if let s = b.shader {
            shader = s
            shaderEntry = b.entry
            onProblems?([])
            onOutputSet?("")
            onStatus?("Showing \(b.entry) on the GPU.")
        } else {
            onProblems?(b.problems)
            onOutputSet?(describe(b.problems, in: source))
            onStatus?("Not updated, the picture keeps the last good shader.")
        }
    }

    private func shaderTick() {
        guard let s = shader, !frameBusy else { return }
        frameBusy = true
        let t = Date().timeIntervalSince(startedAt)
        let (w, h) = shaderSize
        let gen = generation, cq = callbackQueue
        queue.async {
            let img = try? s.render(width: w, height: h, t: t)
            cq.async { [weak self] in
                guard let self = self, self.generation == gen else { return }
                self.frameBusy = false
                if let img = img { self.onShaderFrame?(img, t) }
            }
        }
    }

    // MARK: running by kind

    /// Run: does the natural thing for the program.
    func runAutomatically(source: String) {
        switch detectKind(source) {
        case .shader?: startShader(source: source)
        case .live?: startLive(source: source)
        case .program?: run(source: source)
        case nil:
            stop()
            onStatus?("There is nothing to run: add a main function, a frame function, or a pixel function.")
        }
    }

    /// The program changed while something is running: live programs and shaders follow along.
    func sourceChanged(_ source: String) {
        switch state {
        case .live: updateLive(source: source)
        case .shader: updateShader(source: source)
        default: break
        }
    }

    private func startTimer(_ tick: @escaping () -> Void) {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: callbackQueue)
        t.schedule(deadline: .now() + 1.0 / frameRate, repeating: 1.0 / frameRate)
        t.setEventHandler(handler: tick)
        t.resume()
        timer = t
    }
}

private func queue_shutdown(_ host: LiveHost, _ q: DispatchQueue) {
    q.async { host.shutdown() }
}
