import Foundation

// A reference evaluator for the IR. It runs on the real Forge heap, so allocation, the write
// barrier and the garbage collector are exercised the way compiled code will use them.
//
// Every value is one 64-bit word: i64 as is, f64 as its bit pattern, bool as 0 or 1, ref as a heap address.
// Frames live in stable memory and every ref-typed value in a frame is a GC root.
//
// Object conventions:
//  - A layout becomes a heap record with one slot per layout slot (ref slots are traced).
//  - An array is a record { length, storage } where storage is a ref array or word array.
//  - A closure is a record whose slot 0 is the function index; the closure itself is passed as the
//    callee's first argument, so a callIndirect target has the signature [ref] + sig.params.

struct IREvalResult {
    var value: UInt64?
    var output: String
    var trap: Trap?
    var steps: Int
}

final class IREvaluator {
    typealias RuntimeFn = (IREvaluator, [UInt64]) throws -> UInt64?

    let module: IRModule
    let heap: Heap
    var layoutTypes: [Int] = []
    let arrayType: Int
    var runtime: [String: RuntimeFn] = [:]
    var output = ""
    var steps = 0
    var stepBudget: Int
    var maxDepth = 10_000
    var collectAtSafepoints = false
    let globalSlots: UnsafeMutablePointer<UInt64>
    var globalReady: [Bool]
    private var depth = 0
    private var frames: [(regs: UnsafeMutablePointer<UInt64>, types: [IRType])] = []

    /// One call in progress, as the debugger sees it. Kept only while a debug hook is installed.
    struct DebugFrame {
        var fn: Int
        var regs: UnsafeMutablePointer<UInt64>
        var site = -1        // the module.debugSites entry of the last `dbg` this frame ran
        var line = 0
        var args: [IRValue] = []   // the values that last `dbg` reported (registers of this frame)
        let id: Int          // unique per call, so recursion and re-entry are told apart
    }
    /// Called at every `dbg` instruction. The frame's `site` and `line` are already updated.
    var debugHook: ((IREvaluator, Inst) throws -> Void)?
    private(set) var debugStack: [DebugFrame] = []
    private var frameCounter = 0

    static let defaultRuntimeSigs: [String: IRSig] = [
        "print_i64": IRSig(params: [.i64], ret: nil),
        "print_f64": IRSig(params: [.f64], ret: nil),
        "print_bool": IRSig(params: [.bool], ret: nil),
    ]

    init(module: IRModule, heap: Heap = Heap(), stepBudget: Int = 100_000_000) {
        self.module = module
        self.heap = heap
        self.stepBudget = stepBudget
        globalSlots = UnsafeMutablePointer<UInt64>.allocate(capacity: max(1, module.globals.count))
        globalSlots.initialize(repeating: 0, count: max(1, module.globals.count))
        globalReady = Array(repeating: false, count: module.globals.count)
        for l in module.layouts {
            layoutTypes.append(heap.registerRecord(l.name, mask: l.slots.map { $0 == .ref }))
        }
        arrayType = heap.registerRecord("array", mask: [false, true])
        heap.rootProvider = { [unowned self] visit in
            for (i, t) in self.module.globals.enumerated() where t == .ref {
                visit(UInt64(UInt(bitPattern: self.globalSlots + i)))
            }
            for fr in self.frames {
                for (i, t) in fr.types.enumerated() where t == .ref {
                    visit(UInt64(UInt(bitPattern: fr.regs + i)))
                }
            }
        }
        runtime["print_i64"] = { e, a in e.output += "\(Int64(bitPattern: a[0]))\n"; return nil }
        runtime["print_f64"] = { e, a in e.output += formatFloat(Double(bitPattern: a[0])) + "\n"; return nil }
        runtime["print_bool"] = { e, a in e.output += (a[0] != 0 ? "true" : "false") + "\n"; return nil }
        func unary(_ f: @escaping (Double) -> Double) -> RuntimeFn { { _, a in f(Double(bitPattern: a[0])).bitPattern } }
        runtime["sqrt"] = unary { $0.squareRoot() }
        runtime["sin"] = unary { sin($0) }
        runtime["cos"] = unary { cos($0) }
        runtime["floor"] = unary { $0.rounded(.down) }
        runtime["fabs"] = unary { abs($0) }
        installDataRuntime()
    }

    deinit { globalSlots.deallocate() }

