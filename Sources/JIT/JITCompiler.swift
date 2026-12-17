import Foundation

// First JIT code generator: every IR value lives in its own 8-byte slot of a frame on a separate
// value stack, and each instruction loads its operands, computes, and stores the result.
// Slow but simple, and it makes every value visible to the garbage collector and the debugger.
//
// Register use (all callee-saved, so C helpers preserve them):
//   x19 frame base (value stack)     x20 runtime context       x21 function table
//   x22 value stack limit            x23 call depth            x24 trampoline stack pointer
// Scratch: x0-x15, x16/x17 (large offsets, call targets), d0-d3.
// Frame layout: slot 0 holds the function index; value v lives in slot v + 1.
// A call writes the arguments into the callee's parameter slots, which start right after the caller's frame.
// Return values travel in x0 (floats as their bit pattern).

enum JITError: Error { case unsupported(String) }

enum JITContextOffset {
    static let trapCode = 0, frameTop = 8, fnTable = 16, stackLimit = 24, owner = 32, trapEntry = 40, unwindEntry = 48, allocCell = 56
    static let dbgSerial = 64       // counts calls in debug builds, so each call has its own number
    static let size = 128
}

/// Where the debugger finds the value of a variable in a frame: a frame slot, or a constant.
enum DbgLoc { case slot(Int), const(UInt64) }

/// Maps traps to small integers; the generated code stores the number, the runtime maps it back.
final class TrapTable {
    private(set) var traps: [Trap] = [.divideByZero, .indexOutOfRange, .stackOverflow]
    func code(_ t: Trap) -> Int {
        if let i = traps.firstIndex(of: t) { return i + 1 }
        traps.append(t)
        return traps.count
    }
    func trap(_ code: Int) -> Trap { traps[code - 1] }
}

let jitMaxDepth = 10_000

final class FunctionCodegen {
    let m: IRModule
    let fi: Int
    let f: IRFunction
    let traps: TrapTable
    let symbols: JITSymbols
    private var helperTrapLabel: Int?
    let a = Assembler()
    var frameSlots = 1
    var slotOf: [Int] = []
    var refSlotNumbers: [Int] = []
    let alloc: RegAllocation
    var constBits: [UInt64?]
    var useCount: [Int]
    private var pendingFused: Cond?
    var frameBytes: Int { frameSlots * 8 }
    /// Debug builds: the frame slots that hold the current statement's site and line, and this call's number.
    var dbgSlots: (site: Int, line: Int, serial: Int)?
    /// Debug builds: for each `dbg` site, where to read each variable from.
    var dbgLocations: [Int: [DbgLoc]] = [:]
    /// Debug builds: values that live in registers are copied to a frame slot at each `dbg`, so a caller's
    /// variables can be read while a callee is running. Reference values already have a slot (the collector's).
    private var dbgCopy: [IRValue: Int] = [:]
    private var blockLabels: [Int] = []
    private var trapLabels: [(code: Int, label: Int)] = []
    /// Rarely taken code (slow paths) emitted after the function body.
    private var coldStubs: [() -> Void] = []
    /// The block emitted right after the one being emitted (-1 for the last), so a branch to it is omitted.
    private var nextBlock = -1

    init(module: IRModule, index: Int, traps: TrapTable, symbols: JITSymbols) {
        m = module; fi = index; f = module.functions[index]; self.traps = traps; self.symbols = symbols
        alloc = allocateRegisters(f, module: module, stress: symbols.stressSafepoints)
        constBits = Array(repeating: nil, count: f.valueTypes.count)
        useCount = Array(repeating: 0, count: f.valueTypes.count)
        for b in f.blocks {
            for i in b.insts {
                for x in i.args { useCount[x] += 1 }
                if i.op == .const, let r = i.result {
                    switch i.imm! {
                    case .i64(let x): constBits[r] = UInt64(bitPattern: x)
                    case .f64(let x): constBits[r] = x.bitPattern
                    case .bool(let x): constBits[r] = x ? 1 : 0
                    case .null: constBits[r] = 0
                    }
                }
            }
            for x in b.term.operands { useCount[x] += 1 }
        }
        // Dense frame layout: slot 0 names the function, parameters keep slots 1...n (callers write them),
        // and only values that live in memory (references, spills) get a further slot.
        let n = f.blocks[0].params.count
        slotOf = Array(repeating: -1, count: f.valueTypes.count)
        var next = 1 + n
        for v in 0..<f.valueTypes.count {
            if v < n { slotOf[v] = 1 + v }
            else if constBits[v] == nil && alloc.reg[v] == nil && alloc.freg[v] == nil { slotOf[v] = next; next += 1 }
        }
        var hasDbg = false
        for b in f.blocks { for i in b.insts where i.op == .dbg { hasDbg = true } }
        if hasDbg {
            dbgSlots = (next, next + 1, next + 2)
            next += 3
            for b in f.blocks {
                for i in b.insts where i.op == .dbg {
                    for v in i.args where constBits[v] == nil && slotOf[v] < 0 && dbgCopy[v] == nil { dbgCopy[v] = next; next += 1 }
                    dbgLocations[i.attr] = i.args.map { v in
                        if let k = constBits[v] { return .const(k) }
                        return .slot(slotOf[v] >= 0 ? slotOf[v] : dbgCopy[v]!)
                    }
                }
            }
        }
        frameSlots = next
        refSlotNumbers = (0..<f.valueTypes.count).filter { f.valueTypes[$0] == .ref && slotOf[$0] >= 0 }.map { slotOf[$0] }
    }

