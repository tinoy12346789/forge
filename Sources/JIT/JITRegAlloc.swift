import Foundation

// Linear-scan register allocation over the SSA IR.
//
// Only non-reference values get registers. References stay in their frame slots so the collector can find
// and update them. A value that is live across a call, or across any helper call, may only use a
// callee-saved register; every other value may also use a caller-saved one. A value that gets no
// register lives in its frame slot for its whole lifetime.
//
// Integers, booleans and constants-free values use general registers; floats use their own d registers.

struct RegAllocation {
    var reg: [Int?]
    var freg: [Int?]
    var usedCalleeSaved: [Int]
    var usedCalleeSavedF: [Int]
}

let jitCallerSavedPool = [4, 5, 6, 7, 8, 12, 13, 14]
let jitCalleeSavedPool = [25, 26, 27, 28]
// Float registers: d8-d15 are callee-saved. d0-d7 and d28-d31 are scratch for generated code.
let jitFloatCallerSavedPool = Array(16...27)
let jitFloatCalleeSavedPool = Array(8...15)
var jitFloatRegistersEnabled = true

private struct Bits {
    var w: [UInt64]
    init(_ n: Int) { w = Array(repeating: 0, count: (n + 63) / 64) }
    func has(_ i: Int) -> Bool { w[i >> 6] >> UInt64(i & 63) & 1 != 0 }
    mutating func set(_ i: Int) { w[i >> 6] |= 1 << UInt64(i & 63) }
    /// self |= other; returns true if self changed.
    mutating func formUnion(_ o: Bits) -> Bool {
        var changed = false
        for k in w.indices { let n = w[k] | o.w[k]; if n != w[k] { w[k] = n; changed = true } }
        return changed
    }
    func subtracting(_ o: Bits) -> Bits { var r = self; for k in w.indices { r.w[k] &= ~o.w[k] }; return r }
    func forEach(_ f: (Int) -> Void) {
        for k in w.indices { var x = w[k]; while x != 0 { let b = x.trailingZeroBitCount; f(k * 64 + b); x &= x - 1 } }
    }
}

/// Instructions that call out of the generated code and so clobber the caller-saved registers.
func jitIsCallLike(_ inst: Inst, module m: IRModule, stress: Bool) -> Bool {
    switch inst.op {
    case .callRuntime: return !jitInlineMath.contains(inst.name)
    case .call, .callIndirect, .alloc, .arrayNew, .dbg: return true
    case .safepoint: return stress
    case .store: return m.layouts[inst.layout].slots[inst.attr] == .ref
    case .arrayStore: return IRType.fromCode(inst.attr) == .ref
    default: return false
    }
}

/// Runtime functions the JIT emits as single instructions instead of calls.
let jitInlineMath: Set<String> = ["sqrt", "floor", "fabs"]

var jitRegisterAllocationEnabled = true

