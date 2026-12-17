import Foundation

// Inlining: a call to a small function is replaced by a copy of the function's body.
//
// The call splits its block in two. The first half ends by branching into the copy of the callee's entry block (whose
// parameters are replaced by the call's arguments); every `ret` in the copy branches to the second half, a new block
// whose parameter is the call's result. Nothing else about the caller changes, so values keep their meaning.
//
// What is inlined: a callee of at most `maxCalleeInsts` instructions and `maxCalleeBlocks` blocks, into a caller that
// stays under `maxCallerInsts`. The callee and the caller must both be outside every call cycle. That keeps the depth of
// recursion exactly what the interpreter sees: a recursive program overflows the stack at the same depth, optimised or
// not, because no frame of a recursive function disappears. A function that calls through a closure (`callIndirect`) is
// treated as if it could call any function, since the call graph cannot say which closure runs.
//
// Debug builds are not optimised, so a callee with `dbg` markers never comes here (it is skipped to be safe).

struct InlineLimits {
    var maxCalleeInsts = 40
    var maxCalleeBlocks = 8
    var maxCallerInsts = 1500
    var rounds = 3
}

/// For each function: can it reach itself through calls (counting indirect calls as calls to everything)?
func callCycles(_ m: IRModule) -> [Bool] {
    let n = m.functions.count
    var edges = Array(repeating: Set<Int>(), count: n)
    for (i, f) in m.functions.enumerated() {
        for b in f.blocks {
            for inst in b.insts {
                if inst.op == .call, inst.attr >= 0, inst.attr < n { edges[i].insert(inst.attr) }
                if inst.op == .callIndirect { for j in 0..<n { edges[i].insert(j) } }
            }
        }
    }
    var cyclic = Array(repeating: false, count: n)
    for start in 0..<n {
        var seen = Set<Int>()
        var stack = Array(edges[start])
        while let x = stack.popLast() {
            if x == start { cyclic[start] = true; break }
            if seen.insert(x).inserted { stack.append(contentsOf: edges[x]) }
        }
    }
    return cyclic
}

private func canInline(_ g: IRFunction, _ limits: InlineLimits) -> Bool {
    if g.blocks.count > limits.maxCalleeBlocks || instCount(g) > limits.maxCalleeInsts { return false }
    for b in g.blocks {
        for inst in b.insts where inst.op == .dbg { return false }
        // the entry block's parameters are replaced by the arguments, which needs the entry to have no way back in
        if b.term.successors.contains(0) { return false }
    }
    return true
}

/// Inlines eligible calls in the whole module. The function list keeps its order, so function indices stay valid.
/// Returns the new module and whether anything changed.
func inlineCalls(_ m: IRModule, limits: InlineLimits = InlineLimits()) -> (IRModule, Bool) {
    var out = m
    let cyclic = callCycles(m)
    let eligible: [Bool] = m.functions.enumerated().map { !cyclic[$0.offset] && canInline($0.element, limits) }
    var changed = false
    for fi in out.functions.indices where !cyclic[fi] {
        var f = out.functions[fi]
        var again = true
        while again {
            again = false
            search: for bi in f.blocks.indices {
                for (k, inst) in f.blocks[bi].insts.enumerated() where inst.op == .call {
                    let gi = inst.attr
                    guard gi != fi, gi >= 0, gi < m.functions.count, eligible[gi] else { continue }
                    let g = m.functions[gi]     // the callee as it was before this round: it is not changed by it
                    guard instCount(f) + instCount(g) <= limits.maxCallerInsts, inst.args.count == g.blocks[0].params.count else { continue }
                    splice(&f, block: bi, at: k, callee: g)
                    changed = true
                    again = true
                    break search
                }
            }
        }
        out.functions[fi] = f
    }
    return (out, changed)
}

/// Replaces the call at `insts[k]` of block `bi` with a copy of `g`.
private func splice(_ f: inout IRFunction, block bi: Int, at k: Int, callee g: IRFunction) {
    let call = f.blocks[bi].insts[k]
    let cont = f.blocks.count                     // the block that continues after the call
    let base = cont + 1                           // where the copy of the callee's blocks starts

    var tail = IRBlock()
    tail.params = call.result.map { [$0] } ?? []  // the call's result is now a block parameter
    tail.insts = Array(f.blocks[bi].insts[(k + 1)...])
    tail.term = f.blocks[bi].term
    tail.hasTerminator = true

    f.blocks[bi].insts.removeSubrange(k...)
    f.blocks[bi].term = .br(base, [])
    f.blocks[bi].hasTerminator = true
    f.blocks.append(tail)

    var map = [IRValue](repeating: -1, count: g.valueTypes.count)
    for (p, a) in zip(g.blocks[0].params, call.args) { map[p] = a }
    for v in 0..<g.valueTypes.count where map[v] < 0 {
        map[v] = f.valueTypes.count
        f.valueTypes.append(g.valueTypes[v])
    }

    for (j, b) in g.blocks.enumerated() {
        var nb = IRBlock()
        nb.params = j == 0 ? [] : b.params.map { map[$0] }
        for var inst in b.insts {
            inst.args = inst.args.map { map[$0] }
            if let r = inst.result { inst.result = map[r] }
            nb.insts.append(inst)
        }
        switch b.term {
        case .br(let t, let a): nb.term = .br(base + t, a.map { map[$0] })
        case .condBr(let c, let x, let xa, let y, let ya): nb.term = .condBr(map[c], base + x, xa.map { map[$0] }, base + y, ya.map { map[$0] })
        case .ret(let v): nb.term = .br(cont, tail.params.isEmpty ? [] : (v.map { [map[$0]] } ?? []))
        case .trap, .unreachable: nb.term = b.term
        }
        nb.hasTerminator = true
        f.blocks.append(nb)
    }
}