    // MARK: slots

    private func slotOffset(_ v: IRValue) -> Int { 8 * slotOf[v] }
    private func load(_ reg: Int, _ v: IRValue) {
        if let k = constBits[v] { a.movImm(reg, k); return }
        if let d = alloc.freg[v] { a.emit(A64.fmovToX(reg, d)); return }
        if let r = alloc.reg[v] { if r != reg { a.emit(A64.mov(reg, r)) }; return }
        let off = slotOffset(v)
        if off <= 32760 { a.emit(A64.ldr(reg, 19, off)) }
        else { a.movImm(16, UInt64(slotOf[v])); a.emit(A64.ldr(reg, 19, index: 16)) }
    }
    private func store(_ reg: Int, _ v: IRValue) {
        if let d = alloc.freg[v] { a.emit(A64.fmovToD(d, reg)); return }
        if let r = alloc.reg[v] { if r != reg { a.emit(A64.mov(r, reg)) }; return }
        let off = slotOffset(v)
        if off <= 32760 { a.emit(A64.str(reg, 19, off)) }
        else { a.movImm(16, UInt64(slotOf[v])); a.emit(A64.str(reg, 19, index: 16)) }
    }
    /// The register holding `v`, loading it into `scratch` if it lives in memory.
    private func use(_ v: IRValue, _ scratch: Int) -> Int {
        if let r = alloc.reg[v] { return r }
        load(scratch, v)
        return scratch
    }
    /// The register a result should be computed into; `commit` stores it if the value lives in memory.
    private func def(_ v: IRValue, _ scratch: Int) -> Int { alloc.reg[v] ?? scratch }
    private func commit(_ v: IRValue, _ r: Int) { if alloc.reg[v] == nil { store(r, v) } }
    /// The d register holding the float `v`, loading it into `scratch` if it is a constant or lives in memory.
    private func useF(_ v: IRValue, _ scratch: Int) -> Int {
        if let d = alloc.freg[v] { return d }
        if let k = constBits[v] {
            if k == 0 { a.emit(A64.fmovToD(scratch, 31)) }
            else { a.movImm(16, k); a.emit(A64.fmovToD(scratch, 16)) }
            return scratch
        }
        let off = slotOffset(v)
        if off <= 32760 { a.emit(A64.ldrD(scratch, 19, off)) }
        else { a.movImm(16, UInt64(slotOf[v])); a.emit(A64.ldrD(scratch, 19, index: 16)) }
        return scratch
    }
    private func defF(_ v: IRValue, _ scratch: Int) -> Int { alloc.freg[v] ?? scratch }
    private func commitF(_ v: IRValue, _ d: Int) {
        if alloc.freg[v] != nil { return }
        let off = slotOffset(v)
        if off <= 32760 { a.emit(A64.strD(d, 19, off)) }
        else { a.movImm(16, UInt64(slotOf[v])); a.emit(A64.strD(d, 19, index: 16)) }
    }
    /// dst = x19 + bytes
    private func addToFrame(_ dst: Int, _ bytes: Int) {
        if bytes < 4096 { a.emit(A64.add(dst, 19, imm: bytes)) }
        else { a.movImm(dst, UInt64(bytes)); a.emit(A64.add(dst, 19, dst)) }
    }

    private func trapLabel(_ code: Int) -> Int {
        if let t = trapLabels.first(where: { $0.code == code }) { return t.label }
        let l = a.newLabel()
        trapLabels.append((code, l))
        return l
    }
    private func trapLabel(_ t: Trap) -> Int { trapLabel(traps.code(t)) }

    // MARK: block layout

    /// The order blocks are emitted in. Correctness never depends on it (every terminator branches unless its
    /// target is the next block). Blocks that only trap go last, out of the hot path. A loop whose header tests
    /// the condition is rotated: the header moves behind its latch so the loop ends with the test and the
    /// latch falls into it, saving the unconditional jump back.
    func blockLayout() -> [Int] {
        var order = Array(f.blocks.indices)
        if ProcessInfo.processInfo.environment["FORGE_NO_LAYOUT"] != nil { return order }
        func move(_ b: Int, after anchor: Int) {
            order.removeAll { $0 == b }
            let p = order.firstIndex(of: anchor)! + 1
            order.insert(b, at: p)
        }
        // Rotation: for each unconditional back edge latch -> header (header earlier in the original order).
        var rotated = Set<Int>()
        for latch in f.blocks.indices {
            guard case .br(let h, _) = f.blocks[latch].term, h < latch, h != 0, h != latch,
                  !rotated.contains(h), case .condBr = f.blocks[h].term else { continue }
            rotated.insert(h)
            move(h, after: latch)
        }
        // Cold blocks (they only trap) go to the end.
        func isCold(_ b: Int) -> Bool {
            if b == 0 { return false }
            switch f.blocks[b].term {
            case .trap, .unreachable: return true
            default: return false
            }
        }
        let cold = order.filter(isCold)
        order = order.filter { !isCold($0) } + cold
        return order
    }

    // MARK: function