    /// Runs a function by name. Arguments are raw words (see the file comment).
    func run(_ name: String, _ args: [UInt64] = []) -> IREvalResult {
        guard let fi = module.functionIndex(name) else {
            return IREvalResult(value: nil, output: output, trap: .internalError("no function \(name)"), steps: steps)
        }
        do {
            let v = try call(fi, args)
            return IREvalResult(value: v, output: output, trap: nil, steps: steps)
        } catch let t as Trap {
            return IREvalResult(value: nil, output: output, trap: t, steps: steps)
        } catch {
            return IREvalResult(value: nil, output: output, trap: .internalError("\(error)"), steps: steps)
        }
    }

    static func word(_ i: Int64) -> UInt64 { UInt64(bitPattern: i) }
    static func word(_ d: Double) -> UInt64 { d.bitPattern }
    static func word(_ b: Bool) -> UInt64 { b ? 1 : 0 }

    private func tick() throws {
        steps += 1
        if steps > stepBudget { throw Trap.timeout }
    }

    func call(_ fi: Int, _ args: [UInt64]) throws -> UInt64? {
        if depth >= maxDepth { throw Trap.stackOverflow }
        depth += 1
        let f = module.functions[fi]
        let n = max(f.valueTypes.count, 1)
        let regs = UnsafeMutablePointer<UInt64>.allocate(capacity: n)
        regs.initialize(repeating: 0, count: n)
        frames.append((regs, f.valueTypes))
        let tracked = debugHook != nil
        if tracked { frameCounter += 1; debugStack.append(DebugFrame(fn: fi, regs: regs, id: frameCounter)) }
        defer { frames.removeLast(); if tracked { debugStack.removeLast() }; regs.deallocate(); depth -= 1 }

        var block = 0
        for (p, a) in zip(f.blocks[0].params, args) { regs[p] = a }
        func transfer(_ to: Int, _ vals: [Int]) {
            let words = vals.map { regs[$0] }
            for (p, w) in zip(f.blocks[to].params, words) { regs[p] = w }
            block = to
        }
        while true {
            let b = f.blocks[block]
            try tick()
            for inst in b.insts {
                try tick()
                try exec(inst, f, regs)
            }
            switch b.term {
            case .br(let t, let a): transfer(t, a)
            case .condBr(let c, let t, let ta, let e, let ea):
                if regs[c] != 0 { transfer(t, ta) } else { transfer(e, ea) }
            case .ret(let v): return v.map { regs[$0] }
            case .trap(let t): throw t
            case .unreachable: throw Trap.internalError("reached unreachable in \(f.name)")
            }
        }
    }

