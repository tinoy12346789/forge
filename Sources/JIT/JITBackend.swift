import Foundation

// Runs IR as machine code. Owns the executable memory, the value stack, the function table and the
// runtime context that generated code reaches through x20.

struct JITHelper {
    var address: UInt
    var needsContext: Bool
}

func jitOwner(_ ctx: UnsafeMutableRawPointer) -> JITBackend {
    Unmanaged<JITBackend>.fromOpaque(ctx.load(fromByteOffset: JITContextOffset.owner, as: UnsafeRawPointer.self)).takeUnretainedValue()
}

private let helperPrintI64: @convention(c) (UnsafeMutableRawPointer, Int64) -> Void = { ctx, v in jitOwner(ctx).ev.output += "\(v)\n" }
private let helperPrintBool: @convention(c) (UnsafeMutableRawPointer, Int64) -> Void = { ctx, v in jitOwner(ctx).ev.output += (v != 0 ? "true" : "false") + "\n" }
private let helperPrintF64: @convention(c) (UnsafeMutableRawPointer, Double) -> Void = { ctx, v in jitOwner(ctx).ev.output += formatFloat(v) + "\n" }
private let helperSqrt: @convention(c) (Double) -> Double = { $0.squareRoot() }
private let helperSin: @convention(c) (Double) -> Double = { sin($0) }
private let helperCos: @convention(c) (Double) -> Double = { cos($0) }
private let helperFloor: @convention(c) (Double) -> Double = { $0.rounded(.down) }
private let helperFabs: @convention(c) (Double) -> Double = { abs($0) }

let jitHelpers: [String: JITHelper] = [
    "print_i64": JITHelper(address: unsafeBitCast(helperPrintI64, to: UInt.self), needsContext: true),
    "print_bool": JITHelper(address: unsafeBitCast(helperPrintBool, to: UInt.self), needsContext: true),
    "print_f64": JITHelper(address: unsafeBitCast(helperPrintF64, to: UInt.self), needsContext: true),
    "sqrt": JITHelper(address: unsafeBitCast(helperSqrt, to: UInt.self), needsContext: false),
    "sin": JITHelper(address: unsafeBitCast(helperSin, to: UInt.self), needsContext: false),
    "cos": JITHelper(address: unsafeBitCast(helperCos, to: UInt.self), needsContext: false),
    "floor": JITHelper(address: unsafeBitCast(helperFloor, to: UInt.self), needsContext: false),
    "fabs": JITHelper(address: unsafeBitCast(helperFabs, to: UInt.self), needsContext: false),
]

/// True when every instruction in the module is one the JIT can compile today.
func jitSupports(_ m: IRModule) -> Bool {
    for f in m.functions {
        for b in f.blocks {
            for i in b.insts {
                switch i.op {
                case .callRuntime:
                    if jitHelpers[i.name] == nil && IREvaluator.dataRuntimeSigs[i.name] == nil { return false }
                default: break
                }
            }
        }
    }
    return true
}

final class JITBackend {
    let module: IRModule
    fileprivate let ctx: UnsafeMutableRawPointer
    let stack: UnsafeMutableRawPointer
    var stackBase: UnsafeMutableRawPointer { stack }
    var frameTopValue: UInt { ctx.load(fromByteOffset: JITContextOffset.frameTop, as: UInt.self) }
    private let stackSize = 32 << 20
    private let table: UnsafeMutablePointer<UInt>
    private let mem: ExecutableMemory
    let traps = TrapTable()
    let symbols: JITSymbols
    let ev: IREvaluator
    var heap: Heap { ev.heap }
    var output: String { get { ev.output } set { ev.output = newValue } }
    var refSlots: [[Int]] = []
    var frameWords: [Int] = []
    var rtCache: [IREvaluator.RuntimeFn?] = []
    /// Debug builds: where each function keeps its site and line, and where each site's variables are.
    var dbgFrameSlots: [Int: (site: Int, line: Int, serial: Int)] = [:]
    var dbgLocs: [Int: [DbgLoc]] = [:]
    /// Called at every statement marker with the frame base and the call depth. It may wait (the program is stopped
    /// meanwhile) and may throw to stop the program.
    var debugHook: ((UInt, Int) throws -> Void)?
    private var trampoline: UnsafeMutableRawPointer!
    private(set) var codeBytes = 0