    func generate() throws -> [UInt32] {
        let params = f.blocks[0].params
        guard params == Array(0..<params.count) else { throw JITError.unsupported("parameters are not values 0..<n in \(f.name)") }
        blockLabels = f.blocks.map { _ in a.newLabel() }
        prologue(paramCount: params.count)
        let layout = blockLayout()
        for (pos, bi) in layout.enumerated() {
            let block = f.blocks[bi]
            nextBlock = pos + 1 < layout.count ? layout[pos + 1] : -1
            a.bind(blockLabels[bi])
            var insts = block.insts
            pendingFused = nil
            if case .condBr(let c, _, _, _, _) = block.term, let last = insts.last, last.result == c,
               useCount[c] == 1, let cond = intCondition(last.op) {
                insts.removeLast()
                for inst in insts { try emit(inst) }
                emitCompareFlags(last)
                pendingFused = cond
            } else {
                for inst in insts { try emit(inst) }
            }
            try terminate(block.term, at: bi)
        }
        for stub in coldStubs { stub() }
        for (code, label) in trapLabels {
            a.bind(label)
            a.emit(A64.movz(16, UInt16(code)))
            a.emit(A64.ldr(17, 20, JITContextOffset.trapEntry))
            a.emit(A64.br(17))
        }
        if let l = helperTrapLabel {
            a.bind(l)
            a.emit(A64.ldr(17, 20, JITContextOffset.unwindEntry))
            a.emit(A64.br(17))
        }
        return a.finish()
    }

    /// Bytes of machine stack used to save the callee-saved registers this function allocates.
    private var saveBytes: Int { ((alloc.usedCalleeSaved.count + alloc.usedCalleeSavedF.count) * 8 + 15) & ~15 }

    private func prologue(paramCount n: Int) {
        a.emit(A64.stpPre(29, 30, A64.sp, -16))
        let saved = alloc.usedCalleeSaved
        if !saved.isEmpty || !alloc.usedCalleeSavedF.isEmpty {
            a.emit(A64.sub(A64.sp, A64.sp, imm: saveBytes))
            var k = 0
            while k < saved.count {
                if k + 1 < saved.count { a.emit(A64.stp(saved[k], saved[k + 1], A64.sp, 8 * k)); k += 2 }
                else { a.emit(A64.str(saved[k], A64.sp, 8 * k)); k += 1 }
            }
            for (j, d) in alloc.usedCalleeSavedF.enumerated() { a.emit(A64.strD(d, A64.sp, 8 * (saved.count + j))) }
        }
        // x23 counts the remaining call depth.
        a.cbz(23, trapLabel(.stackOverflow))
        a.emit(A64.sub(23, 23, imm: 1))
        addToFrame(16, frameBytes)
        a.emit(A64.cmp(16, 22))
        a.bcond(.hi, trapLabel(.stackOverflow))
        a.emit(A64.movz(16, UInt16(fi)))
        a.emit(A64.str(16, 19, 0))
        if let d = dbgSlots {
            // a number for this call, so the debugger can tell one call from the next
            a.emit(A64.ldr(9, 20, JITContextOffset.dbgSerial))
            a.emit(A64.add(9, 9, imm: 1))
            a.emit(A64.str(9, 20, JITContextOffset.dbgSerial))
            storeSlotWord(9, d.serial)
        }
        // Only reference slots need to start out null: the collector reads them. Other slots are written before use.
        let first = 1 + n
        let refs = (n..<f.valueTypes.count).filter { f.valueTypes[$0] == .ref && slotOf[$0] >= 0 }
        if refs.count <= 16 {
            for v in refs { a.emit(A64.str(A64.xzr, 19, slotOffset(v))) }
        } else {
            let loop = a.newLabel()
            addToFrame(9, 8 * first)
            addToFrame(10, frameBytes)
            a.bind(loop)
            a.emit(A64.str(A64.xzr, 9, 0))
            a.emit(A64.add(9, 9, imm: 8))
            a.emit(A64.cmp(9, 10))
            a.bcond(.lo, loop)
        }
        for p in 0..<n where alloc.reg[p] != nil { a.emit(A64.ldr(alloc.reg[p]!, 19, slotOffset(p))) }
        for p in 0..<n where alloc.freg[p] != nil { a.emit(A64.ldrD(alloc.freg[p]!, 19, slotOffset(p))) }
    }

    private func epilogue() {
        let saved = alloc.usedCalleeSaved
        var k = 0
        while k < saved.count {
            if k + 1 < saved.count { a.emit(A64.ldp(saved[k], saved[k + 1], A64.sp, 8 * k)); k += 2 }
            else { a.emit(A64.ldr(saved[k], A64.sp, 8 * k)); k += 1 }
        }
        for (k, d) in alloc.usedCalleeSavedF.enumerated() { a.emit(A64.ldrD(d, A64.sp, 8 * (saved.count + k))) }
        if !saved.isEmpty || !alloc.usedCalleeSavedF.isEmpty { a.emit(A64.add(A64.sp, A64.sp, imm: saveBytes)) }
        a.emit(A64.add(23, 23, imm: 1))
        a.emit(A64.ldpPost(29, 30, A64.sp, 16))
        a.emit(A64.ret())
    }

    // MARK: instructions

