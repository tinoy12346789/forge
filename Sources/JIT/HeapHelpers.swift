import Foundation

// C-callable helpers for the memory operations of generated code. A helper that can fail records the
// trap in the runtime context and returns 0; the generated code checks the context after the call.

/// Names of runtime functions, and compile options shared by all functions of a module.
final class JITSymbols {
    var names: [String] = []
    var stressSafepoints = false
    /// Per record layout: the header of a new object when it can be allocated inline, else nil.
    var allocHeaders: [UInt64?] = []
    /// Header of an array object (a 3-word record), or nil when arrays are not allocated inline.
    var arrayHeader: UInt64?
    func index(_ n: String) -> Int {
        if let i = names.firstIndex(of: n) { return i }
        names.append(n)
        return names.count - 1
    }
}

private func fail(_ ctx: UnsafeMutableRawPointer, _ error: Error) {
    let t = (error as? Trap) ?? Trap.internalError("\(error)")
    ctx.storeBytes(of: UInt(jitOwner(ctx).traps.code(t)), toByteOffset: JITContextOffset.trapCode, as: UInt.self)
}

private let hAlloc: @convention(c) (UnsafeMutableRawPointer, Int64) -> UInt64 = { ctx, layout in
    let b = jitOwner(ctx)
    do { return try b.heap.allocRecord(b.ev.layoutTypes[Int(layout)]) } catch { fail(ctx, error); return 0 }
}

private let hArrayNew: @convention(c) (UnsafeMutableRawPointer, Int64, Int64) -> UInt64 = { ctx, count, code in
    let b = jitOwner(ctx)
    let h = b.heap
    if count < 0 { fail(ctx, Trap.internalError("negative array length")); return 0 }
    do {
        let elem = IRType.fromCode(Int(code))
        let storage = h.newHandle(try h.allocArray(elem == .ref ? Heap.refArrayType : Heap.wordArrayType, count: Int(count)))
        let header = try h.allocRecord(b.ev.arrayType)
        h.setWord(header, 0, UInt64(count))
        h.setRef(header, 1, storage.ref)
        return header
    } catch { fail(ctx, error); return 0 }
}

private let hSetRef: @convention(c) (UnsafeMutableRawPointer, UInt64, Int64, UInt64) -> Void = { ctx, obj, slot, v in
    jitOwner(ctx).heap.setRef(obj, Int(slot), v)
}

private let hRuntime: @convention(c) (UnsafeMutableRawPointer, Int64, UnsafePointer<UInt64>, Int64) -> UInt64 = { ctx, name, argv, argc in
    let b = jitOwner(ctx)
    let i = Int(name)
    if b.rtCache.count <= i { b.rtCache += Array(repeating: nil, count: i + 1 - b.rtCache.count) }
    if b.rtCache[i] == nil { b.rtCache[i] = b.ev.runtime[b.symbols.names[i]] }
    let args = Array(UnsafeBufferPointer(start: argv, count: Int(argc)))
    guard let fn = b.rtCache[i] else {
        fail(ctx, Trap.internalError("no runtime function \(b.symbols.names[Int(name)])")); return 0
    }
    do { return try fn(b.ev, args) ?? 0 } catch { fail(ctx, error); return 0 }
}

private let hSafepoint: @convention(c) (UnsafeMutableRawPointer) -> Void = { ctx in jitOwner(ctx).heap.collectMinor() }

enum JITHeapHelper {
    static let alloc = unsafeBitCast(hAlloc, to: UInt.self)
    static let arrayNew = unsafeBitCast(hArrayNew, to: UInt.self)
    static let setRef = unsafeBitCast(hSetRef, to: UInt.self)
    static let runtime = unsafeBitCast(hRuntime, to: UInt.self)
    static let safepoint = unsafeBitCast(hSafepoint, to: UInt.self)
}
