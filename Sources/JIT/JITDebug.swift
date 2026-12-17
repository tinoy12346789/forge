import Foundation

// Reading a stopped program's frames, for the debugger. A debug build keeps, in every frame, the site and line of the
// statement it is on, and its variables (see `emitDbg`). Frames are contiguous on the value stack, and slot 0 of each
// names its function, so the call stack is found the way the collector finds the roots.

struct JITDebugFrame {
    let fn: Int
    let base: UInt
    let site: Int
    let line: Int
    let serial: Int      // the number of this call; every call of every function has its own
}

extension JITBackend {
    private func word(_ base: UInt, _ slot: Int) -> UInt64 { UnsafePointer<UInt64>(bitPattern: base + UInt(8 * slot))!.pointee }

    /// The frame that starts at `base`, if its function was compiled for debugging.
    func debugFrame(at base: UInt) -> JITDebugFrame? {
        let fi = Int(word(base, 0))
        guard fi >= 0, fi < module.functions.count, let d = dbgFrameSlots[fi] else { return nil }
        return JITDebugFrame(fn: fi, base: base, site: Int(word(base, d.site)), line: Int(word(base, d.line)), serial: Int(word(base, d.serial)))
    }

    /// Every live frame, outermost first.
    func debugFrames() -> [JITDebugFrame] {
        var out: [JITDebugFrame] = []
        var p = UInt(bitPattern: stackBase)
        let top = frameTopValue
        while p < top {
            let fi = Int(word(p, 0))
            if let f = debugFrame(at: p) { out.append(f) }
            p += UInt(8 * frameWords[fi])
        }
        return out
    }

    /// The values of the variables of the statement `frame` is on, in the order of `module.debugSites[frame.site]`.
    func debugValues(_ frame: JITDebugFrame) -> [UInt64] {
        guard let locs = dbgLocs[frame.site] else { return [] }
        return locs.map { loc in
            switch loc {
            case .const(let k): return k
            case .slot(let s): return word(frame.base, s)
            }
        }
    }
}
