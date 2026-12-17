import Foundation

// Messages between the editor and the worker process.
//
// Every message is a length prefix (4 bytes, little endian) followed by that many payload bytes. The payload starts
// with a tag byte. The conversation is strictly request, then reply: the worker never writes unless it was asked,
// and the editor never writes while it waits for a reply, so two full pipes can never block each other.

extension StateWriter {
    mutating func blob(_ b: [UInt8]) { u32(b.count); append(b) }
    mutating func strings(_ s: [String]) { u32(s.count); for x in s { string(x) } }
}

extension StateReader {
    mutating func blob() -> [UInt8] {
        let n = u32()
        return take(n)
    }
    mutating func strings() -> [String] {
        let n = u32()
        var out: [String] = []
        for _ in 0..<min(n, 10_000) where !failed { out.append(string()) }
        return out
    }
}

let workerMaxMessage = 256 << 20

enum WorkerRequest: Equatable {
    case start(source: String, snapshot: [UInt8]?)
    case swap(source: String)
    case frame(t: Double)
    case snapshot
    case quit
    /// Only honoured when the worker runs with FORGE_WORKER_TEST set: lets the isolation tests misbehave on purpose.
    case misbehave(kind: UInt8)
    /// Runs a program under the debugger (see DebugProtocol.swift). `live` runs `frames` frames of `frame(t)`.
    case debugStart(source: String, live: Bool, frames: Int, dt: Double, breakpoints: [Int], stopOnEntry: Bool)
    /// What to do next while the program is stopped, with the breakpoints as they are now.
    case debugCommand(command: UInt8, breakpoints: [Int])
    /// Compiles the program with the optimiser and runs `main` as machine code (see RunProgram.swift).
    case run(source: String)

    func encoded() -> [UInt8] {
        var w = StateWriter()
        switch self {
        case .debugStart(let s, let live, let frames, let dt, let bps, let entry):
            w.u8(7); w.string(s); w.u8(live ? 1 : 0); w.u32(frames); w.u64(dt.bitPattern); w.ints(bps); w.u8(entry ? 1 : 0)
        case .debugCommand(let c, let bps): w.u8(8); w.u8(c); w.ints(bps)
        case .run(let s): w.u8(9); w.string(s)
        case .start(let s, let snap):
            w.u8(1); w.string(s)
            if let snap = snap { w.u8(1); w.blob(snap) } else { w.u8(0) }
        case .swap(let s): w.u8(2); w.string(s)
        case .frame(let t): w.u8(3); w.u64(t.bitPattern)
        case .snapshot: w.u8(4)
        case .quit: w.u8(5)
        case .misbehave(let k): w.u8(6); w.u8(k)
        }
        return w.bytes
    }

    static func decode(_ b: [UInt8]) -> WorkerRequest? {
        var r = StateReader(b)
        let req: WorkerRequest
        switch r.u8() {
        case 1:
            let s = r.string()
            req = .start(source: s, snapshot: r.u8() == 1 ? r.blob() : nil)
        case 2: req = .swap(source: r.string())
        case 3: req = .frame(t: Double(bitPattern: r.u64()))
        case 4: req = .snapshot
        case 5: req = .quit
        case 6: req = .misbehave(kind: r.u8())
        case 7:
            let s = r.string(), live = r.u8() == 1, frames = r.u32(), dt = Double(bitPattern: r.u64())
            let bps = r.ints()
            req = .debugStart(source: s, live: live, frames: frames, dt: dt, breakpoints: bps, stopOnEntry: r.u8() == 1)
        case 8:
            let c = r.u8()
            req = .debugCommand(command: c, breakpoints: r.ints())
        case 9: req = .run(source: r.string())
        default: return nil
        }
        return r.failed || !r.atEnd ? nil : req
    }
}

struct WorkerFrameResult: Equatable {
    var trap: String?
    var output: String
    var microseconds: UInt64
}

enum WorkerResponse: Equatable {
    /// The program started (or was swapped). `report.applied` tells whether it took effect.
    case started(SwapReportWire)
    case swapped(SwapReportWire)
    case frameDone(WorkerFrameResult)
    case snapshot([UInt8])
    case error(String)
    case bye
    /// The program under the debugger stopped here and waits for a command.
    case debugPaused(DebugPause)
    /// The program under the debugger ended (or was stopped).
    case debugDone(DebugOutcomeWire)

    func encoded() -> [UInt8] {
        var w = StateWriter()
        switch self {
        case .debugPaused(let p): w.u8(7); w.debugPause(p)
        case .debugDone(let o): w.u8(8); w.debugOutcome(o)
        case .started(let r): w.u8(1); r.write(&w)
        case .swapped(let r): w.u8(2); r.write(&w)
        case .frameDone(let f):
            w.u8(3)
            if let t = f.trap { w.u8(1); w.string(t) } else { w.u8(0) }
            w.string(f.output); w.u64(f.microseconds)
        case .snapshot(let b): w.u8(4); w.blob(b)
        case .error(let m): w.u8(5); w.string(m)
        case .bye: w.u8(6)
        }
        return w.bytes
    }

