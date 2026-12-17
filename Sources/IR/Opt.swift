import Foundation

// Optimization driver. Runs the passes until nothing changes (at most 20 rounds).
// Every pass keeps the observable behaviour: results, output and traps.

struct OptStats {
    var rounds = 0
    var instsBefore = 0
    var instsAfter = 0
}

func instCount(_ f: IRFunction) -> Int { f.blocks.reduce(0) { $0 + $1.insts.count } }

func optimize(_ f: IRFunction, stats: UnsafeMutablePointer<OptStats>? = nil) -> IRFunction {
    var f = f
    var s = OptStats()
    s.instsBefore = instCount(f)
    for _ in 0..<20 {
        s.rounds += 1
        var changed = false
        if foldConstants(&f) { changed = true }
        if removeUnreachable(&f) { changed = true }
        if removeTrivialParams(&f) { changed = true }
        if mergeBlocks(&f) { changed = true }
        if eliminateRedundancy(&f) { changed = true }
        if removeDeadCode(&f) { changed = true }
        if !changed { break }
    }
    s.instsAfter = instCount(f)
    stats?.pointee = s
    return f
}

/// Optimizes every function, and inlines small calls between them (see Inline.swift). Cleaning up first makes callees
/// smaller, so more of them qualify; cleaning up again after inlining folds the copied bodies into their callers.
/// The module's function indices do not change.
func optimize(_ m: IRModule) -> IRModule {
    var out = m
    out.functions = m.functions.map { optimize($0) }
    let limits = InlineLimits()
    for _ in 0..<limits.rounds {
        let (inlined, changed) = inlineCalls(out, limits: limits)
        if !changed { break }
        out = inlined
        out.functions = out.functions.map { optimize($0) }
    }
    return out
}
