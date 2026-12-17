import Foundation

// Runtime values for the reference interpreter. The interpreter uses Swift's own
// memory management; the garbage collector belongs to the compiled-code runtime.

final class Cell {
    var v: Value
    init(_ v: Value) { self.v = v }
}

final class ArrayObj {
    var items: [Value]
    init(_ items: [Value]) { self.items = items }
}

/// A struct instance (`tag == -1`) or an enum case (`tag` is the case index).
final class Obj {
    let typeName: String
    let tag: Int
    var fields: [Value]
    init(typeName: String, tag: Int, fields: [Value]) {
        self.typeName = typeName; self.tag = tag; self.fields = fields
    }
}

final class Closure {
    let params: [VarInfo]
    let body: Block
    let env: [Int: Cell]
    init(params: [VarInfo], body: Block, env: [Int: Cell]) {
        self.params = params; self.body = body; self.env = env
    }
}

enum Value {
    case int(Int64)
    case float(Double)
    case bool(Bool)
    case unit
    case string(String)
    case array(ArrayObj)
    case tuple([Value])
    case obj(Obj)
    case closure(Closure)
    case fnRef(String)
    case caseFn(String, Int)
}

/// Runtime failures defined by the language (see SPEC.md section 6).
enum Trap: Error, Equatable, CustomStringConvertible {
    case divideByZero, indexOutOfRange, emptyArray, stackOverflow, outOfMemory, timeout
    case matchFailure, uninitializedGlobal, internalError(String)

    var description: String {
        switch self {
        case .divideByZero: return "DivideByZero"
        case .indexOutOfRange: return "IndexOutOfRange"
        case .emptyArray: return "EmptyArray"
        case .stackOverflow: return "StackOverflow"
        case .outOfMemory: return "OutOfMemory"
        case .timeout: return "Timeout"
        case .matchFailure: return "MatchFailure"
        case .uninitializedGlobal: return "UninitializedGlobal"
        case .internalError(let m): return "InternalError(\(m))"
        }
    }
}

/// The single definition of how floats print, shared by `print`, `toString` and every backend.
func formatFloat(_ d: Double) -> String {
    if d.isNaN { return "nan" }
    if d.isInfinite { return d < 0 ? "-inf" : "inf" }
    return "\(d)"
}

func saturatingInt(_ d: Double) -> Int64 {
    if d.isNaN { return 0 }
    if d >= 9.223372036854775807e18 { return Int64.max }
    if d <= -9.223372036854775808e18 { return Int64.min }
    return Int64(d)
}

func utf8Equal(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

struct RunResult {
    var value: Value?
    var trap: Trap?
    var output: String
}

extension Value {
    /// Debug and test rendering. Strings are quoted.
    func show(_ prog: CheckedProgram, depth: Int = 0) -> String {
        if depth > 12 { return "..." }
        switch self {
        case .int(let i): return "\(i)"
        case .float(let d): return formatFloat(d)
        case .bool(let b): return b ? "true" : "false"
        case .unit: return "()"
        case .string(let s): return "\"\(s)\""
        case .array(let a): return "[" + a.items.map { $0.show(prog, depth: depth + 1) }.joined(separator: ", ") + "]"
        case .tuple(let xs): return "(" + xs.map { $0.show(prog, depth: depth + 1) }.joined(separator: ", ") + ")"
        case .closure: return "<closure>"
        case .fnRef(let n): return "<fn \(n)>"
        case .caseFn(let e, let i): return "<case \(prog.enums[e]?.cases[i].name ?? "?")>"
        case .obj(let o):
            if o.tag >= 0 {
                let name = prog.enums[o.typeName]?.cases[o.tag].name ?? "?"
                if o.fields.isEmpty { return name }
                return name + "(" + o.fields.map { $0.show(prog, depth: depth + 1) }.joined(separator: ", ") + ")"
            }
            let names = prog.structs[o.typeName]?.fields.map { $0.name } ?? []
            let parts = zip(names, o.fields).map { "\($0): \($1.show(prog, depth: depth + 1))" }
            return o.typeName + "(" + parts.joined(separator: ", ") + ")"
        }
    }
}

func valuesEqual(_ a: Value, _ b: Value) -> Bool {
    switch (a, b) {
    case (.int(let x), .int(let y)): return x == y
    case (.float(let x), .float(let y)): return x == y
    case (.bool(let x), .bool(let y)): return x == y
    case (.unit, .unit): return true
    case (.string(let x), .string(let y)): return utf8Equal(x, y)
    case (.tuple(let x), .tuple(let y)):
        return x.count == y.count && zip(x, y).allSatisfy { valuesEqual($0, $1) }
    default: return false
    }
}

/// Runs `body` on a thread with a large stack so deep Forge recursion reaches the
/// language's own StackOverflow trap before the host stack runs out.
func onBigStack<T>(_ body: @escaping () -> T) -> T {
    var result: T?
    let sem = DispatchSemaphore(value: 0)
    let t = Thread {
        result = body()
        sem.signal()
    }
    t.stackSize = 1 << 30
    t.start()
    if Thread.isMainThread {
        // Keep the main run loop going while waiting, so work that must happen on the main thread
        // (the self-test's window and view checks) can be handed back to it.
        while sem.wait(timeout: .now() + 0.005) == .timedOut { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005)) }
    } else {
        sem.wait()
    }
    return result!
}
