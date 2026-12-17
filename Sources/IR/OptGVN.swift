import Foundation

// Optimization pass 3: redundancy elimination over the dominator tree.
// A pure instruction (or a check) that repeats an identical one in a dominating block is removed,
// and its result is replaced by the earlier value. Memory reads are never merged.

/// Children of each block in the dominator tree, and which blocks are reachable.
func dominatorChildren(_ f: IRFunction) -> [[Int]] {
    let n = f.blocks.count
    var post: [Int] = []
    var seen = Set<Int>([0])
    var stack: [(Int, Int)] = [(0, 0)]
    while let (b, i) = stack.popLast() {
        let succ = f.blocks[b].term.successors
        if i < succ.count {
            stack.append((b, i + 1))
            if seen.insert(succ[i]).inserted { stack.append((succ[i], 0)) }
        } else {
            post.append(b)
        }
    }
    let rpo = Array(post.reversed())
    var index = [Int](repeating: -1, count: n)
    for (i, b) in rpo.enumerated() { index[b] = i }
    var preds = [[Int]](repeating: [], count: n)
    for b in rpo { for s in f.blocks[b].term.successors { preds[s].append(b) } }
    var idom = [Int](repeating: -1, count: n)
    idom[0] = 0
    func intersect(_ x: Int, _ y: Int) -> Int {
        var a = x, b = y
        while a != b {
            while index[a] > index[b] { a = idom[a] }
            while index[b] > index[a] { b = idom[b] }
        }
        return a
    }
    var changed = true
    while changed {
        changed = false
        for b in rpo where b != 0 {
            var new = -1
            for p in preds[b] where idom[p] != -1 { new = new == -1 ? p : intersect(p, new) }
            if new != idom[b] { idom[b] = new; changed = true }
        }
    }
    var children = [[Int]](repeating: [], count: n)
    for b in rpo where b != 0 { children[idom[b]].append(b) }
    return children
}

private func constKey(_ c: IRConst?) -> String {
    switch c {
    case .i64(let x)?: return "i\(x)"
    case .f64(let x)?: return "f\(x.bitPattern)"
    case .bool(let x)?: return "b\(x)"
    case .null?: return "null"
    case nil: return ""
    }
}

func eliminateRedundancy(_ f: inout IRFunction) -> Bool {
    let children = dominatorChildren(f)
    var table: [String: IRValue] = [:]
    var rename: [IRValue: IRValue] = [:]
    var changed = false
    var epoch = 0, nextEpoch = 1
    var predCount = [Int](repeating: 0, count: f.blocks.count)
    for b in f.blocks { for s in b.term.successors { predCount[s] += 1 } }

    func visit(_ b: Int, inherit: Bool) {
        if !inherit { epoch = nextEpoch; nextEpoch += 1 }
        var added: [String] = []
        var out: [Inst] = []
        for var inst in f.blocks[b].insts {
            inst.args = inst.args.map { rename[$0] ?? $0 }
            let isCheck = inst.op == .checkDivisor || inst.op == .checkIndex
            let readsMemory = inst.op == .load || inst.op == .arrayLen || inst.op == .arrayLoad
            let writesMemory = inst.op == .store || inst.op == .arrayStore || inst.op == .call
                || inst.op == .callIndirect || inst.op == .callRuntime
            if writesMemory { epoch = nextEpoch; nextEpoch += 1 }
            if inst.isPure || isCheck || readsMemory {
                let key = "\(inst.op.rawValue)|\(inst.args)|\(inst.attr)|\(constKey(inst.imm))|\(inst.layout)|\(readsMemory ? epoch : 0)"
                if let prev = table[key] {
                    if let r = inst.result { rename[r] = prev }
                    changed = true
                    continue
                }
                table[key] = inst.result ?? -1
                added.append(key)
            }
            out.append(inst)
        }
        f.blocks[b].insts = out
        let endEpoch = epoch
        for c in children[b] { epoch = endEpoch; visit(c, inherit: predCount[c] == 1) }
        for k in added { table[k] = nil }
    }
    visit(0, inherit: true)
    applyRename(&f, rename)
    return changed
}