    private func exec(_ inst: Inst, _ f: IRFunction, _ regs: UnsafeMutablePointer<UInt64>) throws {
        @inline(__always) func i(_ k: Int) -> Int64 { Int64(bitPattern: regs[inst.args[k]]) }
        @inline(__always) func d(_ k: Int) -> Double { Double(bitPattern: regs[inst.args[k]]) }
        @inline(__always) func set(_ w: UInt64) { regs[inst.result!] = w }
        @inline(__always) func set(_ b: Bool) { regs[inst.result!] = b ? 1 : 0 }
        switch inst.op {
        case .const:
            switch inst.imm! {
            case .i64(let x): set(UInt64(bitPattern: x))
            case .f64(let x): set(x.bitPattern)
            case .bool(let x): set(x)
            case .null: set(0)
            }
        case .iadd: set(UInt64(bitPattern: i(0) &+ i(1)))
        case .isub: set(UInt64(bitPattern: i(0) &- i(1)))
        case .imul: set(UInt64(bitPattern: i(0) &* i(1)))
        case .isdiv:
            if i(1) == 0 { throw Trap.internalError("division by zero reached without a check") }
            set(UInt64(bitPattern: i(0).dividedReportingOverflow(by: i(1)).partialValue))
        case .isrem:
            if i(1) == 0 { throw Trap.internalError("remainder by zero reached without a check") }
            set(UInt64(bitPattern: i(1) == -1 ? 0 : i(0) % i(1)))
        case .iand: set(regs[inst.args[0]] & regs[inst.args[1]])
        case .ior: set(regs[inst.args[0]] | regs[inst.args[1]])
        case .ixor: set(regs[inst.args[0]] ^ regs[inst.args[1]])
        case .ishl: set(UInt64(bitPattern: i(0) &<< i(1)))
        case .ishr: set(UInt64(bitPattern: i(0) &>> i(1)))
        case .ineg: set(UInt64(bitPattern: 0 &- i(0)))
        case .fadd: set((d(0) + d(1)).bitPattern)
        case .fsub: set((d(0) - d(1)).bitPattern)
        case .fmul: set((d(0) * d(1)).bitPattern)
        case .fdiv: set((d(0) / d(1)).bitPattern)
        case .fneg: set((-d(0)).bitPattern)
        case .ieq: set(i(0) == i(1))
        case .ine: set(i(0) != i(1))
        case .ilt: set(i(0) < i(1))
        case .ile: set(i(0) <= i(1))
        case .igt: set(i(0) > i(1))
        case .ige: set(i(0) >= i(1))
        case .feq: set(d(0) == d(1))
        case .fne: set(d(0) != d(1))
        case .flt: set(d(0) < d(1))
        case .fle: set(d(0) <= d(1))
        case .fgt: set(d(0) > d(1))
        case .fge: set(d(0) >= d(1))
        case .beq, .req: set(regs[inst.args[0]] == regs[inst.args[1]])
        case .bne, .rne: set(regs[inst.args[0]] != regs[inst.args[1]])
        case .bnot: set(regs[inst.args[0]] == 0)
        case .band: set(regs[inst.args[0]] != 0 && regs[inst.args[1]] != 0)
        case .bor: set(regs[inst.args[0]] != 0 || regs[inst.args[1]] != 0)
        case .i2f: set(Double(i(0)).bitPattern)
        case .f2i: set(UInt64(bitPattern: saturatingInt(d(0))))
        case .b2i: set(regs[inst.args[0]])
        case .select: set(regs[inst.args[0]] != 0 ? regs[inst.args[1]] : regs[inst.args[2]])
        case .checkDivisor:
            if i(0) == 0 { throw Trap.divideByZero }
        case .checkIndex:
            if i(0) < 0 || i(0) >= i(1) { throw Trap.indexOutOfRange }
        case .alloc:
            set(try heap.allocRecord(layoutTypes[inst.attr]))
        case .load:
            set(heap.get(regs[inst.args[0]], inst.attr))
        case .store:
            let obj = regs[inst.args[0]], v = regs[inst.args[1]]
            if module.layouts[inst.layout].slots[inst.attr] == .ref { heap.setRef(obj, inst.attr, v) }
            else { heap.setWord(obj, inst.attr, v) }
        case .arrayNew:
            let count = i(0)
            if count < 0 { throw Trap.internalError("negative array length") }
            let elem = IRType.fromCode(inst.attr)
            let storage = heap.newHandle(try heap.allocArray(elem == .ref ? Heap.refArrayType : Heap.wordArrayType, count: Int(count)))
            let header = try heap.allocRecord(arrayType)
            heap.setWord(header, 0, UInt64(count))
            heap.setRef(header, 1, storage.ref)
            set(header)
        case .arrayLen:
            set(heap.get(regs[inst.args[0]], 0))
        case .arrayLoad:
            let arr = regs[inst.args[0]]
            if i(1) < 0 || UInt64(i(1)) >= heap.get(arr, 0) { throw Trap.internalError("unchecked array index") }
            set(heap.get(heap.get(arr, 1), Int(i(1))))
        case .arrayStore:
            let arr = regs[inst.args[0]], v = regs[inst.args[2]]
            if i(1) < 0 || UInt64(i(1)) >= heap.get(arr, 0) { throw Trap.internalError("unchecked array index") }
            let storage = heap.get(arr, 1)
            if IRType.fromCode(inst.attr) == .ref { heap.setRef(storage, Int(i(1)), v) } else { heap.setWord(storage, Int(i(1)), v) }
        case .call:
            let r = try call(inst.attr, inst.args.map { regs[$0] })
            if let res = inst.result { regs[res] = r ?? 0 }
        case .callIndirect:
            let closure = regs[inst.args[0]]
            let target = Int(heap.get(closure, 0))
            let r = try call(target, inst.args.map { regs[$0] })
            if let res = inst.result { regs[res] = r ?? 0 }
        case .callRuntime:
            guard let fn = runtime[inst.name] else { throw Trap.internalError("no runtime function \(inst.name)") }
            let r = try fn(self, inst.args.map { regs[$0] })
            if let res = inst.result { regs[res] = r ?? 0 }
        case .safepoint:
            if collectAtSafepoints { heap.collectMinor() }
        case .dbg:
            if let hook = debugHook, !debugStack.isEmpty {
                debugStack[debugStack.count - 1].site = inst.attr
                debugStack[debugStack.count - 1].line = inst.line
                debugStack[debugStack.count - 1].args = inst.args
                try hook(self, inst)
            }
        }
    }
}
