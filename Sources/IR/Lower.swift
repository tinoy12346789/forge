import Foundation

// Lowering from the type-checked syntax tree to SSA IR.
//
// - Generic functions are monomorphised: each distinct set of type arguments becomes one IR function.
// - Local variables are tracked in an environment of current SSA values. Joins and loop headers take
//   block parameters for exactly the outer variables that the construct assigns.
// - Unit and Never values have no IR value (nil). Aggregates, strings, arrays and closures are refs.

struct LowerError: Error, CustomStringConvertible {
    var message: String
    init(_ m: String) { message = m }
    var description: String { message }
}

struct LoopCtx {
    var continueTarget: BlockID
    var exit: BlockID
    var ids: [Int]            // variables carried through both targets, in parameter order
}

final class Lowerer {
    let prog: CheckedProgram
    var module = IRModule()
    private var instances: [String: Int] = [:]
    var wrappers: [String: Int] = [:]
    var globalIndex: [String: Int] = [:]
    var uniqueCounter = 0
    private var queue: [(index: Int, info: FnInfo, subst: [String: Type])] = []
    private var registered = Set<String>()
    /// Set to build for the debugger: statements get `dbg` markers with line numbers taken from this source.
    var debugSource: SourceFile?

    init(_ prog: CheckedProgram) {
        self.prog = prog
        module.runtimeSigs = Lowerer.runtimeSignatures()
    }

    /// Lowers the entry function and everything reachable from it.
    func lower(entry: String = "main") throws -> IRModule {
        guard let f = prog.fns[entry], !f.isBuiltin, f.typeParams.isEmpty else {
            throw LowerError("no entry function '\(entry)'")
        }
        var inits: [GlobalDecl] = []
        for item in prog.module.items {
            if case .global(let g) = item, let gi = prog.globals[g.name] {
                globalIndex[g.name] = module.globals.count
                module.globals.append(slotType(gi.type))
                inits.append(g)
            }
        }
        let mainIndex = try instance(f, [])
        module.entry = entry
        if !inits.isEmpty {
            // The entry wrapper initialises the globals, then runs the program.
            try lowerGlobalInit(inits)
            let initIndex = module.functions.count - 1
            let sig = module.functions[mainIndex].sig
            let b = FunctionBuilder(name: "__entry", sig: sig)
            b.emit(.call, [], attr: initIndex)
            b.ret(b.emit(.call, b.params(of: 0), result: sig.ret, attr: mainIndex))
            module.functions.append(b.finish())
            module.entry = "__entry"
        }
        while let w = queue.popLast() { try lowerFunction(w.index, w.info, w.subst) }
        return module
    }

    /// Live mode: lowers `frame` and the global initialiser without an entry wrapper, so the host can run the
    /// initialiser once and `frame` many times. Every type kept in the program state gets its layouts, so the
    /// state can be read and written from the host.
    func lowerLive() throws -> IRModule {
        guard let f = prog.fns["frame"], !f.isBuiltin, f.typeParams.isEmpty,
              f.params.count == 1, case .float = f.params[0], case .unit = f.ret
        else { throw LowerError("a live program needs fn frame(t: Float) -> Unit") }
        var inits: [GlobalDecl] = []
        for item in prog.module.items {
            if case .global(let g) = item, let gi = prog.globals[g.name] {
                globalIndex[g.name] = module.globals.count
                module.globals.append(slotType(gi.type))
                inits.append(g)
            }
        }
        _ = try instance(f, [])
        module.entry = "frame"
        if !inits.isEmpty { try lowerGlobalInit(inits) }
        for g in inits { try registerLayouts(prog.globals[g.name]!.type) }
        while let w = queue.popLast() { try lowerFunction(w.index, w.info, w.subst) }
        return module
    }

    /// Makes sure the module has a layout for every record that a value of this type can contain.
    func registerLayouts(_ t: Type) throws {
        guard registered.insert("\(t)").inserted else { return }
        switch t {
        case .array(let e): try registerLayouts(e)
        case .tuple(let es):
            _ = tupleLayout(es)
            for e in es { try registerLayouts(e) }
        case .adt(let n, let a):
            if prog.structs[n] != nil {
                let (_, fields) = try structLayout(n, a)
                for f in fields { try registerLayouts(f) }
            } else if let en = prog.enums[n] {
                for idx in en.cases.indices {
                    let (_, payload) = try enumCaseLayout(n, a, idx)
                    for p in payload { try registerLayouts(p) }
                }
            }
        default: break
        }
    }

    func irType(_ t: Type) -> IRType? {
        switch t {
        case .int: return .i64
        case .float: return .f64
        case .bool: return .bool
        case .unit, .never: return nil
        case .string, .array, .tuple, .fn, .adt: return .ref
        case .param, .tv: return .i64
        }
    }

