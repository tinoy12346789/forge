import Foundation

// Forge SSA intermediate representation.
// Functions are lists of basic blocks. Blocks take parameters instead of using phi nodes, and
// branches pass arguments. Every value is defined exactly once and has one of four types.
// Unit has no value: a unit-returning call or function has no result.

enum IRType: Hashable, CustomStringConvertible {
    case i64, f64, bool, ref
    var description: String {
        switch self { case .i64: return "i64"; case .f64: return "f64"; case .bool: return "bool"; case .ref: return "ref" }
    }
    /// Stable small integer, used for the `attr` field of array instructions.
    var code: Int { switch self { case .i64: return 0; case .f64: return 1; case .bool: return 2; case .ref: return 3 } }
    static func fromCode(_ c: Int) -> IRType { [IRType.i64, .f64, .bool, .ref][c] }
}

typealias IRValue = Int
typealias BlockID = Int

enum IRConst: Equatable {
    case i64(Int64), f64(Double), bool(Bool), null
    var type: IRType {
        switch self { case .i64: return .i64; case .f64: return .f64; case .bool: return .bool; case .null: return .ref }
    }
    static func == (a: IRConst, b: IRConst) -> Bool {
        switch (a, b) {
        case (.i64(let x), .i64(let y)): return x == y
        case (.f64(let x), .f64(let y)): return x.bitPattern == y.bitPattern
        case (.bool(let x), .bool(let y)): return x == y
        case (.null, .null): return true
        default: return false
        }
    }
}

enum OpCode: String {
    case const
    // i64
    case iadd, isub, imul, isdiv, isrem, iand, ior, ixor, ishl, ishr, ineg
    // f64
    case fadd, fsub, fmul, fdiv, fneg
    // comparisons (result bool)
    case ieq, ine, ilt, ile, igt, ige
    case feq, fne, flt, fle, fgt, fge
    case beq, bne, req, rne
    // bool
    case bnot, band, bor
    // conversions
    case i2f, f2i, b2i
    case select              // select cond, a, b
    // checks (trap when violated)
    case checkDivisor        // traps DivideByZero if the i64 is 0
    case checkIndex          // checkIndex index, length: traps IndexOutOfRange unless 0 <= index < length
    // memory. attr is a layout index (alloc), a slot index (load, store) or an element type code (array ops)
    case alloc, load, store
    case arrayNew, arrayLen, arrayLoad, arrayStore
    // calls. attr is a function index (call) or a signature index (callIndirect)
    case call, callIndirect, callRuntime
    case safepoint
    // debug builds only: marks a statement boundary. line is the source line, attr indexes module.debugSites, and the
    // args are the values of the variables in scope (one per site entry). The JIT does not compile it.
    case dbg
}

/// A variable a `dbg` instruction reports: its name and its Forge type (for reading the value from the heap).
struct DebugVarInfo {
    var name: String
    var type: Type
}

struct Inst {
    var op: OpCode
    var args: [IRValue]
    var result: IRValue?
    var imm: IRConst?        // const
    var attr: Int = 0
    var layout: Int = -1     // load and store: the layout of the object being accessed
    var name: String = ""    // runtime function name
    var line: Int = 0        // source line, for the debugger

    var isRemovableIfUnused: Bool {
        switch op {
        case .store, .arrayStore, .checkDivisor, .checkIndex, .call, .callIndirect, .callRuntime, .safepoint, .dbg: return false
        default: return true
        }
    }
    var isPure: Bool {
        switch op {
        case .load, .arrayLen, .arrayLoad, .alloc, .arrayNew: return false
        default: return isRemovableIfUnused
        }
    }
}

enum Terminator {
    case br(BlockID, [IRValue])
    case condBr(IRValue, BlockID, [IRValue], BlockID, [IRValue])
    case ret(IRValue?)
    case trap(Trap)
    case unreachable

    var successors: [BlockID] {
        switch self {
        case .br(let b, _): return [b]
        case .condBr(_, let a, _, let b, _): return [a, b]
        default: return []
        }
    }
    var operands: [IRValue] {
        switch self {
        case .br(_, let a): return a
        case .condBr(let c, _, let a, _, let b): return [c] + a + b
        case .ret(let v): return v.map { [$0] } ?? []
        default: return []
        }
    }
    func mapOperands(_ f: (IRValue) -> IRValue) -> Terminator {
        switch self {
        case .br(let b, let a): return .br(b, a.map(f))
        case .condBr(let c, let x, let a, let y, let b): return .condBr(f(c), x, a.map(f), y, b.map(f))
        case .ret(let v): return .ret(v.map(f))
        default: return self
        }
    }
}

