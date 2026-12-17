import Foundation

// "Run": compile the program with the optimiser, run `main` as machine code, and report what it printed and
// returned. This runs inside the worker process, so a program that crashes or never ends cannot take the editor
// with it. Programs the JIT cannot handle yet run on the IR evaluator instead, with the same results.

/// The answer to a run request: compile errors come back as `.started` (like a failed start), a finished
/// or trapped run as `.debugDone`.
func runProgramCompiled(_ source: String, outputLimit: Int) -> WorkerResponse {
    let parsed = parseSource(SourceFile(source))
    let prog = typeCheck(parsed)
    let diags = (parsed.diagnostics + prog.diagnostics).sorted { $0.range.start < $1.range.start }
    func failure(_ messages: [String], _ ranges: [[Int]] = []) -> WorkerResponse {
        var w = SwapReportWire()
        w.errors = messages
        w.errorRanges = ranges
        return .started(w)
    }
    if !diags.isEmpty { return failure(diags.map { $0.message }, diags.map { [$0.range.start, $0.range.end] }) }
    guard let main = prog.fns["main"], main.decl != nil else { return failure(["there is no main function to run"]) }
    guard main.params.isEmpty else { return failure(["main takes no arguments"]) }

    let lowerer = Lowerer(prog)
    let module: IRModule
    do { module = optimize(try lowerer.lower(entry: "main")) } catch { return failure(["\(error)"]) }
    let problems = verifyIR(module)
    if let p = problems.first { return failure(["internal error: \(p)"]) }

    let t0 = DispatchTime.now().uptimeNanoseconds
    let result: IREvalResult
    let render: (UInt64) -> String
    do {
        if jitSupports(module) {
            let j = try JITBackend(module: module)
            result = j.run(module.entry)
            render = { j.ev.render($0, main.ret, prog) }
        } else {
            let e = IREvaluator(module: module, stepBudget: 4_000_000_000)
            result = e.run(module.entry)
            render = { e.render($0, main.ret, prog) }
        }
    } catch {
        return failure(["\(error)"])
    }
    var out = DebugOutcomeWire()
    out.output = cutOutput(result.output, outputLimit)
    if let trap = result.trap {
        out.trap = "\(trap)"
    } else {
        out.finished = true
        if let w = result.value, main.ret != .unit { out.value = render(w) } else { out.value = "()" }
    }
    out.microseconds = (DispatchTime.now().uptimeNanoseconds - t0) / 1000
    return .debugDone(out)
}
