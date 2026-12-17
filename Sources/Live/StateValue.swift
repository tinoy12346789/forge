import Foundation

// The program state of a live program, as plain values that do not depend on any heap.
//
// A snapshot is what the editor keeps so it can restart a worker, and what hot swap carries from the old code to
// the new code. Values are tagged by shape, not by address, so they survive a change of layouts.

struct StateField: Equatable {
    var name: String
    var value: StateValue
}

indirect enum StateValue: Equatable {
    case unit
    case int(Int64)
    case float(Double)
    case bool(Bool)
    case string(String)
    case array([StateValue])
    case tuple([StateValue])
    case structure(name: String, fields: [StateField])
    case enumCase(enumName: String, caseName: String, payload: [StateValue])
    /// A closure: it cannot be saved, so a global that holds one is always initialised again.
    case opaque

    /// Equality that treats NaN as equal to NaN (state comparison in tests, not language equality).
    static func == (a: StateValue, b: StateValue) -> Bool {
        switch (a, b) {
        case (.unit, .unit), (.opaque, .opaque): return true
        case (.int(let x), .int(let y)): return x == y
        case (.float(let x), .float(let y)): return x.bitPattern == y.bitPattern || x == y
        case (.bool(let x), .bool(let y)): return x == y
        case (.string(let x), .string(let y)): return x == y
        case (.array(let x), .array(let y)): return x == y
        case (.tuple(let x), .tuple(let y)): return x == y
        case (.structure(let n1, let f1), .structure(let n2, let f2)): return n1 == n2 && f1 == f2
        case (.enumCase(let e1, let c1, let p1), .enumCase(let e2, let c2, let p2)): return e1 == e2 && c1 == c2 && p1 == p2
        default: return false
        }
    }

    var containsOpaque: Bool {
        switch self {
        case .opaque: return true
        case .array(let xs), .tuple(let xs): return xs.contains { $0.containsOpaque }
        case .structure(_, let fs): return fs.contains { $0.value.containsOpaque }
        case .enumCase(_, _, let p): return p.contains { $0.containsOpaque }
        default: return false
        }
    }

    /// A short readable form, used in the editor's state panel and in test messages.
    var text: String {
        switch self {
        case .unit: return "()"
        case .int(let v): return "\(v)"
        case .float(let v): return formatFloat(v)
        case .bool(let v): return v ? "true" : "false"
        case .string(let s): return "\"\(s)\""
        case .array(let xs): return "[" + xs.map { $0.text }.joined(separator: ", ") + "]"
        case .tuple(let xs): return "(" + xs.map { $0.text }.joined(separator: ", ") + ")"
        case .structure(let n, let fs): return n + "(" + fs.map { "\($0.name): \($0.value.text)" }.joined(separator: ", ") + ")"
        case .enumCase(_, let c, let p): return p.isEmpty ? c : c + "(" + p.map { $0.text }.joined(separator: ", ") + ")"
        case .opaque: return "<closure>"
        }
    }
}

/// All globals of a live program, in declaration order.
struct StateSnapshot: Equatable {
    var globals: [(name: String, value: StateValue)] = []

    static func == (a: StateSnapshot, b: StateSnapshot) -> Bool {
        a.globals.count == b.globals.count && zip(a.globals, b.globals).allSatisfy { $0.name == $1.name && $0.value == $1.value }
    }

    subscript(name: String) -> StateValue? { globals.first { $0.name == name }?.value }
}

// MARK: - binary form (sent between the editor and the worker, and kept for restarts)

struct StateWriter {
    private(set) var bytes: [UInt8] = []

    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func append(_ b: [UInt8]) { bytes.append(contentsOf: b) }
    mutating func u32(_ v: Int) {
        for i in 0..<4 { bytes.append(UInt8((v >> (8 * i)) & 0xFF)) }
    }
    mutating func u64(_ v: UInt64) {
        for i in 0..<8 { bytes.append(UInt8((v >> (UInt64(8) * UInt64(i))) & 0xFF)) }
    }
    mutating func string(_ s: String) {
        let u = Array(s.utf8)
        u32(u.count)
        bytes.append(contentsOf: u)
    }

