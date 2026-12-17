import Foundation

func runSelfTest() -> Bool {
    let runner = TestRunner()
    lexerTests(runner)
    parserTests(runner)
    checkerTests(runner)
    interpreterTests(runner)
    heapTests(runner)
    irTests(runner)
    irEvalTests(runner)
    lowerTests(runner)
    optTests(runner)
    encoderTests(runner)
    executeTests(runner)
    jitTests(runner)
    editorTests(runner)
    documentTests(runner)
    highlighterTests(runner)
    completionTests(runner)
    analyzerTests(runner)
    liveTests(runner)
    liveHostTests(runner)
    debuggerTestsOnBothEngines(runner)
    debuggerHostTests(runner)
    runHostTests(runner)
    debugRegressionTests(runner)
    debugCrossEngineTests(runner)
    inlineTests(runner)
    fuzzTests(runner)
    shaderTests(runner)
    appTests(runner)
    print("programs also run as machine code: \(jitPrograms)")
    return runner.report()
}

let args = CommandLine.arguments
if args.contains("--selftest") {
    // Deep-recursion tests need more than the 8 MB main-thread stack in unoptimised builds.
    exit(onBigStack { runSelfTest() } ? 0 : 1)
} else if args.count >= 2, args[1] == "--worker" {
    runWorker()
} else if args.count >= 2, args[1] == "--orphan-parent" {
    orphanParentForTest()
} else if args.count >= 3, args[1] == "--jit" {
    let (p, r) = interpretSource(args[2])
    guard r != nil, let mod = try? Lowerer(p).lower(entry: "main") else { print("compile error"); exit(1) }
    let m = args.count > 3 ? mod : optimize(mod)
    do {
        let j = try JITBackend(module: m)
        let res = j.run(m.entry)
        print(res.output, terminator: "")
        print(res.trap.map { "trap \($0)" } ?? "value \(res.value.map { Int64(bitPattern: $0) } ?? 0)")
    } catch { print("jit error: \(error)") }
} else if args.count >= 3, args[1] == "--bench" {
    let (p, r) = interpretSource(args[2], stepBudget: 1)
    guard r != nil, let mod = try? Lowerer(p).lower(entry: "main") else { print("compile error"); exit(1) }
    let m = optimize(mod)
    func clock(_ body: () -> String) -> (Double, String) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let s = body()
        return (Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6, s)
    }
    func show(_ r: IREvalResult) -> String { r.trap.map { "trap \($0)" } ?? "\(r.value.map { Int64(bitPattern: $0) } ?? 0)" }
    let ev = IREvaluator(module: m, stepBudget: 4_000_000_000)
    let skipEval = args.count >= 4 && args[3] == "jit"
    let (tEval, sEval) = skipEval ? (0.0, "skipped") : clock { show(ev.run(m.entry)) }
    var results: [(String, Double, String)] = [("IR evaluator", tEval, sEval)]
    for (label, on) in [("JIT, every value in memory", false), ("JIT, register allocation", true)] {
        jitRegisterAllocationEnabled = on
        guard let j = try? JITBackend(module: m) else { print("jit error"); exit(1) }
        let (t, s) = clock { show(j.run(m.entry)) }
        results.append((label, t, s))
    }
    jitRegisterAllocationEnabled = true
    for (label, t, s) in results { print(label.padding(toLength: 30, withPad: " ", startingAt: 0), String(format: "%9.1f ms", t), " result", s) }
} else if args.count >= 2, args[1] == "--editbench" {
    runEditorBench(lines: args.count > 2 ? Int(args[2]) ?? 100_000 : 100_000)
} else if args.count >= 3, args[1] == "--run" {
    let (p, r) = interpretSource(args[2])
    if let r = r {
        print(r.output, terminator: "")
        print(r.trap.map { "trap \($0)" } ?? (r.value?.show(p) ?? "?"))
    } else {
        print("compile errors: \(p.diagnostics.map { $0.message })")
    }
} else if args.count >= 3, args[1] == "--parse" || args[1] == "--check" {
    let m = parseSource(SourceFile(args[2]))
    print("parsed: \(m.items.count) items, \(m.diagnostics.count) diagnostics")
    print(ASTPrinter.module(m))
    if args[1] == "--check" {
        let p = typeCheck(m)
        print("checked: \(p.diagnostics.map { $0.message })")
    }
} else {
    // No command: open the editor. Anything that is not a flag is a file to open (macOS adds flags of its own).
    runApp(files: Array(args.dropFirst()).filter { !$0.hasPrefix("-") })
}
