import Foundation

// Text printer and verifier for the IR.

func printIR(_ f: IRFunction) -> String {
    func v(_ x: IRValue) -> String { "v\(x)" }
    func list(_ xs: [IRValue]) -> String { xs.map(v).joined(separator: ", ") }
    func target(_ b: BlockID, _ a: [IRValue]) -> String { "b\(b)(\(list(a)))" }
    var out = "fn \(f.name)(\(f.sig.params.map { $0.description }.joined(separator: ", ")))"
    if let r = f.sig.ret { out += " -> \(r)" }
    out += "\n"
    for (bi, b) in f.blocks.enumerated() {
        out += "b\(bi)(" + b.params.map { "\(v($0)): \(f.valueTypes[$0])" }.joined(separator: ", ") + "):\n"
        for i in b.insts {
            var s = "  "
            if let r = i.result { s += "\(v(r)): \(f.valueTypes[r]) = " }
            s += i.op.rawValue
            if let c = i.imm {
                switch c {
                case .i64(let x): s += " \(x)"
                case .f64(let x): s += " \(x)"
                case .bool(let x): s += " \(x)"
                case .null: s += " null"
                }
            }
            if !i.name.isEmpty { s += " @\(i.name)" }
            if !i.args.isEmpty { s += " " + list(i.args) }
            switch i.op {
            case .load, .store: s += " [\(i.layout).\(i.attr)]"
            case .alloc, .call, .callIndirect, .arrayNew, .arrayLoad, .arrayStore: s += " [\(i.attr)]"
            default: break
            }
            out += s + "\n"
        }
        switch b.term {
        case .br(let t, let a): out += "  br \(target(t, a))\n"
        case .condBr(let c, let t, let ta, let e, let ea): out += "  condbr \(v(c)), \(target(t, ta)), \(target(e, ea))\n"
        case .ret(let x): out += "  ret" + (x.map { " " + v($0) } ?? "") + "\n"
        case .trap(let t): out += "  trap \(t)\n"
        case .unreachable: out += "  unreachable\n"
        }
    }
    return out
}

func printIR(_ m: IRModule) -> String { m.functions.map { printIR($0) }.joined(separator: "\n") }

/// Reverse postorder of the blocks reachable from the entry.
func reversePostorder(_ f: IRFunction) -> [BlockID] {
    var seen = Set<BlockID>(), order: [BlockID] = []
    func dfs(_ b: BlockID) {
        var stack: [(BlockID, Int)] = [(b, 0)]
        seen.insert(b)
        while let (blk, i) = stack.popLast() {
            let succ = f.blocks[blk].term.successors
            if i < succ.count {
                stack.append((blk, i + 1))
                if seen.insert(succ[i]).inserted { stack.append((succ[i], 0)) }
            } else { order.append(blk) }
        }
    }
    if !f.blocks.isEmpty { dfs(0) }
    return order.reversed()
}

/// Immediate dominators (Cooper, Harvey and Kennedy). Unreachable blocks get -1; the entry maps to itself.
func immediateDominators(_ f: IRFunction) -> [Int] {
    let rpo = reversePostorder(f)
    var number = [Int](repeating: -1, count: f.blocks.count)
    for (i, b) in rpo.enumerated() { number[b] = i }
    var preds = [[BlockID]](repeating: [], count: f.blocks.count)
    for b in rpo { for s in f.blocks[b].term.successors { preds[s].append(b) } }
    var idom = [Int](repeating: -1, count: f.blocks.count)
    if rpo.isEmpty { return idom }
    idom[rpo[0]] = rpo[0]
    var changed = true
    while changed {
        changed = false
        for b in rpo.dropFirst() {
            var new = -1
            for p in preds[b] where idom[p] != -1 {
                if new == -1 { new = p; continue }
                var x = p, y = new
                while x != y {
                    while number[x] > number[y] { x = idom[x] }
                    while number[y] > number[x] { y = idom[y] }
                }
                new = x
            }
            if idom[b] != new { idom[b] = new; changed = true }
        }
    }
    return idom
}

