import Foundation

// How the debugger's state crosses the pipe between the worker and the editor.
//
// The conversation stays strictly request, then reply:
//   editor: debugStart            worker: debugPaused (stopped at a breakpoint or step) or debugDone
//   editor: debugCommand(...)     worker: debugPaused or debugDone
// While the program is stopped no reply is owed, so the editor's watchdog has nothing to time out.

extension DebugCommand {
    var code: UInt8 {
        switch self { case .resume: return 0; case .stepIn: return 1; case .stepOver: return 2; case .stepOut: return 3; case .stop: return 4 }
    }
    init?(code: UInt8) {
        switch code {
        case 0: self = .resume
        case 1: self = .stepIn
        case 2: self = .stepOver
        case 3: self = .stepOut
        case 4: self = .stop
        default: return nil
        }
    }
}

extension DebugStopReason {
    var code: UInt8 {
        switch self { case .entry: return 0; case .breakpoint: return 1; case .step: return 2; case .pauseRequest: return 3 }
    }
    init?(code: UInt8) {
        switch code {
        case 0: self = .entry
        case 1: self = .breakpoint
        case 2: self = .step
        case 3: self = .pauseRequest
        default: return nil
        }
    }
}

/// How a debug run ended, as the editor sees it.
struct DebugOutcomeWire: Equatable {
    var finished = false
    var stopped = false
    var value: String?
    var trap: String?
    var output = ""
    var pauses = 0
    var frames = 0
    var microseconds: UInt64 = 0   // time spent running (plain runs)

    init() {}
    init(_ o: DebugOutcome, outputLimit: Int) {
        finished = o.finished; stopped = o.stopped; value = o.value; trap = o.trap.map { "\($0)" }
        output = cutOutput(o.output, outputLimit)
        pauses = o.pauses; frames = o.frames
    }
}

/// Keeps the end of `s` (the most recent output) if it is longer than `limit` bytes.
func cutOutput(_ s: String, _ limit: Int) -> String {
    if s.utf8.count <= limit { return s }
    return "[earlier output cut]\n" + String(decoding: Array(s.utf8.suffix(limit)), as: UTF8.self)
}

extension StateWriter {
    mutating func debugVariable(_ v: DebugVariable) {
        string(v.name); string(v.type); value(v.value); string(v.text); u8(v.truncated ? 1 : 0)
    }
    mutating func debugVariables(_ vs: [DebugVariable]) { u32(vs.count); for v in vs { debugVariable(v) } }

    mutating func debugPause(_ p: DebugPause) {
        u8(p.reason.code); u32(p.line)
        u32(p.frames.count)
        for f in p.frames { string(f.function); u32(f.line); debugVariables(f.variables) }
        debugVariables(p.globals)
        string(p.output)
    }

    mutating func debugOutcome(_ o: DebugOutcomeWire) {
        u8((o.finished ? 1 : 0) | (o.stopped ? 2 : 0))
        if let v = o.value { u8(1); string(v) } else { u8(0) }
        if let t = o.trap { u8(1); string(t) } else { u8(0) }
        string(o.output); u32(o.pauses); u32(o.frames); u64(o.microseconds)
    }

    mutating func ints(_ xs: [Int]) { u32(xs.count); for x in xs { u32(x) } }
}

extension StateReader {
    mutating func debugVariable() -> DebugVariable {
        let name = string(), type = string()
        let v = value()
        let text = string()
        return DebugVariable(name: name, type: type, value: v, text: text, truncated: u8() == 1)
    }
    mutating func debugVariables() -> [DebugVariable] {
        let n = u32()
        var out: [DebugVariable] = []
        for _ in 0..<min(n, 100_000) where !failed { out.append(debugVariable()) }
        return out
    }

    mutating func debugPause() -> DebugPause? {
        guard let reason = DebugStopReason(code: u8()) else { return nil }
        let line = u32()
        let nf = u32()
        var frames: [DebugStackFrame] = []
        for _ in 0..<min(nf, 100_000) where !failed {
            let fn = string(), l = u32()
            frames.append(DebugStackFrame(function: fn, line: l, variables: debugVariables()))
        }
        let globals = debugVariables()
        let out = string()
        return failed ? nil : DebugPause(reason: reason, line: line, frames: frames, globals: globals, output: out)
    }

    mutating func debugOutcome() -> DebugOutcomeWire {
        var o = DebugOutcomeWire()
        let flags = u8()
        o.finished = flags & 1 != 0; o.stopped = flags & 2 != 0
        if u8() == 1 { o.value = string() }
        if u8() == 1 { o.trap = string() }
        o.output = string(); o.pauses = u32(); o.frames = u32(); o.microseconds = u64()
        return o
    }

    mutating func ints() -> [Int] {
        let n = u32()
        var out: [Int] = []
        for _ in 0..<min(n, 100_000) where !failed { out.append(u32()) }
        return out
    }
}
