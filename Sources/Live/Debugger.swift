import Foundation

// The debugger: breakpoints, stepping, the call stack and variables, for a program running as machine code (the
// JIT) or, for comparison and for tests with a step budget, on the IR evaluator.
//
// A debug build (see LowerDebug.swift) puts a `dbg` marker before every statement. The running program calls the hook
// below at each marker, and the hook decides whether to stop. Machine code does it through a helper call that also
// leaves the statement's line and variables in the frame (see JITDebug.swift). Stopping is just a call to `onPause`, which returns
// the next command, so the debugger needs no threads: the program waits inside that call. A worker process answers
// it by sending the pause over its pipe and waiting for the editor's reply.
//
// Stepping rules (the usual ones):
//  - step in: stop at the next statement anywhere, including inside a call.
//  - step over: stop at the next statement at this call depth or shallower.
//  - step out: stop at the next statement in a caller.
//  - A statement on the same line as the one just before it, in the same call, never stops by itself. So a loop
//    written on one line steps as one line, and a breakpoint fires again on each pass of a multi-line loop.

enum DebugCommand { case resume, stepIn, stepOver, stepOut, stop }
enum DebugStopReason { case entry, breakpoint, step, pauseRequest }

struct DebugVariable: Equatable {
    var name: String
    var type: String
    var value: StateValue
    var text: String
    var truncated: Bool      // an array was cut short for display
}

struct DebugStackFrame: Equatable {
    var function: String
    var line: Int            // the statement this call is on (1-based)
    var variables: [DebugVariable]
}

struct DebugPause: Equatable {
    var reason: DebugStopReason
    var line: Int
    var frames: [DebugStackFrame]       // innermost call first
    var globals: [DebugVariable]
    var output: String                  // everything the program has printed so far
}

struct DebugOutcome {
    var finished = false                // ran to the end
    var stopped = false                 // the user stopped it
    var value: String?                  // the result of main, for a program run
    var trap: Trap?
    var output = ""
    var pauses = 0
    var frames = 0                      // live mode: frames completed
}

/// A program compiled for debugging. Debug builds are never optimised, so each line does what it says.
struct DebugBuild {
    let prog: CheckedProgram
    let lowerer: Lowerer
    let module: IRModule
    let live: Bool
    let globals: [(name: String, type: Type)]
}

func compileDebug(_ source: String, live: Bool) throws -> DebugBuild {
    let file = SourceFile(source)
    let parsed = parseSource(file)
    let prog = typeCheck(parsed)
    let diags = (parsed.diagnostics + prog.diagnostics).sorted { $0.range.start < $1.range.start }
    if !diags.isEmpty { throw LiveCompileError(diags) }
    let lowerer = Lowerer(prog)
    lowerer.debugSource = file
    let module: IRModule
    do { module = live ? try lowerer.lowerLive() : try lowerer.lower(entry: "main") }
    catch { throw LiveCompileError("\(error)") }
    let problems = verifyIR(module)
    if !problems.isEmpty { throw LiveCompileError("internal error: \(problems[0])") }
    var globals: [(name: String, type: Type)] = []
    for item in prog.module.items {
        if case .global(let g) = item, let gi = prog.globals[g.name] { globals.append((g.name, gi.type)) }
    }
    return DebugBuild(prog: prog, lowerer: lowerer, module: module, live: live, globals: globals)
}

enum DebugEngine { case jit, evaluator }

final class Debugger {
    let build: DebugBuild
    /// The evaluator that owns the heap and the globals (with the JIT, the evaluator inside the JIT backend).
    let ev: IREvaluator
    /// The machine-code program, when the debugger runs on it.
    let jit: JITBackend?
    let codec: StateCodec
    var usesJIT: Bool { jit != nil }

    var breakpoints: Set<Int> = []
    var stopOnEntry = false
    /// Called while the program is stopped. The program continues according to the command it returns.
    var onPause: (DebugPause) -> DebugCommand = { _ in .resume }
    /// Arrays longer than this are shown cut short.
    var arrayDisplayLimit = 100
    /// Values nested deeper than this are shown as opaque.
    var depthDisplayLimit = 60