    mutating func value(_ v: StateValue) {
        switch v {
        case .unit: u8(0)
        case .int(let x): u8(1); u64(UInt64(bitPattern: x))
        case .float(let x): u8(2); u64(x.bitPattern)
        case .bool(let x): u8(3); u8(x ? 1 : 0)
        case .string(let s): u8(4); string(s)
        case .array(let xs): u8(5); u32(xs.count); for x in xs { value(x) }
        case .tuple(let xs): u8(6); u32(xs.count); for x in xs { value(x) }
        case .structure(let n, let fs):
            u8(7); string(n); u32(fs.count)
            for f in fs { string(f.name); value(f.value) }
        case .enumCase(let e, let c, let p):
            u8(8); string(e); string(c); u32(p.count); for x in p { value(x) }
        case .opaque: u8(9)
        }
    }

    mutating func snapshot(_ s: StateSnapshot) {
        u32(s.globals.count)
        for g in s.globals { string(g.name); value(g.value) }
    }
}

struct StateReader {
    let bytes: [UInt8]
    private(set) var pos = 0
    private(set) var failed = false

    init(_ b: [UInt8]) { bytes = b }

    var atEnd: Bool { pos >= bytes.count }

    private mutating func need(_ n: Int) -> Bool {
        if failed || n < 0 || pos + n > bytes.count { failed = true; return false }
        return true
    }
    /// The next `n` bytes, or nothing (and a failed reader) if fewer are left.
    mutating func take(_ n: Int) -> [UInt8] {
        guard need(n) else { return [] }
        pos += n
        return Array(bytes[(pos - n)..<pos])
    }
    mutating func u8() -> UInt8 {
        guard need(1) else { return 0 }
        pos += 1
        return bytes[pos - 1]
    }
    mutating func u32() -> Int {
        guard need(4) else { return 0 }
        var v = 0
        for i in 0..<4 { v |= Int(bytes[pos + i]) << (8 * i) }
        pos += 4
        return v
    }
    mutating func u64() -> UInt64 {
        guard need(8) else { return 0 }
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(bytes[pos + i]) << (UInt64(8) * UInt64(i)) }
        pos += 8
        return v
    }
    mutating func string() -> String {
        let n = u32()
        guard need(n) else { return "" }
        let s = String(decoding: bytes[pos..<pos + n], as: UTF8.self)
        pos += n
        return s
    }

    /// A count that cannot be larger than what is left in the input (guards against hostile lengths).
    private mutating func count() -> Int {
        let n = u32()
        if n > bytes.count - pos { failed = true; return 0 }
        return n
    }

    mutating func value(depth: Int = 0) -> StateValue {
        if depth > 200 { failed = true; return .unit }
        switch u8() {
        case 0: return .unit
        case 1: return .int(Int64(bitPattern: u64()))
        case 2: return .float(Double(bitPattern: u64()))
        case 3: return .bool(u8() != 0)
        case 4: return .string(string())
        case 5:
            let n = count()
            var xs: [StateValue] = []
            for _ in 0..<n where !failed { xs.append(value(depth: depth + 1)) }
            return .array(xs)
        case 6:
            let n = count()
            var xs: [StateValue] = []
            for _ in 0..<n where !failed { xs.append(value(depth: depth + 1)) }
            return .tuple(xs)
        case 7:
            let name = string()
            let n = count()
            var fs: [StateField] = []
            for _ in 0..<n where !failed { let fname = string(); fs.append(StateField(name: fname, value: value(depth: depth + 1))) }
            return .structure(name: name, fields: fs)
        case 8:
            let e = string(), c = string()
            let n = count()
            var p: [StateValue] = []
            for _ in 0..<n where !failed { p.append(value(depth: depth + 1)) }
            return .enumCase(enumName: e, caseName: c, payload: p)
        case 9: return .opaque
        default: failed = true; return .unit
        }
    }

    /// Reads a snapshot, or nil if the bytes are damaged or have trailing data.
    mutating func snapshot() -> StateSnapshot? {
        let n = count()
        var s = StateSnapshot()
        for _ in 0..<n where !failed {
            let name = string()
            s.globals.append((name, value()))
        }
        return failed || !atEnd ? nil : s
    }
}

extension StateSnapshot {
    func encoded() -> [UInt8] {
        var w = StateWriter()
        w.snapshot(self)
        return w.bytes
    }

    static func decode(_ bytes: [UInt8]) -> StateSnapshot? {
        var r = StateReader(bytes)
        return r.snapshot()
    }
}

