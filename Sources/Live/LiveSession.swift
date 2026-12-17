import Foundation

// A live program running on the JIT: compile, run `frame` repeatedly, snapshot the state, and replace the code
// between two frames while the globals keep their values (SPEC section 8).
//
// This is the engine inside the worker process. It has no protocol or process handling of its own, so it can be
// tested directly.

struct LiveCompileError: Error, CustomStringConvertible {
    var diagnostics: [Diagnostic]
    var messages: [String] { diagnostics.map { $0.message } }
    var description: String { messages.joined(separator: "; ") }
    init(_ diagnostics: [Diagnostic]) { self.diagnostics = diagnostics }
    init(_ message: String) { diagnostics = [Diagnostic(range: .none, message: message)] }
}

/// One compiled version of a live program.
struct LiveBuild {
    let prog: CheckedProgram
    let lowerer: Lowerer
    let module: IRModule
    let globals: [(name: String, type: Type)]
}

func compileLive(_ source: String) throws -> LiveBuild {
    let parsed = parseSource(SourceFile(source))
    let prog = typeCheck(parsed)
    let diags = (parsed.diagnostics + prog.diagnostics).sorted { $0.range.start < $1.range.start }
    if !diags.isEmpty { throw LiveCompileError(diags) }
    let lowerer = Lowerer(prog)
    let raw: IRModule
    do { raw = try lowerer.lowerLive() } catch { throw LiveCompileError("\(error)") }
    let module = optimize(raw)
    let problems = verifyIR(module)
    if !problems.isEmpty { throw LiveCompileError("internal error: \(problems[0])") }
    if module.layouts.count != raw.layouts.count { throw LiveCompileError("internal error: layouts changed during optimisation") }
    if !jitSupports(module) { throw LiveCompileError("this program uses something the JIT cannot run yet") }
    var globals: [(name: String, type: Type)] = []
    for item in prog.module.items {
        if case .global(let g) = item, let gi = prog.globals[g.name] { globals.append((g.name, gi.type)) }
    }
    return LiveBuild(prog: prog, lowerer: lowerer, module: module, globals: globals)
}

/// What a hot swap (or a restart from a snapshot) did to each global.
struct SwapReport {
    var applied = false
    var errors: [String] = []
    var diagnostics: [Diagnostic] = []
    var kept: [String] = []           // same name and type: value carried over
    var reinitialised: [String] = []  // new or retyped: initialiser ran
    var dropped: [String] = []        // no longer in the program
}

final class LiveSession {
    private(set) var build: LiveBuild
    private(set) var backend: JITBackend
    private(set) var codec: StateCodec
    /// Counts code versions: 1 for the first, plus one per successful swap.
    private(set) var generation = 1
    private(set) var frameCount = 0

    /// Compiles and starts a program. With `restore`, globals take their values from that snapshot where they fit.
    convenience init(source: String, restore: StateSnapshot? = nil) throws {
        try self.init(build: try compileLive(source), restore: restore)
    }

    /// What starting did to each global (all `reinitialised` unless a snapshot was restored).
    private(set) var startReport = SwapReport()

    init(build: LiveBuild, restore: StateSnapshot? = nil) throws {
        let (b, c, report) = try LiveSession.instantiate(build, restore: restore)
        self.build = build
        backend = b
        codec = c
        startReport = report
    }

    private static func instantiate(_ build: LiveBuild, restore: StateSnapshot?) throws -> (JITBackend, StateCodec, SwapReport) {
        let jit = try JITBackend(module: build.module)
        if build.module.functionIndex("__init_globals") != nil {
            let r = jit.run("__init_globals")
            if let t = r.trap { throw LiveCompileError("a global initialiser failed: \(t)") }
        }
        let codec = StateCodec(prog: build.prog, lowerer: build.lowerer, ev: jit.ev)
        var report = SwapReport()
        if let old = restore {
            let migrator = StateMigrator(prog: build.prog)
            for (i, g) in build.globals.enumerated() {
                if let ov = old[g.name], let mv = migrator.migrate(ov, to: g.type) {
                    do { try codec.setGlobal(i, mv, g.type); report.kept.append(g.name) }
                    catch { throw LiveCompileError("could not carry over \(g.name): \(error)") }
                } else {
                    report.reinitialised.append(g.name)
                }
            }
            report.dropped = old.globals.map { $0.name }.filter { n in !build.globals.contains { $0.name == n } }
        } else {
            report.reinitialised = build.globals.map { $0.name }
        }
        report.applied = true
        return (jit, codec, report)
    }

    var output: String { backend.output }

    /// Returns what the program printed since the last call.
    func takeOutput() -> String {
        let o = backend.output
        backend.output = ""
        return o
    }

    /// Runs one frame. Returns the trap if the program stopped with one.
    @discardableResult
    func runFrame(t: Double) -> Trap? {
        frameCount += 1
        return backend.run("frame", [t.bitPattern]).trap
    }

    func snapshot() -> StateSnapshot { codec.snapshot(build.globals) }

    /// Replaces the running code. Nothing changes unless the new code compiles and starts.
    @discardableResult
    func swap(to source: String) -> SwapReport {
        let new: LiveBuild
        do { new = try compileLive(source) }
        catch let e as LiveCompileError {
            return SwapReport(errors: e.messages, diagnostics: e.diagnostics)
        } catch {
            return SwapReport(errors: ["\(error)"])
        }
        return swap(to: new)
    }

    @discardableResult
    func swap(to new: LiveBuild) -> SwapReport {
        let state = snapshot()
        do {
            let (b, c, report) = try LiveSession.instantiate(new, restore: state)
            b.output = backend.output
            build = new
            backend = b
            codec = c
            generation += 1
            return report
        } catch {
            return SwapReport(errors: ["\(error)"])
        }
    }
}