    init(module: IRModule, heap: Heap = Heap(), stressSafepoints: Bool = false) throws {
        self.module = module
        symbols = JITSymbols()
        symbols.stressSafepoints = stressSafepoints
        let evaluator = IREvaluator(module: module, heap: heap)
        ev = evaluator
        var headers: [UInt64?] = []
        for (i, layout) in module.layouts.enumerated() {
            let w = max(2, 1 + layout.slots.count)
            let off = ProcessInfo.processInfo.environment["FORGE_NO_INLINE_ALLOC"] != nil
            headers.append(w <= 16 && !off ? Hdr.make(words: w, type: evaluator.layoutTypes[i], age: 0, old: false) : nil)
        }
        symbols.allocHeaders = headers
        if ProcessInfo.processInfo.environment["FORGE_NO_INLINE_ALLOC"] == nil {
            symbols.arrayHeader = Hdr.make(words: 3, type: evaluator.arrayType, age: 0, old: false)
        }
        guard let mem = ExecutableMemory(size: 4 << 20) else { throw JITError.unsupported("cannot map executable memory") }
        self.mem = mem
        ctx = UnsafeMutableRawPointer.allocate(byteCount: JITContextOffset.size, alignment: 16)
        ctx.initializeMemory(as: UInt8.self, repeating: 0, count: JITContextOffset.size)
        let s = mmap(nil, stackSize, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        guard s != MAP_FAILED, let sp = s else { throw JITError.unsupported("cannot map the value stack") }
        stack = sp
        table = UnsafeMutablePointer<UInt>.allocate(capacity: max(1, module.functions.count))
        table.initialize(repeating: 0, count: max(1, module.functions.count))
        ctx.storeBytes(of: UInt(bitPattern: table), toByteOffset: JITContextOffset.fnTable, as: UInt.self)
        ctx.storeBytes(of: UInt(bitPattern: heap.allocCell), toByteOffset: JITContextOffset.allocCell, as: UInt.self)
        ctx.storeBytes(of: UInt(bitPattern: stack) + UInt(stackSize), toByteOffset: JITContextOffset.stackLimit, as: UInt.self)
        refSlots = Array(repeating: [], count: module.functions.count)
        frameWords = Array(repeating: 1, count: module.functions.count)
        try buildTrampoline()
        let evRoots = heap.rootProvider
        heap.rootProvider = { [unowned self] visit in evRoots?(visit); self.visitFrames(visit) }
        ev.runtime["__dbg"] = { [unowned self] _, a in
            if let hook = self.debugHook { try hook(UInt(a[0]), jitMaxDepth - Int(a[1])) }
            return nil
        }
        for i in module.functions.indices {
            let cg = FunctionCodegen(module: module, index: i, traps: traps, symbols: symbols)
            let code = try cg.generate()
            if let d = cg.dbgSlots { dbgFrameSlots[i] = d; dbgLocs.merge(cg.dbgLocations) { x, _ in x } }
            refSlots[i] = cg.refSlotNumbers
            frameWords[i] = cg.frameSlots
            if let path = ProcessInfo.processInfo.environment["FORGE_JIT_DUMP"], module.functions[i].name == (ProcessInfo.processInfo.environment["FORGE_JIT_FN"] ?? "main") {
                let text = code.map { String(format: ".inst 0x%08x\n", $0) }.joined()
                try? text.write(toFile: path, atomically: true, encoding: .utf8)
            }
            guard let p = mem.install(code) else { throw JITError.unsupported("code region is full") }
            table[i] = UInt(bitPattern: p)
            codeBytes += code.count * 4
        }
    }

    deinit {
        munmap(stack, stackSize)
        table.deallocate()
        ctx.deallocate()
    }

    /// Entry stub called from Swift: (ctx, function address, frame base) -> x0.
    /// Saves the callee-saved registers and sets up the registers generated code relies on.
    /// A trap jumps to `trapEntry`, which records the code, resets the stack pointer and returns.
    private func buildTrampoline() throws {
        let a = Assembler()
        let exit = a.newLabel(), trap = a.newLabel()
        a.emit(A64.stpPre(29, 30, A64.sp, -176))
        a.emit(A64.stp(19, 20, A64.sp, 16))
        a.emit(A64.stp(21, 22, A64.sp, 32))
        a.emit(A64.stp(23, 24, A64.sp, 48))
        a.emit(A64.stp(25, 26, A64.sp, 64))
        a.emit(A64.stp(27, 28, A64.sp, 80))
        for k in 0..<4 { a.emit(A64.stpD(8 + 2 * k, 9 + 2 * k, A64.sp, 96 + 16 * k)) }
        a.emit(A64.mov(20, 0))
        a.emit(A64.mov(19, 2))
        a.emit(A64.ldr(21, 20, JITContextOffset.fnTable))
        a.emit(A64.ldr(22, 20, JITContextOffset.stackLimit))
        a.movImm(23, UInt64(jitMaxDepth))
        a.emit(A64.add(24, A64.sp, imm: 0))
        a.emit(A64.mov(16, 1))
        a.emit(A64.blr(16))
        a.bind(exit)
        for k in 0..<4 { a.emit(A64.ldpD(8 + 2 * k, 9 + 2 * k, A64.sp, 96 + 16 * k)) }
        a.emit(A64.ldp(27, 28, A64.sp, 80))
        a.emit(A64.ldp(25, 26, A64.sp, 64))
        a.emit(A64.ldp(23, 24, A64.sp, 48))
        a.emit(A64.ldp(21, 22, A64.sp, 32))
        a.emit(A64.ldp(19, 20, A64.sp, 16))
        a.emit(A64.ldpPost(29, 30, A64.sp, 176))
        a.emit(A64.ret())
        a.bind(trap)
        a.emit(A64.str(16, 20, JITContextOffset.trapCode))
        let unwind = a.newLabel()
        a.bind(unwind)
        a.emit(A64.add(A64.sp, 24, imm: 0))
        a.emit(A64.movz(0, 0))
        a.b(exit)
        let trapOffset = a.offset(of: trap)
        let unwindOffset = a.offset(of: unwind)
        guard let p = mem.install(a.finish()) else { throw JITError.unsupported("code region is full") }
        trampoline = p
        ctx.storeBytes(of: UInt(bitPattern: p) + UInt(trapOffset), toByteOffset: JITContextOffset.trapEntry, as: UInt.self)
        ctx.storeBytes(of: UInt(bitPattern: p) + UInt(unwindOffset), toByteOffset: JITContextOffset.unwindEntry, as: UInt.self)
        ctx.storeBytes(of: UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque()), toByteOffset: JITContextOffset.owner, as: UInt.self)
    }

