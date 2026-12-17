import Foundation

// Optimization pass 2: control-flow cleanup.
// Unreachable blocks, block parameters that always receive the same value, and blocks that
// have a single predecessor and can be merged into it.

/// Rebuilds a terminator, letting `edit` change the arguments passed to each target.
func mapEdges(_ t: Terminator, _ edit: (BlockID, [IRValue]) -> [IRValue]) -> Terminator {
    switch t {
    case .br(let b, let a): return .br(b, edit(b, a))
    case .condBr(let c, let x, let a, let y, let b): return .condBr(c, x, edit(x, a), y, edit(y, b))
    default: return t
    }
}

private func retarget(_ t: Terminator, _ map: [BlockID: BlockID]) -> Terminator {
    switch t {
    case .br(let b, let a): return .br(map[b]!, a)
    case .condBr(let c, let x, let a, let y, let b): return .condBr(c, map[x]!, a, map[y]!, b)
    default: return t
    }
}

/// Drops blocks that cannot be reached from the entry and renumbers the rest.
func removeUnreachable(_ f: inout IRFunction) -> Bool {
    var seen = Set<BlockID>([0])
    var stack = [0]
    while let b = stack.popLast() {
        for s in f.blocks[b].term.successors where seen.insert(s).inserted { stack.append(s) }
    }
    if seen.count == f.blocks.count { return false }
    var map: [BlockID: BlockID] = [:]
    var blocks: [IRBlock] = []
    for (i, b) in f.blocks.enumerated() where seen.contains(i) {
        map[i] = blocks.count
        blocks.append(b)
    }
    f.blocks = blocks.map { var b = $0; b.term = retarget(b.term, map); return b }
    return true
}

private func predecessorCounts(_ f: IRFunction) -> [Int] {
    var n = [Int](repeating: 0, count: f.blocks.count)
    for b in f.blocks { for s in b.term.successors { n[s] += 1 } }
    return n
}

/// A parameter that every incoming edge fills with the same value is replaced by that value.
func removeTrivialParams(_ f: inout IRFunction) -> Bool {
    var incoming: [[[IRValue]]] = Array(repeating: [], count: f.blocks.count)
    for b in f.blocks {
        _ = mapEdges(b.term) { t, args in incoming[t].append(args); return args }
    }
    var rename: [IRValue: IRValue] = [:]
    var drop: [BlockID: Set<Int>] = [:]
    func resolve(_ v: IRValue) -> IRValue { var x = v; while let y = rename[x] { x = y }; return x }
    for bi in 1..<max(f.blocks.count, 1) where !incoming[bi].isEmpty {
        for (j, p) in f.blocks[bi].params.enumerated() {
            var vals = Set<IRValue>()
            for edge in incoming[bi] { let v = resolve(edge[j]); if v != p { vals.insert(v) } }
            if vals.count == 1, let v = vals.first, v != p {
                rename[p] = v
                drop[bi, default: []].insert(j)
            }
        }
    }
    if rename.isEmpty { return false }
    for (bi, js) in drop {
        f.blocks[bi].params = f.blocks[bi].params.enumerated().filter { !js.contains($0.offset) }.map { $0.element }
    }
    for bi in f.blocks.indices {
        f.blocks[bi].term = mapEdges(f.blocks[bi].term) { t, args in
            guard let js = drop[t] else { return args }
            return args.enumerated().filter { !js.contains($0.offset) }.map { $0.element }
        }
    }
    applyRename(&f, rename)
    return true
}

/// Merges a block into its predecessor when that predecessor jumps only to it.
func mergeBlocks(_ f: inout IRFunction) -> Bool {
    var changed = false
    while true {
        let preds = predecessorCounts(f)
        var found: (BlockID, BlockID, [IRValue])?
        for (a, blk) in f.blocks.enumerated() {
            if case .br(let b, let args) = blk.term, b != 0, b != a, preds[b] == 1 { found = (a, b, args); break }
        }
        guard let (a, b, args) = found else { return changed }
        var rename: [IRValue: IRValue] = [:]
        for (p, v) in zip(f.blocks[b].params, args) { rename[p] = v }
        f.blocks[a].insts += f.blocks[b].insts
        f.blocks[a].term = f.blocks[b].term
        f.blocks[b] = IRBlock()          // now unreachable
        applyRename(&f, rename)
        _ = removeUnreachable(&f)
        changed = true
    }
}

/// Removes instructions whose results are never used, and block parameters nobody reads.
func removeDeadCode(_ f: inout IRFunction) -> Bool {
    let nv = f.valueTypes.count
    var defInst = [(Int, Int)?](repeating: nil, count: nv)
    var defParam = [(Int, Int)?](repeating: nil, count: nv)
    var incoming: [[[IRValue]]] = Array(repeating: [], count: f.blocks.count)
    for (bi, b) in f.blocks.enumerated() {
        for (j, p) in b.params.enumerated() { defParam[p] = (bi, j) }
        for (ii, inst) in b.insts.enumerated() { if let r = inst.result { defInst[r] = (bi, ii) } }
        _ = mapEdges(b.term) { t, a in incoming[t].append(a); return a }
    }
    var live = Set<IRValue>()
    var work: [IRValue] = []
    func mark(_ v: IRValue) { if live.insert(v).inserted { work.append(v) } }
    for b in f.blocks {
        for inst in b.insts where !inst.isRemovableIfUnused { inst.args.forEach(mark) }
        switch b.term {
        case .condBr(let c, _, _, _, _): mark(c)
        case .ret(let v): if let v = v { mark(v) }
        default: break
        }
    }
    f.blocks[0].params.forEach(mark)
    while let v = work.popLast() {
        if let (bi, ii) = defInst[v] { f.blocks[bi].insts[ii].args.forEach(mark) }
        if let (bi, j) = defParam[v], bi != 0 { for e in incoming[bi] { mark(e[j]) } }
    }
    var changed = false
    var dropParams: [BlockID: Set<Int>] = [:]
    for bi in f.blocks.indices {
        let before = f.blocks[bi].insts.count
        f.blocks[bi].insts = f.blocks[bi].insts.filter { $0.result == nil || live.contains($0.result!) || !$0.isRemovableIfUnused }
        if f.blocks[bi].insts.count != before { changed = true }
        if bi == 0 { continue }
        for (j, p) in f.blocks[bi].params.enumerated() where !live.contains(p) { dropParams[bi, default: []].insert(j) }
    }
    if !dropParams.isEmpty {
        changed = true
        for (bi, js) in dropParams {
            f.blocks[bi].params = f.blocks[bi].params.enumerated().filter { !js.contains($0.offset) }.map { $0.element }
        }
        for bi in f.blocks.indices {
            f.blocks[bi].term = mapEdges(f.blocks[bi].term) { t, args in
                guard let js = dropParams[t] else { return args }
                return args.enumerated().filter { !js.contains($0.offset) }.map { $0.element }
            }
        }
    }
    return changed
}