    /// Returns the index of the instance of `info` for these type arguments, queueing it if new.
    func instance(_ info: FnInfo, _ targs: [Type]) throws -> Int {
        let key = targs.isEmpty ? info.name : "\(info.name)<\(targs.map { "\($0)" }.joined(separator: ","))>"
        if let i = instances[key] { return i }
        var subst: [String: Type] = [:]
        for (n, t) in zip(info.typeParams, targs) { subst[n] = t }
        let params = info.params.map { $0.substituting(subst) }.compactMap(irType)
        let ret = irType(info.ret.substituting(subst))
        let index = module.functions.count
        module.functions.append(IRFunction(name: key, sig: IRSig(params: params, ret: ret)))
        instances[key] = index
        queue.append((index, info, subst))
        return index
    }

    private func lowerFunction(_ index: Int, _ info: FnInfo, _ subst: [String: Type]) throws {
        guard let decl = info.decl else { throw LowerError("function '\(info.name)' has no body") }
        let sig = module.functions[index].sig
        let b = FunctionBuilder(name: module.functions[index].name, sig: sig)
        let ctx = FnCtx(self, b, subst, sig.ret)
        ctx.boxed = boxedVariables(exprsOf(decl.body))
        var k = 0
        for (i, p) in info.params.enumerated() where irType(p.substituting(subst)) != nil {
            ctx.bindLocal(decl.paramInfos[i], b.params(of: 0)[k])
            k += 1
        }
        let v = try ctx.block(decl.body)
        b.ret(ctx.coerce(v, sig.ret))
        module.functions[index] = b.finish()
    }

    static func runtimeSignatures() -> [String: IRSig] {
        var s = IREvaluator.defaultRuntimeSigs.merging(IREvaluator.dataRuntimeSigs) { a, _ in a }
        for n in ["sqrt", "sin", "cos", "floor", "fabs"] { s[n] = IRSig(params: [.f64], ret: .f64) }
        return s
    }
}

final class FnCtx {
    let L: Lowerer
    let b: FunctionBuilder
    let subst: [String: Type]
    let retType: IRType?
    var env: [Int: IRValue] = [:]
    var infos: [Int: VarInfo] = [:]  // the variable behind each id in `env`, for debug builds
    var loops: [LoopCtx] = []
    var boxed: Set<Int> = []         // captured mutable variables, held in shared boxes

    init(_ L: Lowerer, _ b: FunctionBuilder, _ subst: [String: Type], _ ret: IRType?) {
        self.L = L; self.b = b; self.subst = subst; self.retType = ret
    }

    func ty(_ e: Expr) -> Type { e.ty.substituting(subst) }
    func ir(_ t: Type) -> IRType? { L.irType(t) }

    func zero(_ t: IRType) -> IRValue {
        switch t {
        case .i64: return b.i(0)
        case .f64: return b.f(0)
        case .bool: return b.b(false)
        case .ref: return b.const(.null)
        }
    }

    /// A value of type `t` for a position where the real value never exists (after a return, say).
    func coerce(_ v: IRValue?, _ t: IRType?) -> IRValue? {
        guard let t = t else { return nil }
        return v ?? zero(t)
    }

    /// Continues lowering in a fresh block that nothing jumps to, after a terminator.
    func startDead() { b.current = b.newBlock([]).block }

    func carry(_ ids: [Int]) -> [IRValue] { ids.map { env[$0]! } }
    func install(_ ids: [Int], _ params: ArraySlice<IRValue>) { for (id, p) in zip(ids, params) { env[id] = p } }

    /// Outer variables assigned anywhere inside these expressions.
    func assigned(_ roots: [Expr]) -> [Int] {
        var ids = Set<Int>()
        func visit(_ e: Expr) {
            if case .assign(let target, _, _) = e.kind, case .local(let info)? = target.resolution { ids.insert(info.id) }
        }
        for r in roots { walkExpr(r, visit) }
        return ids.filter { env[$0] != nil && !boxed.contains($0) }.sorted()
    }
    func assigned(_ roots: [Expr], _ blocks: [Block]) -> [Int] {
        var all = roots
        for blk in blocks { forEachInBlock(blk) { all.append($0) } }
        return assigned(all)
    }

    /// Conditional with a merge block. The merge takes the result and every variable in `ids`.
    func branch(_ cond: IRValue, ids: [Int], result: IRType?,
                then: () throws -> IRValue?, els: () throws -> IRValue?) throws -> IRValue? {
        let types = ids.map { b.type(env[$0]!) }
        let tb = b.newBlock([]), eb = b.newBlock([])
        let mb = b.newBlock((result.map { [$0] } ?? []) + types)
        b.condBr(cond, tb.block, [], eb.block, [])
        let saved = env
        for k in 0..<2 {
            let blk = k == 0 ? tb.block : eb.block
            b.current = blk
            env = saved
            let v = k == 0 ? try then() : try els()
            var args: [IRValue] = []
            if let r = result { args.append(coerce(v, r)!) }
            args += carry(ids)
            b.br(mb.block, args)
        }
        b.current = mb.block
        env = saved
        install(ids, mb.params.dropFirst(result == nil ? 0 : 1))
        return result == nil ? nil : mb.params[0]
    }
}