    static func decode(_ b: [UInt8]) -> WorkerResponse? {
        var r = StateReader(b)
        let resp: WorkerResponse
        switch r.u8() {
        case 1: resp = .started(SwapReportWire.read(&r))
        case 2: resp = .swapped(SwapReportWire.read(&r))
        case 3:
            let trap: String? = r.u8() == 1 ? r.string() : nil
            let out = r.string()
            resp = .frameDone(WorkerFrameResult(trap: trap, output: out, microseconds: r.u64()))
        case 4: resp = .snapshot(r.blob())
        case 5: resp = .error(r.string())
        case 6: resp = .bye
        case 7:
            guard let p = r.debugPause() else { return nil }
            resp = .debugPaused(p)
        case 8: resp = .debugDone(r.debugOutcome())
        default: return nil
        }
        return r.failed || !r.atEnd ? nil : resp
    }
}

/// A `SwapReport` as it travels between processes: diagnostics keep their position and text.
struct SwapReportWire: Equatable {
    var applied = false
    var errors: [String] = []
    var errorRanges: [[Int]] = []     // start, end per error (empty when unknown)
    var kept: [String] = []
    var reinitialised: [String] = []
    var dropped: [String] = []

    init() {}
    init(_ r: SwapReport) {
        applied = r.applied
        errors = r.errors
        errorRanges = r.diagnostics.map { [$0.range.start, $0.range.end] }
        kept = r.kept; reinitialised = r.reinitialised; dropped = r.dropped
    }

    func write(_ w: inout StateWriter) {
        w.u8(applied ? 1 : 0)
        w.strings(errors)
        w.u32(errorRanges.count)
        for r in errorRanges { w.u32(r[0]); w.u32(r[1]) }
        w.strings(kept); w.strings(reinitialised); w.strings(dropped)
    }

    static func read(_ r: inout StateReader) -> SwapReportWire {
        var x = SwapReportWire()
        x.applied = r.u8() == 1
        x.errors = r.strings()
        let n = r.u32()
        for _ in 0..<min(n, 10_000) where !r.failed { let s = r.u32(); x.errorRanges.append([s, r.u32()]) }
        x.kept = r.strings(); x.reinitialised = r.strings(); x.dropped = r.strings()
        return x
    }
}

// MARK: framing on file descriptors

enum FrameReadResult: Equatable {
    case message([UInt8])
    case timeout
    case closed
    case tooLarge
}

/// Writes all bytes, retrying on short writes and interrupts. False if the other end is gone.
func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var off = 0
    while off < bytes.count {
        let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + off, bytes.count - off) }
        if n < 0 { if errno == EINTR { continue }; return false }
        if n == 0 { return false }
        off += n
    }
    return true
}

func writeMessage(_ fd: Int32, _ payload: [UInt8]) -> Bool {
    var head: [UInt8] = []
    for i in 0..<4 { head.append(UInt8((payload.count >> (8 * i)) & 0xFF)) }
    return writeAll(fd, head + payload)
}

/// Reads exactly `n` bytes, giving up at `deadline` (nil waits forever).
private func readExactly(_ fd: Int32, _ n: Int, deadline: Date?) -> (bytes: [UInt8], status: FrameReadResult?) {
    var buf = [UInt8](repeating: 0, count: n)
    var got = 0
    while got < n {
        if let d = deadline {
            let ms = Int32(max(0, min(Double(Int32.max), d.timeIntervalSinceNow * 1000)))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = poll(&pfd, 1, ms)
            if r < 0 { if errno == EINTR { continue }; return ([], .closed) }
            if r == 0 { return ([], .timeout) }
        }
        let k = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, n - got) }
        if k < 0 { if errno == EINTR { continue }; return ([], .closed) }
        if k == 0 { return ([], .closed) }
        got += k
    }
    return (buf, nil)
}

func readMessage(_ fd: Int32, timeout: TimeInterval?) -> FrameReadResult {
    let deadline = timeout.map { Date(timeIntervalSinceNow: $0) }
    let (head, s1) = readExactly(fd, 4, deadline: deadline)
    if let s = s1 { return s }
    var len = 0
    for i in 0..<4 { len |= Int(head[i]) << (8 * i) }
    if len > workerMaxMessage { return .tooLarge }
    if len == 0 { return .message([]) }
    let (body, s2) = readExactly(fd, len, deadline: deadline)
    if let s = s2 { return s }
    return .message(body)
}