    private var mode: Mode = .run
    private var lastFrame = -1, lastLine = -1      // the previous statement event
    private var started = false
    private var stopRequested = false
    private var pauseRequested = false
    private let pauseLock = NSLock()
    private(set) var pauseCount = 0

    private enum Mode { case run, stepIn, stepOver(Int), stepOut(Int) }

    convenience init(source: String, live: Bool = false, heap: Heap = Heap(), stepBudget: Int = Int.max, engine: DebugEngine = .evaluator) throws {
        self.init(build: try compileDebug(source, live: live), heap: heap, stepBudget: stepBudget, engine: engine)
    }

    /// With `.jit` the program runs as machine code (and `stepBudget` does not apply: a watchdog ends a runaway
    /// program). If the JIT cannot be set up, the evaluator is used instead; `usesJIT` says which it is.
    init(build: DebugBuild, heap: Heap = Heap(), stepBudget: Int = Int.max, engine: DebugEngine = .evaluator) {
        self.build = build
        let backend: JITBackend? = engine == .jit ? try? JITBackend(module: build.module, heap: heap) : nil
        jit = backend
        let evaluator = backend?.ev ?? IREvaluator(module: build.module, heap: heap, stepBudget: stepBudget)
        ev = evaluator
        codec = StateCodec(prog: build.prog, lowerer: build.lowerer, ev: evaluator)
        if let b = backend {
            b.debugHook = { [unowned self] base, depth in try self.jitStatement(base, depth) }
        } else {
            evaluator.debugHook = { [unowned self] ev, inst in try self.statement(ev, inst) }
        }
    }

    private func exec(_ name: String, _ args: [UInt64] = []) -> IREvalResult {
        if let j = jit { return j.run(name, args) }
        return ev.run(name, args)
    }

    /// Asks the running program to stop at its next statement. Safe to call from another thread.
    func requestPause() {
        pauseLock.lock(); pauseRequested = true; pauseLock.unlock()
    }

    // MARK: running

    /// Runs `main` (the program's entry, with globals initialised first) to the end or until stopped.
    func runProgram() -> DebugOutcome {
        precondition(!build.live, "this build is for live mode")
        reset()
        var out = DebugOutcome()
        let r = exec(build.module.entry)
        out.output = ev.output
        out.pauses = pauseCount
        finish(&out, r.trap)
        if r.trap == nil, let w = r.value, let ret = build.prog.fns["main"]?.ret {
            out.value = ev.render(w, ret, build.prog)
        } else if r.trap == nil, build.prog.fns["main"]?.ret == .unit {
            out.value = "()"
        }
        return out
    }

    /// Live mode: initialises the globals, then runs `frames` calls of `frame(t)`, `dt` seconds apart.
    func runFrames(_ frames: Int, dt: Double = 1.0 / 60) -> DebugOutcome {
        precondition(build.live, "this build is for a program run")
        reset()
        var out = DebugOutcome()
        if build.module.functionIndex("__init_globals") != nil {
            let r = exec("__init_globals")
            if let t = r.trap { out.output = ev.output; finish(&out, t); return out }
        }
        for k in 0..<frames {
            let r = exec("frame", [(Double(k) * dt).bitPattern])
            if r.trap != nil { finish(&out, r.trap); break }
            out.frames += 1
            if k == frames - 1 { out.finished = true }
        }
        out.output = ev.output
        out.pauses = pauseCount
        return out
    }

    private func reset() {
        mode = stopOnEntry ? .stepIn : .run
        started = false
        lastFrame = -1; lastLine = -1
        stopRequested = false
    }

    private func finish(_ out: inout DebugOutcome, _ trap: Trap?) {
        if stopRequested { out.stopped = true; return }
        if let t = trap { out.trap = t } else { out.finished = true }
    }

    // MARK: the hook

    private func statement(_ ev: IREvaluator, _ inst: Inst) throws {
        let top = ev.debugStack[ev.debugStack.count - 1]
        try atStatement(id: top.id, line: top.line, depth: ev.debugStack.count)
    }