    /// A constant that fits the 12-bit immediate field of add, sub and cmp.
    private func smallImm(_ v: IRValue) -> Int? {
        if let b = constBits[v], b <= 4095 { return Int(b) }
        return nil
    }
    private func intBinary(_ inst: Inst, imm: ((Int, Int, Int) -> UInt32)? = nil, commutes: Bool = false,
                           _ op: (Int, Int, Int) -> UInt32) {
        let d = def(inst.result!, 9)
        if let imm = imm, let k = smallImm(inst.args[1]) {
            a.emit(imm(d, use(inst.args[0], 9), k))
        } else if let imm = imm, commutes, let k = smallImm(inst.args[0]) {
            a.emit(imm(d, use(inst.args[1], 9), k))
        } else {
            let x = use(inst.args[0], 9), y = use(inst.args[1], 10)
            a.emit(op(d, x, y))
        }
        commit(inst.result!, d)
    }
    /// k when the value is the constant 2^k with 1 <= k <= 62.
    private func powerOfTwo(_ v: IRValue) -> Int? {
        guard let b = constBits[v], b > 1, b.nonzeroBitCount == 1, b.trailingZeroBitCount <= 62 else { return nil }
        return b.trailingZeroBitCount
    }
    private func emitCompareFlags(_ inst: Inst) {
        switch inst.op {
        case .feq, .fne, .flt, .fle, .fgt, .fge:
            let x = useF(inst.args[0], 28)
            a.emit(A64.fcmp(x, useF(inst.args[1], 29)))
            return
        default: break
        }
        let x = use(inst.args[0], 9)
        if let k = smallImm(inst.args[1]) { a.emit(A64.cmp(x, imm: k)) }
        else { a.emit(A64.cmp(x, use(inst.args[1], 10))) }
    }
    private func compare(_ inst: Inst, _ c: Cond) {
        let d = def(inst.result!, 9)
        emitCompareFlags(inst)
        a.emit(A64.cset(d, c))
        commit(inst.result!, d)
    }
    private func intCondition(_ op: OpCode) -> Cond? {
        switch op {
        case .ieq, .beq, .req: return .eq
        case .ine, .bne, .rne: return .ne
        case .ilt: return .lt
        case .ile: return .le
        case .igt: return .gt
        case .ige: return .ge
        case .feq: return .eq
        case .fne: return .ne
        case .flt: return .mi
        case .fle: return .ls
        case .fgt: return .gt
        case .fge: return .ge
        default: return nil
        }
    }
    private func floatBinary(_ inst: Inst, _ op: (Int, Int, Int) -> UInt32) {
        let x = useF(inst.args[0], 28), y = useF(inst.args[1], 29), d = defF(inst.result!, 28)
        a.emit(op(d, x, y))
        commitF(inst.result!, d)
    }
    private func floatCompare(_ inst: Inst, _ c: Cond) {
        let x = useF(inst.args[0], 28), y = useF(inst.args[1], 29), d = def(inst.result!, 9)
        a.emit(A64.fcmp(x, y))
        a.emit(A64.cset(d, c))
        commit(inst.result!, d)
    }

