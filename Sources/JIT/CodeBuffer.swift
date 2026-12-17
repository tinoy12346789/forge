import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Collects instruction words and resolves branches to labels.
final class Assembler {
    private(set) var words: [UInt32] = []
    private var labelPos: [Int?] = []
    private enum Kind { case b, bl, cbz(Int), cbnz(Int), bcond(Cond) }
    private var fixups: [(at: Int, label: Int, kind: Kind)] = []

    /// Offset in bytes of the next instruction.
    var offset: Int { words.count * 4 }

    func emit(_ w: UInt32) { words.append(w) }

    func newLabel() -> Int { labelPos.append(nil); return labelPos.count - 1 }
    func bind(_ l: Int) {
        precondition(labelPos[l] == nil, "label bound twice")
        labelPos[l] = words.count
    }
    func isBound(_ l: Int) -> Bool { labelPos[l] != nil }
    func offset(of l: Int) -> Int { labelPos[l]! * 4 }

    func b(_ l: Int) { fixups.append((words.count, l, .b)); emit(0) }
    func cbz(_ rt: Int, _ l: Int) { fixups.append((words.count, l, .cbz(rt))); emit(0) }
    func cbnz(_ rt: Int, _ l: Int) { fixups.append((words.count, l, .cbnz(rt))); emit(0) }
    func bcond(_ c: Cond, _ l: Int) { fixups.append((words.count, l, .bcond(c))); emit(0) }

    /// Loads any 64-bit constant with the fewest movz/movk/movn instructions.
    func movImm(_ rd: Int, _ value: UInt64) {
        let chunks = (0..<4).map { UInt16(truncatingIfNeeded: value >> UInt64($0 * 16)) }
        let zeros = chunks.filter { $0 == 0 }.count
        let ones = chunks.filter { $0 == 0xFFFF }.count
        if ones > zeros {
            var first = true
            for (i, c) in chunks.enumerated() where c != 0xFFFF {
                if first { emit(A64.movn(rd, ~c, shift: i * 16)); first = false }
                else { emit(A64.movk(rd, c, shift: i * 16)) }
            }
            if first { emit(A64.movn(rd, 0)) }
        } else {
            var first = true
            for (i, c) in chunks.enumerated() where c != 0 {
                if first { emit(A64.movz(rd, c, shift: i * 16)); first = false }
                else { emit(A64.movk(rd, c, shift: i * 16)) }
            }
            if first { emit(A64.movz(rd, 0)) }
        }
    }

    /// Patches every branch and returns the finished code.
    func finish() -> [UInt32] {
        var out = words
        for f in fixups {
            guard let target = labelPos[f.label] else { preconditionFailure("unbound label") }
            let bytes = (target - f.at) * 4
            switch f.kind {
            case .b: out[f.at] = A64.b(bytes)
            case .bl: out[f.at] = A64.bl(bytes)
            case .cbz(let r): out[f.at] = A64.cbz(r, bytes)
            case .cbnz(let r): out[f.at] = A64.cbnz(r, bytes)
            case .bcond(let c): out[f.at] = A64.bcond(c, bytes)
            }
        }
        return out
    }
}

/// A region of memory that can hold generated code. Writing and executing are toggled per thread.
final class ExecutableMemory {
    let base: UnsafeMutableRawPointer
    let size: Int
    private(set) var used = 0

    init?(size: Int = 1 << 20) {
        let flags = MAP_PRIVATE | MAP_ANON | MAP_JIT
        let p = mmap(nil, size, PROT_READ | PROT_WRITE | PROT_EXEC, flags, -1, 0)
        if p == MAP_FAILED || p == nil { return nil }
        base = p!
        self.size = size
    }
    deinit { munmap(base, size) }

    /// Copies code into the region and returns its address, or nil if the region is full.
    func install(_ code: [UInt32]) -> UnsafeMutableRawPointer? {
        let bytes = code.count * 4
        let start = (used + 15) & ~15
        if start + bytes > size { return nil }
        pthread_jit_write_protect_np(0)
        code.withUnsafeBytes { memcpy(base + start, $0.baseAddress!, bytes) }
        pthread_jit_write_protect_np(1)
        sys_icache_invalidate(base + start, bytes)
        used = start + bytes
        return base + start
    }
}
