import Foundation

// Debug builds. When the lowerer has a `debugSource`, every statement is preceded by a `dbg` instruction that
// carries the statement's source line and the current value of every variable in scope. Nothing else changes, so
// the program computes exactly what it would without them (the optimiser is simply not run on a debug build).

extension FnCtx {
    /// Remembers which variable a value in `env` belongs to, so a `dbg` can name it.
    func note(_ info: VarInfo) { infos[info.id] = info }

    /// The variables in scope right now. Only debug builds track this.
    func scopeSnapshot() -> Set<Int> { L.debugSource == nil ? [] : Set(env.keys) }

    /// Forgets variables declared since `snapshot`: they went out of scope, and on the path that follows their values
    /// may not even exist (a `let` inside a loop body has no value once the loop is left). The `dbg` markers only
    /// list what is in `env`, so this keeps them honest. Normal builds are not touched.
    func endScope(to snapshot: Set<Int>) {
        guard L.debugSource != nil else { return }
        for k in Array(env.keys) where !snapshot.contains(k) { env[k] = nil }
    }

    /// Emits the statement marker for a statement that starts at `range`.
    func debugStatement(_ range: SourceRange) {
        guard let src = L.debugSource else { return }
        let line = src.lineCol(range.start).line
        var entries: [(id: Int, info: VarInfo, type: Type, value: IRValue)] = []
        for (id, v) in env {
            guard let info = infos[id] else { continue }
            let t = info.type.substituting(subst)
            guard let irt = ir(t) else { continue }
            var value = v
            // A variable a closure shares lives in a box; report what is in the box.
            if boxed.contains(id), let x = load(v, L.boxLayout(irt), 0, t) { value = x }
            entries.append((id, info, t, value))
        }
        entries.sort { $0.id < $1.id }
        // A later variable with the same name hides the earlier one.
        var seen = Set<String>()
        var kept: [(id: Int, info: VarInfo, type: Type, value: IRValue)] = []
        for e in entries.reversed() where seen.insert(e.info.name).inserted { kept.append(e) }
        kept.reverse()
        let site = L.module.debugSites.count
        L.module.debugSites.append(kept.map { DebugVarInfo(name: $0.info.name, type: $0.type) })
        b.line = line
        b.emit(.dbg, kept.map { $0.value }, attr: site)
    }
}