    private func emit(_ inst: Inst) throws {
        switch inst.op {
        case .const:
            break
        case .iadd: intBinary(inst, imm: { A64.add($0, $1, imm: $2) }, commutes: true) { A64.add($0, $1, $2) }
        case .isub: intBinary(inst, imm: { A64.sub($0, $1, imm: $2) }) { A64.sub($0, $1, $2) }
        case .imul: intBinary(inst, A64.mul)
        case .isdiv:
            if let k = powerOfTwo(inst.args[1]) {
                let x = use(inst.args[0], 9), d = def(inst.result!, 9)
                a.emit(A64.asr(11, x, imm: 63))
                a.emit(A64.lsr(11, 11, imm: 64 - k))
                a.emit(A64.add(11, x, 11))
                a.emit(A64.asr(d, 11, imm: k))
                commit(inst.result!, d)
            } else { intBinary(inst, A64.sdiv) }
        case .isrem:
            let x = use(inst.args[0], 9), d = def(inst.result!, 9)
            if let k = powerOfTwo(inst.args[1]) {
                a.emit(A64.asr(11, x, imm: 63))
                a.emit(A64.lsr(11, 11, imm: 64 - k))
                a.emit(A64.add(11, x, 11))
                a.movImm(10, UInt64(bitPattern: -(Int64(1) << Int64(k))))
                a.emit(A64.and(11, 11, 10))
                a.emit(A64.sub(d, x, 11))
            } else {
                let y = use(inst.args[1], 10)
                a.emit(A64.sdiv(11, x, y))
                a.emit(A64.msub(d, 11, y, x))
            }
            commit(inst.result!, d)
        case .iand: intBinary(inst, A64.and)
        case .ior: intBinary(inst, A64.orr)
        case .ixor: intBinary(inst, A64.eor)
        case .ishl: intBinary(inst, A64.lslv)
        case .ishr: intBinary(inst, A64.asrv)
        case .ineg:
            load(9, inst.args[0]); a.emit(A64.neg(9, 9)); store(9, inst.result!)
        case .fadd: floatBinary(inst, A64.fadd)
        case .fsub: floatBinary(inst, A64.fsub)
        case .fmul: floatBinary(inst, A64.fmul)
        case .fdiv: floatBinary(inst, A64.fdiv)
        case .fneg:
            let x = useF(inst.args[0], 28), d = defF(inst.result!, 28)
            a.emit(A64.fneg(d, x))
            commitF(inst.result!, d)
        case .ieq, .beq, .req: compare(inst, .eq)
        case .ine, .bne, .rne: compare(inst, .ne)
        case .ilt: compare(inst, .lt)
        case .ile: compare(inst, .le)
        case .igt: compare(inst, .gt)
        case .ige: compare(inst, .ge)
        // After fcmp an unordered pair (NaN) sets C and V, so eq, mi, ls, gt and ge are all false for NaN, and ne is true.
        case .feq: floatCompare(inst, .eq)
        case .fne: floatCompare(inst, .ne)
        case .flt: floatCompare(inst, .mi)
        case .fle: floatCompare(inst, .ls)
        case .fgt: floatCompare(inst, .gt)
        case .fge: floatCompare(inst, .ge)
        case .bnot:
            load(9, inst.args[0]); a.emit(A64.cmp(9, imm: 0)); a.emit(A64.cset(9, .eq)); store(9, inst.result!)
        case .band: intBinary(inst, A64.and)
        case .bor: intBinary(inst, A64.orr)
        case .i2f:
            let x = use(inst.args[0], 9), d = defF(inst.result!, 28)
            a.emit(A64.scvtf(d, x))
            commitF(inst.result!, d)
        case .f2i:
            let x = useF(inst.args[0], 28), d = def(inst.result!, 9)
            a.emit(A64.fcvtzs(d, x))
            commit(inst.result!, d)
        case .b2i:
            load(9, inst.args[0]); store(9, inst.result!)
        case .select:
            load(9, inst.args[0]); load(10, inst.args[1]); load(11, inst.args[2])
            a.emit(A64.cmp(9, imm: 0))
            a.emit(A64.csel(10, 10, 11, .ne))
            store(10, inst.result!)
        case .checkDivisor:
            a.cbz(use(inst.args[0], 9), trapLabel(.divideByZero))
        case .checkIndex:
            let i = use(inst.args[0], 9)
            a.emit(A64.cmp(i, use(inst.args[1], 10)))
            a.bcond(.hs, trapLabel(.indexOutOfRange))   // unsigned compare also catches negative indexes
        case .call:
            try emitCall(inst)
        case .callRuntime:
            try emitRuntimeCall(inst)
        case .dbg:
            emitDbg(inst)
        case .safepoint:
            if symbols.stressSafepoints {
                setFrameTop()
                a.emit(A64.mov(0, 20))
                callHelper(JITHeapHelper.safepoint)
            }
        case .alloc:
            if inst.attr < symbols.allocHeaders.count, let hdr = symbols.allocHeaders[inst.attr] {
                emitInlineAlloc(inst, header: hdr)
            } else {
                setFrameTop()
                a.emit(A64.mov(0, 20)); a.movImm(1, UInt64(inst.attr))
                callHelper(JITHeapHelper.alloc)
                checkHelperTrap()
                store(0, inst.result!)
            }
        case .load:
            let off = 8 + 8 * inst.attr
            guard off <= 32760 else { throw JITError.unsupported("slot offset too large in \(f.name)") }
            let o = use(inst.args[0], 9)
            if f.valueTypes[inst.result!] == .f64 {
                let d = defF(inst.result!, 28)
                a.emit(A64.ldrD(d, o, off))
                commitF(inst.result!, d)
            } else {
                let d = def(inst.result!, 9)
                a.emit(A64.ldr(d, o, off))
                commit(inst.result!, d)
            }
        case .store:
            let off = 8 + 8 * inst.attr
            guard off <= 32760 else { throw JITError.unsupported("slot offset too large in \(f.name)") }
            if m.layouts[inst.layout].slots[inst.attr] == .ref {
                a.emit(A64.mov(0, 20)); load(1, inst.args[0]); a.movImm(2, UInt64(inst.attr)); load(3, inst.args[1])
                callHelper(JITHeapHelper.setRef)
            } else {
                let o = use(inst.args[0], 9)
                if f.valueTypes[inst.args[1]] == .f64 { a.emit(A64.strD(useF(inst.args[1], 28), o, off)) }
                else { a.emit(A64.str(use(inst.args[1], 10), o, off)) }
            }
        case .arrayNew:
            if let hdr = symbols.arrayHeader {
                emitInlineArrayNew(inst, arrayHeader: hdr)
            } else {
                emitArrayNewCall(inst)
            }
        case .arrayLen:
            let o = use(inst.args[0], 9), d = def(inst.result!, 9)
            a.emit(A64.ldr(d, o, 8))
            commit(inst.result!, d)
        case .arrayLoad:
            let o = use(inst.args[0], 9), i = use(inst.args[1], 10)
            a.emit(A64.ldr(11, o, 16))
            a.emit(A64.add(11, 11, imm: 8))
            if f.valueTypes[inst.result!] == .f64 {
                let d = defF(inst.result!, 28)
                a.emit(A64.ldrD(d, 11, index: i))
                commitF(inst.result!, d)
            } else {
                let d = def(inst.result!, 9)
                a.emit(A64.ldr(d, 11, index: i))
                commit(inst.result!, d)
            }
        case .arrayStore:
            load(9, inst.args[0]); load(10, inst.args[1]); load(11, inst.args[2])
            a.emit(A64.ldr(9, 9, 16))
            if IRType.fromCode(inst.attr) == .ref {
                a.emit(A64.mov(0, 20)); a.emit(A64.mov(1, 9)); a.emit(A64.mov(2, 10)); a.emit(A64.mov(3, 11))
                callHelper(JITHeapHelper.setRef)
            } else {
                a.emit(A64.add(9, 9, imm: 8))
                a.emit(A64.str(11, 9, index: 10))
            }
        case .callIndirect:
            addToFrame(15, frameBytes)
            for (i, arg) in inst.args.enumerated() {
                load(9, arg)
                a.emit(A64.str(9, 15, 8 * (1 + i)))
            }
            load(9, inst.args[0])
            a.emit(A64.ldr(9, 9, 8))
            a.emit(A64.mov(19, 15))
            a.emit(A64.ldr(17, 21, index: 9))
            a.emit(A64.blr(17))
            if frameBytes < 4096 { a.emit(A64.sub(19, 19, imm: frameBytes)) }
            else { a.movImm(16, UInt64(frameBytes)); a.emit(A64.sub(19, 19, 16)) }
            if let r = inst.result { store(0, r) }
        }
    }

