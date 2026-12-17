import Foundation

/// Collects what a session reports, safely across threads.
private final class Recorder {
    private let lock = NSLock()
    private var _states: [SessionState] = []
    private var _statuses: [String] = []
    private var _output = ""
    private var _problems: [[Problem]] = []
    private var _pauses: [DebugPause?] = []
    private var _frames = 0
    private var _lastFrame: ShaderImage?

    var states: [SessionState] { lock.lock(); defer { lock.unlock() }; return _states }
    var status: String { lock.lock(); defer { lock.unlock() }; return _statuses.last ?? "" }
    var statuses: [String] { lock.lock(); defer { lock.unlock() }; return _statuses }
    var output: String { lock.lock(); defer { lock.unlock() }; return _output }
    var problems: [[Problem]] { lock.lock(); defer { lock.unlock() }; return _problems }
    var pauses: [DebugPause?] { lock.lock(); defer { lock.unlock() }; return _pauses }
    var frames: Int { lock.lock(); defer { lock.unlock() }; return _frames }
    var lastFrame: ShaderImage? { lock.lock(); defer { lock.unlock() }; return _lastFrame }

    func attach(_ s: SessionController) {
        s.onState = { [self] in lock.lock(); _states.append($0); lock.unlock() }
        s.onStatus = { [self] in lock.lock(); _statuses.append($0); lock.unlock() }
        s.onOutputSet = { [self] in lock.lock(); _output = $0; lock.unlock() }
        s.onOutputAppend = { [self] in lock.lock(); _output += $0; lock.unlock() }
        s.onProblems = { [self] in lock.lock(); _problems.append($0); lock.unlock() }
        s.onPause = { [self] in lock.lock(); _pauses.append($0); lock.unlock() }
        s.onShaderFrame = { [self] img, _ in lock.lock(); _frames += 1; _lastFrame = img; lock.unlock() }
    }

    func clear() {
        lock.lock(); _states = []; _statuses = []; _output = ""; _problems = []; _pauses = []; _frames = 0; _lastFrame = nil; lock.unlock()
    }
}

private func waitFor(_ seconds: Double = 15, _ cond: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if cond() { return true }; Thread.sleep(forTimeInterval: 0.02) }
    return cond()
}