    /// Runs a function by name. Arguments are raw words, as for the reference evaluator.
    func run(_ name: String, _ args: [UInt64] = []) -> IREvalResult {
        guard let fi = module.functionIndex(name) else {
            return IREvalResult(value: nil, output: output, trap: .internalError("no function \(name)"), steps: 0)
        }
        let base = stack.assumingMemoryBound(to: UInt64.self)
        for (i, a) in args.enumerated() { base[1 + i] = a }
        ctx.storeBytes(of: 0, toByteOffset: JITContextOffset.trapCode, as: UInt.self)
        ctx.storeBytes(of: UInt(bitPattern: stack), toByteOffset: JITContextOffset.frameTop, as: UInt.self)
        typealias Entry = @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer) -> UInt64
        let entry = unsafeBitCast(trampoline, to: Entry.self)
        let v = entry(ctx, UnsafeRawPointer(bitPattern: table[fi])!, stack)
        ctx.storeBytes(of: UInt(bitPattern: stack), toByteOffset: JITContextOffset.frameTop, as: UInt.self)
        let code = Int(ctx.load(fromByteOffset: JITContextOffset.trapCode, as: UInt.self))
        if code != 0 { return IREvalResult(value: nil, output: output, trap: traps.trap(code), steps: 0) }
        return IREvalResult(value: module.functions[fi].sig.ret == nil ? nil : v, output: output, trap: nil, steps: 0)
    }
}