    private func emitCall(_ inst: Inst) throws {
        let callee = m.functions[inst.attr]
        let params = callee.blocks[0].params
        guard params.count == inst.args.count else { throw JITError.unsupported("argument count mismatch calling \(callee.name)") }
        let fb = frameBytes
        if fb < 4096 && fb + 8 * (1 + params.count) <= 32760 {
            // Write the arguments straight into the callee's frame, then move the frame base.
            for (p, arg) in zip(params, inst.args) {
                if let fd = alloc.freg[arg] { a.emit(A64.strD(fd, 19, fb + 8 * (1 + p))) }
                else { a.emit(A64.str(use(arg, 9), 19, fb + 8 * (1 + p))) }
            }
            a.emit(A64.add(19, 19, imm: fb))
        } else {
            addToFrame(15, fb)
            for (p, arg) in zip(params, inst.args) {
                load(9, arg)
                a.emit(A64.str(9, 15, 8 * (1 + p)))
            }
            a.emit(A64.mov(19, 15))
        }
        if inst.attr * 8 <= 32760 { a.emit(A64.ldr(17, 21, inst.attr * 8)) }
        else { a.movImm(17, UInt64(inst.attr)); a.emit(A64.ldr(17, 21, index: 17)) }
        a.emit(A64.blr(17))
        if frameBytes < 4096 { a.emit(A64.sub(19, 19, imm: frameBytes)) }
        else { a.movImm(16, UInt64(frameBytes)); a.emit(A64.sub(19, 19, 16)) }
        if let r = inst.result { store(0, r) }
    }

    // MARK: helper calls

    /// Publishes the end of the current frame so the collector knows which frames are live.
    /// Allocates a small record from the eden bump pointer: top and limit live in a cell shared with the heap.
    /// Eden memory is not pre-zeroed, so the slots are cleared here. Anything unusual (eden full, a stress mode)
    /// takes the out-of-line path through the runtime helper, which can collect.
    private func emitInlineAlloc(_ inst: Inst, header: UInt64) {
        let words = max(2, 1 + m.layouts[inst.attr].slots.count)
        let slow = a.newLabel(), done = a.newLabel()
        a.emit(A64.ldr(2, 20, JITContextOffset.allocCell))
        a.emit(A64.ldp(0, 1, 2, 0))
        a.emit(A64.add(3, 0, imm: words * 8))
        a.emit(A64.cmp(3, 1))
        a.bcond(.hi, slow)
        a.emit(A64.str(3, 2, 0))
        a.movImm(1, header)
        a.emit(A64.str(1, 0, 0))
        var k = 1
        while k + 1 < words { a.emit(A64.stp(A64.xzr, A64.xzr, 0, 8 * k)); k += 2 }
        if k < words { a.emit(A64.str(A64.xzr, 0, 8 * k)) }
        a.bind(done)
        store(0, inst.result!)
        let layout = inst.attr
        coldStubs.append { [unowned self] in
            self.a.bind(slow)
            self.setFrameTop()
            self.a.emit(A64.mov(0, 20)); self.a.movImm(1, UInt64(layout))
            self.callHelper(JITHeapHelper.alloc)
            self.checkHelperTrap()
            self.a.b(done)
        }
    }

    private func emitArrayNewCall(_ inst: Inst) {
        setFrameTop()
        a.emit(A64.mov(0, 20)); load(1, inst.args[0]); a.movImm(2, UInt64(inst.attr))
        callHelper(JITHeapHelper.arrayNew)
        checkHelperTrap()
        store(0, inst.result!)
    }

