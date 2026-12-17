import Foundation

// Reads global variables out of a running program's heap and writes them back, guided by their types.
//
// The layouts come from the same lowerer that produced the module, so a record is read and written with
// exactly the slot numbers the compiled code uses. Writing allocates, and an allocation can run the collector
// and move objects, so every object under construction is kept in a handle until it is complete.

struct StateError: Error, CustomStringConvertible {
    var message: String
    init(_ m: String) { message = m }
    var description: String { message }
}

final class StateCodec {
    let prog: CheckedProgram
    let lowerer: Lowerer
    let ev: IREvaluator
    var heap: Heap { ev.heap }

    /// Reading stops at this depth (a very long linked list); the rest is reported as a closure, so that global
    /// is initialised again instead of being migrated.
    static let maxDepth = 4000

    /// Arrays longer than this are read only up to it, and `truncated` is set. The debugger uses this to show
    /// values; snapshots keep the default and read everything.
    var arrayLimit = Int.max
    var truncated = false
    /// Values nested deeper than this read as a closure (shown as opaque). The debugger lowers it so what it shows
    /// stays small and can always cross the pipe.
    var depthLimit = StateCodec.maxDepth

    init(prog: CheckedProgram, lowerer: Lowerer, ev: IREvaluator) {
        self.prog = prog
        self.lowerer = lowerer
        self.ev = ev
    }

    private func substitution(_ params: [String], _ args: [Type]) -> [String: Type] {
        var m: [String: Type] = [:]
        for (n, t) in zip(params, args) { m[n] = t }
        return m
    }

    // MARK: reading

    func read(_ w: UInt64, _ t: Type, depth: Int = 0) -> StateValue {
        if depth > depthLimit { return .opaque }
        switch t {
        case .int: return .int(Int64(bitPattern: w))
        case .float: return .float(Double(bitPattern: w))
        case .bool: return .bool(w != 0)
        case .unit, .never: return .unit
        case .string: return .string(String(decoding: heap.rawBytes(w), as: UTF8.self))
        case .array(let el):
            let full = Int(heap.get(w, 0))
            let n = min(full, arrayLimit)
            if n < full { truncated = true }
            let storage = heap.get(w, 1)
            var out: [StateValue] = []
            out.reserveCapacity(n)
            for i in 0..<n { out.append(read(heap.get(storage, i), el, depth: depth + 1)) }
            return .array(out)
        case .tuple(let ts):
            return .tuple(ts.enumerated().map { read(heap.get(w, $0.offset), $0.element, depth: depth + 1) })
        case .adt(let n, let args):
            if let s = prog.structs[n] {
                let m = substitution(s.typeParams, args)
                var fs: [StateField] = []
                for (i, f) in s.fields.enumerated() {
                    fs.append(StateField(name: f.name, value: read(heap.get(w, i), f.type.substituting(m), depth: depth + 1)))
                }
                return .structure(name: n, fields: fs)
            }
            if let en = prog.enums[n] {
                let idx = Int(heap.get(w, 0))
                guard idx >= 0, idx < en.cases.count else { return .opaque }
                let c = en.cases[idx]
                let m = substitution(en.typeParams, args)
                var p: [StateValue] = []
                for (i, pt) in c.payload.enumerated() { p.append(read(heap.get(w, 1 + i), pt.substituting(m), depth: depth + 1)) }
                return .enumCase(enumName: n, caseName: c.name, payload: p)
            }
            return .opaque
        case .fn, .param, .tv: return .opaque
        }
    }

    /// All globals of the module, in declaration order.
    func snapshot(_ globals: [(name: String, type: Type)]) -> StateSnapshot {
        var s = StateSnapshot()
        for (i, g) in globals.enumerated() { s.globals.append((g.name, read(ev.globalSlots[i], g.type))) }
        return s
    }

    // MARK: writing

    private func store(_ obj: UInt64, _ layout: Int, _ slot: Int, _ w: UInt64) {
        if lowerer.module.layouts[layout].slots[slot] == .ref { heap.setRef(obj, slot, w) } else { heap.setWord(obj, slot, w) }
    }

    /// Builds the heap value for `v`. The returned reference is not rooted: store it before allocating again.
    func write(_ v: StateValue, _ t: Type) throws -> UInt64 {
        switch (v, t) {
        case (.int(let x), .int): return UInt64(bitPattern: x)
        case (.float(let x), .float): return x.bitPattern
        case (.bool(let x), .bool): return x ? 1 : 0
        case (.unit, .unit), (.unit, .never): return 0
        case (.string(let s), .string): return try heap.allocRaw(bytes: Array(s.utf8))
        case (.array(let xs), .array(let el)):
            let isRef = lowerer.slotType(el) == .ref
            let storage = heap.newHandle(try heap.allocArray(isRef ? Heap.refArrayType : Heap.wordArrayType, count: xs.count))
            let header = heap.newHandle(try heap.allocRecord(ev.arrayType))
            heap.setWord(header.ref, 0, UInt64(xs.count))
            heap.setRef(header.ref, 1, storage.ref)
            for (i, x) in xs.enumerated() {
                let w = try write(x, el)
                let st = heap.get(header.ref, 1)
                if isRef { heap.setRef(st, i, w) } else { heap.setWord(st, i, w) }
            }
            return header.ref
        case (.tuple(let xs), .tuple(let ts)):
            guard xs.count == ts.count else { throw StateError("tuple size differs") }
            let lay = lowerer.tupleLayout(ts)
            let obj = heap.newHandle(try heap.allocRecord(ev.layoutTypes[lay]))
            for (i, x) in xs.enumerated() { let w = try write(x, ts[i]); store(obj.ref, lay, i, w) }
            return obj.ref
        case (.structure(let name, let fs), .adt(let n, let args)):
            guard name == n, let s = prog.structs[n] else { throw StateError("struct \(name) is not \(t)") }
            let (lay, ftypes) = try lowerer.structLayout(n, args)
            let obj = heap.newHandle(try heap.allocRecord(ev.layoutTypes[lay]))
            for (i, f) in s.fields.enumerated() {
                guard let fv = fs.first(where: { $0.name == f.name }) else { throw StateError("field \(f.name) is missing") }
                let w = try write(fv.value, ftypes[i])
                store(obj.ref, lay, i, w)
            }
            return obj.ref
        case (.enumCase(let en, let cn, let payload), .adt(let n, let args)):
            guard en == n, let info = prog.enums[n], let idx = info.caseIndex(cn) else { throw StateError("enum case \(cn) is not in \(t)") }
            let (lay, ptypes) = try lowerer.enumCaseLayout(n, args, idx)
            guard payload.count == ptypes.count else { throw StateError("payload size differs for \(cn)") }
            let obj = heap.newHandle(try heap.allocRecord(ev.layoutTypes[lay]))
            store(obj.ref, lay, 0, UInt64(idx))
            for (i, p) in payload.enumerated() { let w = try write(p, ptypes[i]); store(obj.ref, lay, i + 1, w) }
            return obj.ref
        default:
            throw StateError("value \(v.text) does not fit type \(t)")
        }
    }

    /// Replaces a global's value. The slot is a root, so the new value is safe once stored.
    func setGlobal(_ index: Int, _ v: StateValue, _ t: Type) throws {
        let w = try write(v, t)
        ev.globalSlots[index] = w
        ev.globalReady[index] = true
    }
}