// MARK: - migration (SPEC section 8)

/// Zero values and by-name migration of state into the types of new code.
struct StateMigrator {
    let prog: CheckedProgram

    /// The value a new field gets: 0, 0.0, false, "", [], or the first nullary enum case. Nil for types that
    /// have no zero (closures).
    func zero(_ t: Type, depth: Int = 0) -> StateValue? {
        if depth > 8 { return nil }
        switch t {
        case .int: return .int(0)
        case .float: return .float(0)
        case .bool: return .bool(false)
        case .string: return .string("")
        case .unit, .never: return .unit
        case .array: return .array([])
        case .tuple(let es):
            var out: [StateValue] = []
            for e in es { guard let z = zero(e, depth: depth + 1) else { return nil }; out.append(z) }
            return .tuple(out)
        case .adt(let n, let args):
            if let s = prog.structs[n] {
                let m = substitution(s.typeParams, args)
                var fs: [StateField] = []
                for f in s.fields {
                    guard let z = zero(f.type.substituting(m), depth: depth + 1) else { return nil }
                    fs.append(StateField(name: f.name, value: z))
                }
                return .structure(name: n, fields: fs)
            }
            if let en = prog.enums[n] {
                let m = substitution(en.typeParams, args)
                if let c = en.cases.first(where: { $0.payload.isEmpty }) {
                    return .enumCase(enumName: n, caseName: c.name, payload: [])
                }
                for c in en.cases {
                    var p: [StateValue] = []
                    var ok = true
                    for t in c.payload {
                        if let z = zero(t.substituting(m), depth: depth + 1) { p.append(z) } else { ok = false; break }
                    }
                    if ok { return .enumCase(enumName: n, caseName: c.name, payload: p) }
                }
            }
            return nil
        case .fn, .param, .tv: return nil
        }
    }

    private func substitution(_ params: [String], _ args: [Type]) -> [String: Type] {
        var m: [String: Type] = [:]
        for (n, t) in zip(params, args) { m[n] = t }
        return m
    }

    /// Converts an old value to the shape of `t`, or nil if it cannot be carried over (the global is then
    /// initialised from its initialiser). Structs are matched field by field by name.
    func migrate(_ v: StateValue, to t: Type, depth: Int = 0) -> StateValue? {
        if depth > 64 { return nil }
        switch (v, t) {
        case (.unit, .unit), (.unit, .never): return .unit
        case (.int, .int), (.float, .float), (.bool, .bool), (.string, .string): return v
        case (.array(let xs), .array(let el)):
            var out: [StateValue] = []
            out.reserveCapacity(xs.count)
            for x in xs { guard let m = migrate(x, to: el, depth: depth + 1) else { return nil }; out.append(m) }
            return .array(out)
        case (.tuple(let xs), .tuple(let ts)):
            guard xs.count == ts.count else { return nil }
            var out: [StateValue] = []
            for (x, e) in zip(xs, ts) { guard let m = migrate(x, to: e, depth: depth + 1) else { return nil }; out.append(m) }
            return .tuple(out)
        case (.structure(let name, let old), .adt(let n, let args)):
            guard name == n, let s = prog.structs[n] else { return nil }
            let m = substitution(s.typeParams, args)
            var fs: [StateField] = []
            for f in s.fields {
                let ft = f.type.substituting(m)
                if let o = old.first(where: { $0.name == f.name }), let mv = migrate(o.value, to: ft, depth: depth + 1) {
                    fs.append(StateField(name: f.name, value: mv))
                } else if let z = zero(ft) {
                    fs.append(StateField(name: f.name, value: z))
                } else {
                    return nil
                }
            }
            return .structure(name: n, fields: fs)
        case (.enumCase(let en, let cn, let payload), .adt(let n, let args)):
            guard en == n, let info = prog.enums[n], let c = info.cases.first(where: { $0.name == cn }),
                  c.payload.count == payload.count else { return nil }
            let m = substitution(info.typeParams, args)
            var out: [StateValue] = []
            for (p, pt) in zip(payload, c.payload) {
                guard let mv = migrate(p, to: pt.substituting(m), depth: depth + 1) else { return nil }
                out.append(mv)
            }
            return .enumCase(enumName: n, caseName: cn, payload: out)
        default: return nil
        }
    }
}