func allocateRegisters(_ f: IRFunction, module m: IRModule, stress: Bool) -> RegAllocation {
    if !jitRegisterAllocationEnabled { return RegAllocation(reg: Array(repeating: nil, count: f.valueTypes.count), freg: Array(repeating: nil, count: f.valueTypes.count), usedCalleeSaved: [], usedCalleeSavedF: []) }
    let nb = f.blocks.count, nv = f.valueTypes.count
    var defs = [Bits](repeating: Bits(nv), count: nb)
    var uses = [Bits](repeating: Bits(nv), count: nb)
    for (bi, b) in f.blocks.enumerated() {
        for p in b.params { defs[bi].set(p) }
        for i in b.insts {
            for a in i.args where !defs[bi].has(a) { uses[bi].set(a) }
            if let r = i.result { defs[bi].set(r) }
        }
        for a in b.term.operands where !defs[bi].has(a) { uses[bi].set(a) }
    }
    var liveIn = uses
    var liveOut = [Bits](repeating: Bits(nv), count: nb)
    var changed = true
    while changed {
        changed = false
        for bi in stride(from: nb - 1, through: 0, by: -1) {
            for s in f.blocks[bi].term.successors { _ = liveOut[bi].formUnion(liveIn[s]) }
            var n = liveOut[bi].subtracting(defs[bi])
            _ = n.formUnion(uses[bi])
            if liveIn[bi].formUnion(n) { changed = true }
        }
    }

    // Linear positions: a block start, one per instruction, then the terminator.
    var start = [Int](repeating: Int.max, count: nv), end = [Int](repeating: -1, count: nv)
    func touch(_ v: Int, _ p: Int) { if p < start[v] { start[v] = p }; if p > end[v] { end[v] = p } }
    var calls: [Int] = []
    var pos = 0
    for (bi, b) in f.blocks.enumerated() {
        let bs = pos; pos += 1
        for p in b.params { touch(p, bs) }
        liveIn[bi].forEach { touch($0, bs) }
        for i in b.insts {
            let p = pos; pos += 1
            for a in i.args { touch(a, p) }
            if let r = i.result { touch(r, p) }
            if jitIsCallLike(i, module: m, stress: stress) { calls.append(p) }
        }
        let tp = pos; pos += 1
        for a in b.term.operands { touch(a, tp) }
        liveOut[bi].forEach { touch($0, tp) }
    }

    func crossesCall(_ s: Int, _ e: Int) -> Bool {
        var lo = 0, hi = calls.count
        while lo < hi { let mid = (lo + hi) / 2; if calls[mid] > s { hi = mid } else { lo = mid + 1 } }
        return lo < calls.count && calls[lo] < e
    }

    var isConst = [Bool](repeating: false, count: nv)
    for b in f.blocks { for i in b.insts where i.op == .const { isConst[i.result!] = true } }

    /// Linear scan over `values` with the given pools; returns the register of each value and the callee-saved ones used.
    func scan(_ values: [Int], caller: [Int], callee: [Int]) -> (reg: [Int: Int], used: [Int]) {
        let order = values.sorted { start[$0] < start[$1] }
        var reg = [Int: Int]()
        var freeCaller = caller, freeCallee = callee
        var active: [Int] = []
        var used = Set<Int>()
        func release(_ r: Int) { if callee.contains(r) { freeCallee.append(r) } else { freeCaller.append(r) } }
        for v in order {
            active.removeAll { a in
                if end[a] < start[v] { release(reg[a]!); return true }
                return false
            }
            let crossing = crossesCall(start[v], end[v])
            var chosen: Int?
            if !crossing, let r = freeCaller.popLast() { chosen = r }
            else if let r = freeCallee.popLast() { chosen = r }
            if chosen == nil {
                // Steal from the active interval that ends last, if it ends after this one.
                var victim: Int?
                for a in active {
                    let r = reg[a]!
                    if crossing && !callee.contains(r) { continue }
                    if victim == nil || end[a] > end[victim!] { victim = a }
                }
                if let vic = victim, end[vic] > end[v] {
                    chosen = reg[vic]
                    reg[vic] = nil
                    active.removeAll { $0 == vic }
                }
            }
            if let r = chosen {
                reg[v] = r
                active.append(v)
                used.insert(r)
            }
        }
        return (reg, callee.filter { used.contains($0) })
    }

    let candidates = (0..<nv).filter { f.valueTypes[$0] != .ref && end[$0] >= 0 && !isConst[$0] }
    let ints = scan(candidates.filter { f.valueTypes[$0] != .f64 }, caller: jitCallerSavedPool, callee: jitCalleeSavedPool)
    var reg = [Int?](repeating: nil, count: nv), freg = [Int?](repeating: nil, count: nv)
    for (v, r) in ints.reg { reg[v] = r }
    var usedF: [Int] = []
    if jitFloatRegistersEnabled {
        let fl = scan(candidates.filter { f.valueTypes[$0] == .f64 }, caller: jitFloatCallerSavedPool, callee: jitFloatCalleeSavedPool)
        for (v, r) in fl.reg { freg[v] = r }
        usedF = fl.used
    }
    return RegAllocation(reg: reg, freg: freg, usedCalleeSaved: ints.used, usedCalleeSavedF: usedF)
}