/// What an instruction expects: argument types and the result type. nil means the module's tables decide.
private func expectation(_ i: Inst, _ f: IRFunction, _ m: IRModule?) -> (args: [IRType], result: IRType?)? {
    switch i.op {
    case .const: return ([], i.imm?.type)
    case .iadd, .isub, .imul, .isdiv, .isrem, .iand, .ior, .ixor, .ishl, .ishr: return ([.i64, .i64], .i64)
    case .ineg: return ([.i64], .i64)
    case .fadd, .fsub, .fmul, .fdiv: return ([.f64, .f64], .f64)
    case .fneg: return ([.f64], .f64)
    case .ieq, .ine, .ilt, .ile, .igt, .ige: return ([.i64, .i64], .bool)
    case .feq, .fne, .flt, .fle, .fgt, .fge: return ([.f64, .f64], .bool)
    case .beq, .bne, .band, .bor: return ([.bool, .bool], .bool)
    case .req, .rne: return ([.ref, .ref], .bool)
    case .bnot: return ([.bool], .bool)
    case .i2f: return ([.i64], .f64)
    case .f2i: return ([.f64], .i64)
    case .b2i: return ([.bool], .i64)
    case .checkDivisor: return ([.i64], nil)
    case .checkIndex: return ([.i64, .i64], nil)
    case .arrayLen: return ([.ref], .i64)
    case .arrayNew: return ([.i64], .ref)
    case .arrayLoad: return ([.ref, .i64], IRType.fromCode(i.attr & 3))
    case .arrayStore: return ([.ref, .i64, IRType.fromCode(i.attr & 3)], nil)
    case .safepoint, .dbg: return ([], nil)
    case .select:
        guard i.args.count == 3 else { return nil }
        let t = f.valueTypes.indices.contains(i.args[1]) ? f.valueTypes[i.args[1]] : .i64
        return ([.bool, t, t], t)
    case .alloc:
        guard let m = m, m.layouts.indices.contains(i.attr) else { return nil }
        return ([], .ref)
    case .load, .store:
        return nil
    case .call, .callIndirect, .callRuntime: return nil
    }
}