func appSessionTests(_ t: TestRunner) {
    let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let q = DispatchQueue(label: "test.session.callbacks")
    func make() -> (SessionController, Recorder) {
        let s = SessionController(executable: exe, callbackQueue: q)
        let r = Recorder()
        r.attach(s)
        return (s, r)
    }

    t.test("app.session.runProgram") {
        let (s, r) = make()
        q.sync { s.run(source: forgeSamples[0].source) }
        t.check(waitFor { r.states.last == .idle && r.states.contains(.running) }, "the run finished: \(r.states)")
        t.check(r.output.hasPrefix("Fibonacci numbers\n0\n1\n1\n2\n3\n5\n8\n13\n21\n34\n"), r.output.debugDescription)
        t.check(r.status.hasPrefix("Finished in") && r.status.contains("6765"), r.status)
        // a trap is reported with what was printed before it
        r.clear()
        q.sync { s.run(source: "fn main() -> Int { print(\"x\")\n let z = 0\n return 1 / z }\n") }
        t.check(waitFor { r.states.last == .idle && !r.output.isEmpty }, "trap run finished")
        t.check(r.output.hasPrefix("x\nThe program stopped:") && r.status == "Stopped by an error", "\(r.output.debugDescription) / \(r.status)")
        s.stopAndWait()
    }

    t.test("app.session.compileErrorsAreReported") {
        let (s, r) = make()
        let src = "fn main() -> Int {\n    let x: Int = \"no\"\n    x\n}\n"
        q.sync { s.run(source: src) }
        t.check(waitFor { r.problems.contains { !$0.isEmpty } }, "problems reported")
        let ps = r.problems.last(where: { !$0.isEmpty }) ?? []
        t.check(ps.first?.range != nil && (ps.first?.range?.lowerBound ?? 0) > 18, "points at line 2")
        t.check(r.output.hasPrefix("line 2, column"), r.output.debugDescription)
        t.check(r.status.contains("problem"), r.status)
        t.check(waitFor { r.states.last == .idle })
        q.sync { s.runAutomatically(source: "fn helper() {}\n") }
        t.check(r.status.contains("nothing to run"), r.status)
        s.stopAndWait()
    }

    t.test("app.session.stopEndsARunawayProgram") {
        let (s, r) = make()
        q.sync { s.run(source: "fn main() { while true { } }\n") }
        t.check(waitFor { r.states.contains(.running) })
        Thread.sleep(forTimeInterval: 0.4)
        let t0 = Date()
        q.sync { s.stop() }
        t.check(r.states.last == .idle, "idle straight away")
        s.stopAndWait()
        t.check(Date().timeIntervalSince(t0) < 3, "the worker was killed, not waited for")
    }

    t.test("app.session.liveProgramRunsAndUpdates") {
        let (s, r) = make()
        q.sync { s.startLive(source: forgeSamples[2].source) }
        t.check(waitFor(20) { r.output.contains("60\n") }, "frames run: \(r.output.debugDescription) \(r.statuses)")
        let edited = forgeSamples[2].source.replacingOccurrences(of: "print(ticks)", with: "print(ticks + 1000000)")
        q.sync { s.sourceChanged(edited) }
        t.check(waitFor(20) { r.output.contains("1000120\n") || r.output.contains("1000180\n") }, "new code took over, state kept: \(r.output.debugDescription)")
        t.check(r.statuses.contains { $0.hasPrefix("Updated") && $0.contains("kept ticks") }, "\(r.statuses)")
        // an edit that does not compile leaves the program running
        q.sync { s.sourceChanged("var ticks = 0\nfn frame(t: Float) { ticks += \"x\" }\n") }
        t.check(waitFor { r.status.hasPrefix("Not updated") }, r.status)
        let before = r.output.count
        t.check(waitFor { r.output.count > before }, "still running the last good code")
        q.sync { s.stop() }
        s.stopAndWait()
        t.check(r.states.last == .idle)
    }

    t.test("app.session.shaderPreview") {
        let (s, r) = make()
        s.shaderSize = (64, 48)
        q.sync { s.startShader(source: forgeSamples[3].source) }
        if !waitFor(10, { r.states.contains(.shader) }) {
            t.check(r.status.contains("GPU") || r.status.contains("problem"), "no GPU here: \(r.status)")
            s.stopAndWait(); return
        }
        t.check(waitFor { r.frames >= 3 }, "frames arrive")
        t.check(r.lastFrame?.width == 64 && r.lastFrame?.height == 48)
        let colours = Set((r.lastFrame?.pixels ?? []).map { $0 })
        t.check(colours.count > 20, "the picture has content")
        // a shader the GPU cannot take is explained, and the old picture stays
        let bad = "fn shade(x: Float, y: Float, t: Float) -> Vec4 {\n    let a = [1.0]\n    Vec4(r: a[0], g: x, b: y, a: 1.0)\n}\n"
        q.sync { s.sourceChanged(bad) }
        t.check(waitFor { r.status.hasPrefix("Not updated") }, r.status)
        t.check(r.output.contains("arrays are not available"), r.output.debugDescription)
        let n = r.frames
        t.check(waitFor { r.frames > n + 1 }, "the picture keeps moving")
        q.sync { s.stop() }
        s.stopAndWait()
    }

    t.test("app.session.debugging") {
        let (s, r) = make()
        let src = forgeSamples[1].source
        q.sync { s.debug(source: src, breakpoints: [7], stopOnEntry: false) }
        t.check(waitFor { r.states.last == .paused }, "stopped at the breakpoint: \(r.states) \(r.status) \(r.output.debugDescription)")
        guard let p = r.pauses.compactMap({ $0 }).last else { t.check(false, "no pause"); s.stopAndWait(); return }
        t.check(p.line == 7 && p.frames.first?.function == "collatz" && r.status.contains("breakpoint"), "\(p.line) \(r.status)")
        t.check(p.frames.first?.variables.contains { $0.name == "x" } == true)
        q.sync { s.command(.stepOver, breakpoints: [7]) }
        t.check(waitFor { r.states.last == .paused && r.pauses.compactMap({ $0 }).count >= 2 }, "stepped")
        t.check(r.pauses.compactMap({ $0 }).last?.line != 7 || r.status.hasPrefix("Stopped at a breakpoint") || r.status.hasPrefix("Stepped"), r.status)
        q.sync { s.command(.resume, breakpoints: []) }
        t.check(waitFor { r.states.last == .idle }, "ran to the end")
        t.check(r.status.hasPrefix("Finished") && r.output.hasSuffix("111\n"), "\(r.status) \(r.output.debugDescription)")
        t.check(r.pauses.last == .some(nil), "the pause display is cleared")
        // commands do nothing when nothing is stopped
        q.sync { s.command(.stepIn, breakpoints: []) }
        t.check(r.states.last == .idle)
        // stopping while stopped ends the session
        q.sync { s.debug(source: src, breakpoints: [], stopOnEntry: true) }
        t.check(waitFor { r.states.last == .paused }, "stopped at the start")
        q.sync { s.command(.stop, breakpoints: []) }
        t.check(r.states.last == .idle && r.status == "Stopped.")
        // shaders cannot be debugged
        r.clear()
        q.sync { s.debug(source: forgeSamples[3].source, breakpoints: [], stopOnEntry: true) }
        t.check(r.status.contains("can't be stepped"), r.status)
        s.stopAndWait()
    }
}