    /// An array is a 3-word object (header, length, storage reference) plus a storage object of
    /// max(2, 1 + length) words. For lengths up to 1000 both come from one bump of the eden pointer: the
    /// array object first, the storage right behind it. A negative or larger length, a full eden, or a stress
    /// mode takes the runtime helper (which reports the trap or collects).
    private func emitInlineArrayNew(_ inst: Inst, arrayHeader: UInt64) {
        let slow = a.newLabel(), done = a.newLabel(), loop = a.newLabel(), zeroed = a.newLabel()
        let storageType = IRType.fromCode(inst.attr) == .ref ? Heap.refArrayType : Heap.wordArrayType
        let cnt = use(inst.args[0], 9)
        a.emit(A64.cmp(cnt, imm: 1000))
        a.bcond(.hi, slow)                          // unsigned: negative lengths are huge
        a.emit(A64.ldr(2, 20, JITContextOffset.allocCell))
        a.emit(A64.ldp(0, 1, 2, 0))                 // x0 = top, x1 = limit
        a.emit(A64.add(10, cnt, imm: 1))            // x10 = storage words = max(2, count + 1)
        a.emit(A64.movz(11, 2))
        a.emit(A64.cmp(10, 11))
        a.emit(A64.csel(10, 10, 11, .hs))
        a.movImm(11, 3)
        a.emit(A64.lslv(11, 10, 11))                // x11 = storage bytes
        a.emit(A64.add(11, 11, imm: 24))
        a.emit(A64.add(3, 0, 11))                   // x3 = new top
        a.emit(A64.cmp(3, 1))
        a.bcond(.hi, slow)
        a.emit(A64.str(3, 2, 0))
        // array object: header, length, storage reference
        a.movImm(1, arrayHeader)
        a.emit(A64.str(1, 0, 0))
        a.emit(A64.str(cnt, 0, 8))
        a.emit(A64.add(11, 0, imm: 24))             // x11 = storage object
        a.emit(A64.str(11, 0, 16))
        // storage header: type << 40 | words << 8
        a.movImm(1, 8)
        a.emit(A64.lslv(10, 10, 1))
        a.movImm(1, UInt64(storageType) << 40)
        a.emit(A64.orr(1, 1, 10))
        a.emit(A64.str(1, 11, 0))
        // clear the storage slots: x1 runs from storage + 8 up to the new top
        a.emit(A64.add(1, 11, imm: 8))
        a.bind(loop)
        a.emit(A64.cmp(1, 3))
        a.bcond(.hs, zeroed)
        a.emit(A64.str(A64.xzr, 1, 0))
        a.emit(A64.add(1, 1, imm: 8))
        a.b(loop)
        a.bind(zeroed)
        a.bind(done)
        store(0, inst.result!)
        coldStubs.append { [unowned self] in
            self.a.bind(slow)
            self.emitArrayNewCallNoStore(inst)
            self.a.b(done)
        }
    }
    private func emitArrayNewCallNoStore(_ inst: Inst) {
        setFrameTop()
        a.emit(A64.mov(0, 20)); load(1, inst.args[0]); a.movImm(2, UInt64(inst.attr))
        callHelper(JITHeapHelper.arrayNew)
        checkHelperTrap()
    }

    private func storeSlotWord(_ reg: Int, _ slot: Int) {
        let off = 8 * slot
        if off <= 32760 { a.emit(A64.str(reg, 19, off)) }
        else { a.movImm(16, UInt64(slot)); a.emit(A64.str(reg, 19, index: 16)) }
    }

    /// A statement marker of a debug build. It records where the program is (site and line) and the variables that
    /// live in registers into this frame, then calls the debugger's hook, which may keep the program waiting.
    /// The hook gets the frame base and the call depth; everything else it reads from the frames, as the collector does.
    private func emitDbg(_ inst: Inst) {
        guard let d = dbgSlots else { return }
        a.movImm(9, UInt64(inst.attr)); storeSlotWord(9, d.site)
        a.movImm(9, UInt64(inst.line)); storeSlotWord(9, d.line)
        for v in inst.args { if let s = dbgCopy[v] { load(9, v); storeSlotWord(9, s) } }
        setFrameTop()
        addToFrame(15, frameBytes)
        a.emit(A64.str(19, 15, 0))
        a.emit(A64.str(23, 15, 8))
        a.emit(A64.mov(0, 20))
        a.movImm(1, UInt64(symbols.index("__dbg")))
        a.emit(A64.mov(2, 15))
        a.movImm(3, 2)
        callHelper(JITHeapHelper.runtime)
        checkHelperTrap()
    }

    private func setFrameTop() {
        addToFrame(16, frameBytes)
        a.emit(A64.str(16, 20, JITContextOffset.frameTop))
    }
    private func callHelper(_ address: UInt) {
        a.movImm(17, UInt64(address))
        a.emit(A64.blr(17))
    }
    private func checkHelperTrap() {
        let l: Int
        if let h = helperTrapLabel { l = h } else { l = a.newLabel(); helperTrapLabel = l }
        a.emit(A64.ldr(9, 20, JITContextOffset.trapCode))
        a.cbnz(9, l)
    }

    /// A runtime function without a direct helper: arguments go to scratch space above the frame and the
    /// runtime table of the reference evaluator does the work.
    private func emitGenericRuntimeCall(_ inst: Inst) {
        setFrameTop()
        addToFrame(15, frameBytes)
        for (i, arg) in inst.args.enumerated() {
            load(9, arg)
            a.emit(A64.str(9, 15, 8 * i))
        }
        a.emit(A64.mov(0, 20))
        a.movImm(1, UInt64(symbols.index(inst.name)))
        a.emit(A64.mov(2, 15))
        a.movImm(3, UInt64(inst.args.count))
        callHelper(JITHeapHelper.runtime)
        checkHelperTrap()
        if let r = inst.result { store(0, r) }
    }

    private func emitRuntimeCall(_ inst: Inst) throws {
        if jitInlineMath.contains(inst.name), inst.args.count == 1, let res = inst.result {
            let x = useF(inst.args[0], 28), d = defF(res, 28)
            switch inst.name {
            case "sqrt": a.emit(A64.fsqrt(d, x))
            case "floor": a.emit(A64.frintm(d, x))
            default: a.emit(A64.fabs(d, x))
            }
            commitF(res, d)
            return
        }
        guard let h = jitHelpers[inst.name] else {
            guard IREvaluator.dataRuntimeSigs[inst.name] != nil else { throw JITError.unsupported("runtime function \(inst.name)") }
            emitGenericRuntimeCall(inst)
            return
        }
        var intReg = h.needsContext ? 1 : 0
        var fpReg = 0
        for arg in inst.args {
            if f.valueTypes[arg] == .f64 {
                load(9, arg); a.emit(A64.fmovToD(fpReg, 9)); fpReg += 1
            } else {
                load(intReg, arg); intReg += 1
            }
        }
        if h.needsContext { a.emit(A64.mov(0, 20)) }
        a.movImm(17, UInt64(h.address))
        a.emit(A64.blr(17))
        if let r = inst.result {
            if f.valueTypes[r] == .f64 { a.emit(A64.fmovToX(0, 0)) }
            store(0, r)
        }
    }