/// Checks the structural and type rules of one function. Returns the problems found; empty means valid.
func verifyIR(_ f: IRFunction, in module: IRModule? = nil) -> [String] {
    var errors: [String] = []
    func fail(_ m: String) { errors.append("\(f.name): \(m)") }
    let nv = f.valueTypes.count
    if f.blocks.isEmpty { fail("no blocks"); return errors }
    if f.blocks[0].params.map({ f.valueTypes.indices.contains($0) ? f.valueTypes[$0] : .i64 }) != f.sig.params {
        fail("entry block parameters do not match the signature")
    }

    // Definitions.
    var defBlock = [Int](repeating: -1, count: nv)
    var defIndex = [Int](repeating: -2, count: nv)
    func define(_ v: IRValue, _ b: Int, _ idx: Int) {
        if v < 0 || v >= nv { fail("b\(b): defines unknown value v\(v)"); return }
        if defBlock[v] != -1 { fail("v\(v) is defined more than once") }
        defBlock[v] = b; defIndex[v] = idx
    }
    for (bi, b) in f.blocks.enumerated() {
        if !b.hasTerminator { fail("b\(bi) has no terminator") }
        for p in b.params { define(p, bi, -1) }
        for (ii, inst) in b.insts.enumerated() { if let r = inst.result { define(r, bi, ii) } }
    }

    let idom = immediateDominators(f)
    func dominates(_ a: Int, _ b: Int) -> Bool {
        var x = b
        while true {
            if x == a { return true }
            if idom[x] == x || idom[x] == -1 { return false }
            x = idom[x]
        }
    }
    func use(_ v: IRValue, block: Int, index: Int, what: String) -> IRType? {
        if v < 0 || v >= nv { fail("b\(block): \(what) uses unknown value v\(v)"); return nil }
        if defBlock[v] == -1 { fail("b\(block): \(what) uses v\(v), which is never defined"); return nil }
        if idom[block] != -1 {
            let ok = defBlock[v] == block ? defIndex[v] < index : (idom[defBlock[v]] != -1 && dominates(defBlock[v], block))
            if !ok { fail("b\(block): \(what) uses v\(v) before it is defined or outside its scope") }
        }
        return f.valueTypes[v]
    }

    for (bi, b) in f.blocks.enumerated() {
        for (ii, inst) in b.insts.enumerated() {
            let what = "\(inst.op.rawValue)"
            let argTypes = inst.args.map { use($0, block: bi, index: ii, what: what) }
            if argTypes.contains(where: { $0 == nil }) { continue }
            let types = argTypes.map { $0! }
            func expectArgs(_ e: [IRType]) {
                if types != e { fail("b\(bi): \(what) expects \(e) but got \(types)") }
            }
            func expectResult(_ e: IRType?) {
                let have = inst.result.map { f.valueTypes[$0] }
                if have != e { fail("b\(bi): \(what) should produce \(e.map { $0.description } ?? "nothing") but produces \(have.map { $0.description } ?? "nothing")") }
            }
            switch inst.op {
            case .const:
                if inst.imm == nil { fail("b\(bi): const without a value") }
                expectResult(inst.imm?.type)
            case .alloc:
                if let m = module {
                    if m.layouts.indices.contains(inst.attr) { expectArgs([]); expectResult(.ref) }
                    else { fail("b\(bi): alloc of unknown layout \(inst.attr)") }
                }
            case .load, .store:
                guard let m = module else { break }
                guard m.layouts.indices.contains(inst.layout), m.layouts[inst.layout].slots.indices.contains(inst.attr) else {
                    fail("b\(bi): \(what) of an unknown layout or slot (\(inst.layout), \(inst.attr))"); break
                }
                let slot = m.layouts[inst.layout].slots[inst.attr]
                if inst.op == .load { expectArgs([.ref]); expectResult(slot) }
                else { expectArgs([.ref, slot]); expectResult(nil) }
            case .call:
                guard let m = module, m.functions.indices.contains(inst.attr) else { if module != nil { fail("b\(bi): call of unknown function \(inst.attr)") }; break }
                let sig = m.functions[inst.attr].sig
                expectArgs(sig.params); expectResult(sig.ret)
            case .callIndirect:
                guard let m = module, m.signatures.indices.contains(inst.attr) else { if module != nil { fail("b\(bi): unknown signature \(inst.attr)") }; break }
                let sig = m.signatures[inst.attr]
                expectArgs([.ref] + sig.params); expectResult(sig.ret)
            case .callRuntime:
                if let m = module, let sig = m.runtimeSigs[inst.name] { expectArgs(sig.params); expectResult(sig.ret) }
                else if let m = module, m.runtimeSigs[inst.name] == nil { fail("b\(bi): unknown runtime function \(inst.name)") }
            case .select:
                if types.count != 3 || types[0] != .bool || types[1] != types[2] { fail("b\(bi): select needs (bool, T, T), got \(types)") }
                else { expectResult(types[1]) }
            case .dbg:
                expectResult(nil)
                if let m = module {
                    if !m.debugSites.indices.contains(inst.attr) { fail("b\(bi): dbg of unknown site \(inst.attr)") }
                    else if m.debugSites[inst.attr].count != types.count { fail("b\(bi): dbg site \(inst.attr) lists \(m.debugSites[inst.attr].count) variables but has \(types.count) arguments") }
                }
            case .arrayNew, .arrayLoad, .arrayStore:
                if let e = expectation(inst, f, module) { expectArgs(e.args); expectResult(e.result) }
            default:
                if let e = expectation(inst, f, module) { expectArgs(e.args); expectResult(e.result) }
            }
        }

        // Terminator.
        let ti = b.insts.count
        for v in b.term.operands { _ = use(v, block: bi, index: ti, what: "terminator") }
        func checkTarget(_ t: BlockID, _ args: [IRValue]) {
            guard f.blocks.indices.contains(t) else { fail("b\(bi): branch to unknown block b\(t)"); return }
            if t == 0 { fail("b\(bi): branch to the entry block") }
            let want = f.blocks[t].params.map { f.valueTypes[$0] }
            let have = args.map { $0 >= 0 && $0 < nv ? f.valueTypes[$0] : IRType.i64 }
            if want != have { fail("b\(bi): branch to b\(t) passes \(have) but the block takes \(want)") }
        }
        switch b.term {
        case .br(let t, let a): checkTarget(t, a)
        case .condBr(let c, let t, let ta, let e, let ea):
            if c >= 0 && c < nv && f.valueTypes[c] != .bool { fail("b\(bi): condbr on a non-bool") }
            checkTarget(t, ta); checkTarget(e, ea)
        case .ret(let v):
            let have = v.flatMap { $0 >= 0 && $0 < nv ? f.valueTypes[$0] : nil }
            if have != f.sig.ret || (v == nil) != (f.sig.ret == nil) {
                fail("b\(bi): returns \(have.map { $0.description } ?? "nothing") but the function returns \(f.sig.ret.map { $0.description } ?? "nothing")")
            }
        default: break
        }
    }
    return errors
}

func verifyIR(_ m: IRModule) -> [String] { m.functions.flatMap { verifyIR($0, in: m) } }