    /// Machine code reached a statement marker: `base` is the frame it is in.
    private func jitStatement(_ base: UInt, _ depth: Int) throws {
        guard let j = jit, let top = j.debugFrame(at: base) else { return }
        try atStatement(id: top.serial, line: top.line, depth: depth)
    }

    /// Decides whether to stop at a statement. `id` tells calls apart; `depth` counts the calls in progress.
    private func atStatement(id: Int, line: Int, depth: Int) throws {
        let sameAsBefore = id == lastFrame && line == lastLine
        lastFrame = id; lastLine = line

        var reason: DebugStopReason?
        pauseLock.lock()
        let asked = pauseRequested
        if asked { pauseRequested = false }
        pauseLock.unlock()

        if !started {
            started = true
            if stopOnEntry { reason = .entry }
        }
        if reason == nil, asked { reason = .pauseRequest }
        if reason == nil, !sameAsBefore {
            switch mode {
            case .run: break
            case .stepIn: reason = .step
            case .stepOver(let d): if depth <= d { reason = .step }
            case .stepOut(let d): if depth < d { reason = .step }
            }
            if reason == nil, breakpoints.contains(line) { reason = .breakpoint }
        }
        guard let why = reason else { return }

        pauseCount += 1
        let command = onPause(snapshot(why))
        switch command {
        case .resume: mode = .run
        case .stepIn: mode = .stepIn
        case .stepOver: mode = .stepOver(depth)
        case .stepOut: mode = .stepOut(depth)
        case .stop:
            stopRequested = true
            throw Trap.internalError("stopped by the debugger")
        }
    }

    // MARK: reading the stopped program

    private func variables(of frame: IREvaluator.DebugFrame) -> [DebugVariable] {
        guard frame.site >= 0, frame.site < build.module.debugSites.count else { return [] }
        let site = build.module.debugSites[frame.site]
        var out: [DebugVariable] = []
        for (info, reg) in zip(site, frame.args) {
            out.append(variable(info.name, info.type, frame.regs[reg]))
        }
        return out
    }

    private func variable(_ name: String, _ type: Type, _ word: UInt64) -> DebugVariable {
        codec.arrayLimit = arrayDisplayLimit
        codec.depthLimit = depthDisplayLimit
        codec.truncated = false
        let v = codec.read(word, type)
        return DebugVariable(name: name, type: "\(type)", value: v, text: v.text, truncated: codec.truncated)
    }

    private func variables(of frame: JITDebugFrame, _ j: JITBackend) -> [DebugVariable] {
        guard frame.site >= 0, frame.site < build.module.debugSites.count else { return [] }
        let site = build.module.debugSites[frame.site]
        return zip(site, j.debugValues(frame)).map { variable($0.name, $0.type, $1) }
    }

    private func snapshot(_ reason: DebugStopReason) -> DebugPause {
        var frames: [DebugStackFrame] = []
        var topLine = 0
        if let j = jit {
            let live = j.debugFrames()
            topLine = live.last?.line ?? 0
            for f in live.reversed() {
                let name = j.module.functions[f.fn].name
                if name.hasPrefix("__") { continue }
                frames.append(DebugStackFrame(function: name, line: f.line, variables: variables(of: f, j)))
            }
        } else {
            topLine = ev.debugStack.last?.line ?? 0
            for f in ev.debugStack.reversed() {
                let name = ev.module.functions[f.fn].name
                if name.hasPrefix("__") { continue }     // the wrapper that initialises globals is not the user's code
                frames.append(DebugStackFrame(function: name, line: f.line, variables: variables(of: f)))
            }
        }
        var globals: [DebugVariable] = []
        for g in build.globals {
            guard let slot = build.lowerer.globalIndex[g.name], slot < ev.globalReady.count, ev.globalReady[slot] else { continue }
            globals.append(variable(g.name, g.type, ev.globalSlots[slot]))
        }
        return DebugPause(reason: reason, line: topLine, frames: frames, globals: globals, output: ev.output)
    }
}