struct IRBlock {
    var params: [IRValue] = []
    var insts: [Inst] = []
    var term: Terminator = .unreachable
    var hasTerminator = false
}

struct IRSig: Equatable {
    var params: [IRType]
    var ret: IRType?
}

struct IRLayout {
    var name: String
    var slots: [IRType]
}

struct IRFunction {
    var name: String
    var sig: IRSig
    var valueTypes: [IRType] = []
    var blocks: [IRBlock] = []
    var entry: BlockID { 0 }
}

struct IRModule {
    var functions: [IRFunction] = []
    var layouts: [IRLayout] = []
    var signatures: [IRSig] = []
    var runtimeSigs: [String: IRSig] = [:]
    var strings: [String] = []          // string literals, referenced by index from str_lit
    var globals: [IRType] = []          // one slot per global variable, in declaration order
    var debugSites: [[DebugVarInfo]] = []  // debug builds: the variables each `dbg` instruction reports
    var entry = "main"                  // function to run: main, or a wrapper that initialises globals first
    mutating func sigIndex(_ s: IRSig) -> Int {
        if let i = signatures.firstIndex(of: s) { return i }
        signatures.append(s)
        return signatures.count - 1
    }
    func functionIndex(_ name: String) -> Int? { functions.firstIndex { $0.name == name } }
}

/// Builds one function. IRBlock 0 is the entry block and takes the function's parameters.
final class FunctionBuilder {
    var fn: IRFunction
    var current: BlockID = 0
    var line = 0

    init(name: String, sig: IRSig) {
        fn = IRFunction(name: name, sig: sig)
        let e = newBlock(sig.params)
        precondition(e.block == 0)
    }

    @discardableResult
    func newBlock(_ params: [IRType]) -> (block: BlockID, params: [IRValue]) {
        var b = IRBlock()
        for t in params { b.params.append(newValue(t)) }
        fn.blocks.append(b)
        return (fn.blocks.count - 1, b.params)
    }

    func newValue(_ t: IRType) -> IRValue {
        fn.valueTypes.append(t)
        return fn.valueTypes.count - 1
    }

    func type(_ v: IRValue) -> IRType { fn.valueTypes[v] }
    func params(of b: BlockID) -> [IRValue] { fn.blocks[b].params }
    var isTerminated: Bool { fn.blocks[current].hasTerminator }

    @discardableResult
    func emit(_ op: OpCode, _ args: [IRValue] = [], result: IRType? = nil, attr: Int = 0,
              imm: IRConst? = nil, name: String = "", layout: Int = -1) -> IRValue? {
        precondition(!fn.blocks[current].hasTerminator, "emit after terminator in \(fn.name)")
        let r = result.map { newValue($0) }
        fn.blocks[current].insts.append(Inst(op: op, args: args, result: r, imm: imm, attr: attr, layout: layout, name: name, line: line))
        return r
    }

    func const(_ c: IRConst) -> IRValue { emit(.const, result: c.type, imm: c)! }
    func i(_ v: Int64) -> IRValue { const(.i64(v)) }
    func f(_ v: Double) -> IRValue { const(.f64(v)) }
    func b(_ v: Bool) -> IRValue { const(.bool(v)) }
    func bin(_ op: OpCode, _ a: IRValue, _ b: IRValue) -> IRValue {
        let t: IRType
        switch op {
        case .iadd, .isub, .imul, .isdiv, .isrem, .iand, .ior, .ixor, .ishl, .ishr: t = .i64
        case .fadd, .fsub, .fmul, .fdiv: t = .f64
        case .band, .bor: t = .bool
        default: t = .bool   // comparisons
        }
        return emit(op, [a, b], result: t)!
    }

    func terminate(_ t: Terminator) {
        precondition(!fn.blocks[current].hasTerminator)
        fn.blocks[current].term = t
        fn.blocks[current].hasTerminator = true
    }
    func br(_ to: BlockID, _ args: [IRValue] = []) { terminate(.br(to, args)) }
    func condBr(_ c: IRValue, _ t: BlockID, _ ta: [IRValue] = [], _ e: BlockID, _ ea: [IRValue] = []) {
        terminate(.condBr(c, t, ta, e, ea))
    }
    func ret(_ v: IRValue? = nil) { terminate(.ret(v)) }
    func trap(_ t: Trap) { terminate(.trap(t)) }
    func finish() -> IRFunction { fn }
}
