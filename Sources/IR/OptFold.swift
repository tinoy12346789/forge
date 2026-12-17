import Foundation

// Optimization pass 1: constant folding and simple algebraic rewrites.
// Folding uses exactly the evaluator's rules: wrapping integers, shift counts masked to 6 bits,
// saturating float-to-int, NaN comparisons.

/// The constant an instruction computes when all its operands are known constants.
func foldInst(_ inst: Inst, _ k: (IRValue) -> IRConst?) -> IRConst? {
    func i(_ n: Int) -> Int64? { if case .i64(let x)? = k(inst.args[n]) { return x }; return nil }
    func d(_ n: Int) -> Double? { if case .f64(let x)? = k(inst.args[n]) { return x }; return nil }
    func b(_ n: Int) -> Bool? { if case .bool(let x)? = k(inst.args[n]) { return x }; return nil }
    switch inst.op {
    case .iadd, .isub, .imul, .isdiv, .isrem, .iand, .ior, .ixor, .ishl, .ishr,
         .ieq, .ine, .ilt, .ile, .igt, .ige:
        guard let x = i(0), let y = i(1) else { return nil }
        switch inst.op {
        case .iadd: return .i64(x &+ y)
        case .isub: return .i64(x &- y)
        case .imul: return .i64(x &* y)
        case .isdiv: return y == 0 ? nil : .i64(x.dividedReportingOverflow(by: y).partialValue)
        case .isrem: return y == 0 ? nil : .i64(y == -1 ? 0 : x % y)
        case .iand: return .i64(x & y)
        case .ior: return .i64(x | y)
        case .ixor: return .i64(x ^ y)
        case .ishl: return .i64(x &<< y)
        case .ishr: return .i64(x &>> y)
        case .ieq: return .bool(x == y)
        case .ine: return .bool(x != y)
        case .ilt: return .bool(x < y)
        case .ile: return .bool(x <= y)
        case .igt: return .bool(x > y)
        default: return .bool(x >= y)
        }
    case .ineg: return i(0).map { .i64(0 &- $0) }
    case .fadd, .fsub, .fmul, .fdiv, .feq, .fne, .flt, .fle, .fgt, .fge:
        guard let x = d(0), let y = d(1) else { return nil }
        switch inst.op {
        case .fadd: return .f64(x + y)
        case .fsub: return .f64(x - y)
        case .fmul: return .f64(x * y)
        case .fdiv: return .f64(x / y)
        case .feq: return .bool(x == y)
        case .fne: return .bool(x != y)
        case .flt: return .bool(x < y)
        case .fle: return .bool(x <= y)
        case .fgt: return .bool(x > y)
        default: return .bool(x >= y)
        }
    case .fneg: return d(0).map { .f64(-$0) }
    case .beq: if let x = b(0), let y = b(1) { return .bool(x == y) }; return nil
    case .bne: if let x = b(0), let y = b(1) { return .bool(x != y) }; return nil
    case .bnot: return b(0).map { .bool(!$0) }
    case .band: if let x = b(0), let y = b(1) { return .bool(x && y) }; return nil
    case .bor: if let x = b(0), let y = b(1) { return .bool(x || y) }; return nil
    case .i2f: return i(0).map { .f64(Double($0)) }
    case .f2i: return d(0).map { .i64(saturatingInt($0)) }
    case .b2i: return b(0).map { .i64($0 ? 1 : 0) }
    default: return nil
    }
}

/// An operand that makes the instruction equal to one of its arguments, e.g. `x + 0`.
func identityOperand(_ inst: Inst, _ k: (IRValue) -> IRConst?) -> IRValue? {
    func isI(_ n: Int, _ v: Int64) -> Bool { if case .i64(let x)? = k(inst.args[n]) { return x == v }; return false }
    func isB(_ n: Int, _ v: Bool) -> Bool { if case .bool(let x)? = k(inst.args[n]) { return x == v }; return false }
    switch inst.op {
    case .iadd: return isI(1, 0) ? inst.args[0] : (isI(0, 0) ? inst.args[1] : nil)
    case .isub, .ishl, .ishr: return isI(1, 0) ? inst.args[0] : nil
    case .imul: return isI(1, 1) ? inst.args[0] : (isI(0, 1) ? inst.args[1] : nil)
    case .isdiv: return isI(1, 1) ? inst.args[0] : nil
    case .band: return isB(1, true) ? inst.args[0] : (isB(0, true) ? inst.args[1] : nil)
    case .bor: return isB(1, false) ? inst.args[0] : (isB(0, false) ? inst.args[1] : nil)
    case .select:
        if case .bool(let c)? = k(inst.args[0]) { return c ? inst.args[1] : inst.args[2] }
        return inst.args[1] == inst.args[2] ? inst.args[1] : nil
    default: return nil
    }
}

/// Replaces every use of a renamed value. Chains are followed.
func applyRename(_ f: inout IRFunction, _ map: [IRValue: IRValue]) {
    if map.isEmpty { return }
    func r(_ v: IRValue) -> IRValue {
        var x = v
        while let y = map[x] { x = y }
        return x
    }
    for bi in f.blocks.indices {
        for ii in f.blocks[bi].insts.indices { f.blocks[bi].insts[ii].args = f.blocks[bi].insts[ii].args.map(r) }
        f.blocks[bi].term = f.blocks[bi].term.mapOperands(r)
    }
}

/// Folds constants, removes checks that cannot fail, and turns constant branches into jumps.
/// Returns true if anything changed.
func foldConstants(_ f: inout IRFunction) -> Bool {
    var consts: [IRValue: IRConst] = [:]
    var rename: [IRValue: IRValue] = [:]
    var changed = false
    var again = true
    while again {
        again = false
        for bi in f.blocks.indices {
            var out: [Inst] = []
            for var inst in f.blocks[bi].insts {
                let known: (IRValue) -> IRConst? = { consts[$0] }
                if inst.op == .const, let r = inst.result, let c = inst.imm { consts[r] = c }
                else if let r = inst.result, let c = foldInst(inst, known) {
                    inst = Inst(op: .const, args: [], result: r, imm: c, line: inst.line)
                    consts[r] = c
                    changed = true; again = true
                } else if let r = inst.result, let a = identityOperand(inst, known), f.valueTypes[a] == f.valueTypes[r] {
                    rename[r] = a
                    changed = true; again = true
                    continue
                } else if inst.op == .checkDivisor, case .i64(let x)? = known(inst.args[0]), x != 0 {
                    changed = true; again = true
                    continue
                } else if inst.op == .checkIndex, case .i64(let x)? = known(inst.args[0]),
                          case .i64(let n)? = known(inst.args[1]), x >= 0, x < n {
                    changed = true; again = true
                    continue
                }
                out.append(inst)
            }
            f.blocks[bi].insts = out
            if case .condBr(let c, let t, let ta, let e, let ea) = f.blocks[bi].term, case .bool(let v)? = consts[c] {
                f.blocks[bi].term = v ? .br(t, ta) : .br(e, ea)
                changed = true; again = true
            }
        }
        applyRename(&f, rename)
        for (k, v) in rename { var x = v; while let y = rename[x] { x = y }; if let c = consts[x] { consts[k] = c } }
    }
    return changed
}