    // MARK: control flow

    /// Moves the edge arguments into the target block's parameter slots. All values are read before any is written.
    private func edge(_ to: BlockID, _ args: [IRValue]) {
        let pairs = zip(f.blocks[to].params, args).filter { $0.0 != $0.1 }
        if pairs.isEmpty { return }
        let temps = [0, 1, 2, 3, 9, 10, 11, 15]
        func fast(_ p: (IRValue, IRValue)) -> Bool {
            if alloc.reg[p.0] != nil { return alloc.reg[p.1] != nil || constBits[p.1] != nil }
            if alloc.freg[p.0] != nil { return alloc.freg[p.1] != nil || constBits[p.1] != nil }
            return false
        }
        if pairs.allSatisfy(fast) {
            // Every destination is a register and every source a register or constant: parallel moves
            // sequenced directly, using x9 (or d31 for floats) only to break cycles.
            func sequence(_ list: [(dst: Int, src: Int)], temp: Int, _ mov: (Int, Int) -> UInt32) {
                var moves = list.filter { $0.dst != $0.src }
                while !moves.isEmpty {
                    if let k = moves.firstIndex(where: { m in !moves.contains { $0.src == m.dst } }) {
                        a.emit(mov(moves[k].dst, moves[k].src))
                        moves.remove(at: k)
                    } else {
                        let d = moves[0].dst
                        a.emit(mov(temp, d))
                        for k in moves.indices where moves[k].src == d { moves[k].src = temp }
                    }
                }
            }
            sequence(pairs.compactMap { p in
                guard let d = alloc.reg[p.0], let s = alloc.reg[p.1] else { return nil }
                return (d, s)
            }, temp: 9) { A64.mov($0, $1) }
            sequence(pairs.compactMap { p in
                guard let d = alloc.freg[p.0], let s = alloc.freg[p.1] else { return nil }
                return (d, s)
            }, temp: 31) { A64.fmov($0, $1) }
            for p in pairs where constBits[p.1] != nil {
                if let d = alloc.reg[p.0] { load(d, p.1) } else if let d = alloc.freg[p.0] { _ = useF(p.1, d) }
            }
            return
        }
        if pairs.count == 1 {
            let s = use(pairs[0].1, 9)
            store(s, pairs[0].0)
        } else if pairs.count <= temps.count {
            for (i, p) in pairs.enumerated() { load(temps[i], p.1) }
            for (i, p) in pairs.enumerated() { store(temps[i], p.0) }
        } else {
            let bytes = (pairs.count * 8 + 15) & ~15
            a.emit(A64.sub(A64.sp, A64.sp, imm: bytes))
            for (i, p) in pairs.enumerated() { load(9, p.1); a.emit(A64.str(9, A64.sp, 8 * i)) }
            for (i, p) in pairs.enumerated() { a.emit(A64.ldr(9, A64.sp, 8 * i)); store(9, p.0) }
            a.emit(A64.add(A64.sp, A64.sp, imm: bytes))
        }
    }

    private func terminate(_ t: Terminator, at bi: Int) throws {
        switch t {
        case .br(let to, let args):
            edge(to, args)
            if to != nextBlock { a.b(blockLabels[to]) }
        case .condBr(let c, let tb, let ta, let eb, let ea):
            let fused = pendingFused
            pendingFused = nil
            let cr = fused == nil ? use(c, 9) : 0
            func brFalse(_ l: Int) { if let fc = fused { a.bcond(fc.inverted, l) } else { a.cbz(cr, l) } }
            func brTrue(_ l: Int) { if let fc = fused { a.bcond(fc, l) } else { a.cbnz(cr, l) } }
            if ta.isEmpty && ea.isEmpty {
                if tb == nextBlock { brFalse(blockLabels[eb]) }
                else if eb == nextBlock { brTrue(blockLabels[tb]) }
                else { brTrue(blockLabels[tb]); a.b(blockLabels[eb]) }
            } else if tb == nextBlock && eb != nextBlock {
                // The true edge falls into the next block: branch away for the false edge.
                let thenEdge = a.newLabel()
                brTrue(thenEdge)
                edge(eb, ea)
                a.b(blockLabels[eb])
                a.bind(thenEdge)
                edge(tb, ta)
            } else {
                let elseEdge = a.newLabel()
                brFalse(elseEdge)
                edge(tb, ta)
                a.b(blockLabels[tb])
                a.bind(elseEdge)
                edge(eb, ea)
                if eb != nextBlock { a.b(blockLabels[eb]) }
            }
        case .ret(let v):
            if let v = v { load(0, v) }
            epilogue()
        case .trap(let tr):
            a.b(trapLabel(tr))
        case .unreachable:
            a.b(trapLabel(.internalError("reached unreachable in \(f.name)")))
        }
    }
}
