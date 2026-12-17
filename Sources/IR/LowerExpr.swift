import Foundation

extension FnCtx {
    func block(_ blk: Block) throws -> IRValue? {
        let atEntry = scopeSnapshot()
        for s in blk.stmts {
            switch s {
            case .letStmt(_, _, _, let value, let range, let box):
                debugStatement(range)
                let before = scopeSnapshot()
                let v = try expr(value)
                endScope(to: before)             // what the value's own loops and matches declared is out of scope now
                if let info = box.info { bindLocal(info, v) }
            case .expr(let e):
                debugStatement(e.range)
                let before = scopeSnapshot()
                _ = try expr(e)
                endScope(to: before)
            }
        }
        var result: IRValue?
        if let t = blk.tail {
            debugStatement(t.range)
            let before = scopeSnapshot()
            result = try expr(t)
            endScope(to: before)
        }
        endScope(to: atEntry)                    // this block's own variables
        return result
    }

    func expr(_ e: Expr) throws -> IRValue? {
        switch e.kind {
        case .intLit(let x): return b.i(x)
        case .floatLit(let x): return b.f(x)
        case .boolLit(let x): return b.b(x)
        case .stringLit(let s): return stringLit(s)
        case .array(let es): return try arrayLit(e, es)
        case .index(let a, let i): return try indexExpr(a, i)
        case .ident: return try ident(e)
        case .unary(let op, let a): return try unary(op, a)
        case .binary(let op, let l, let r): return try binary(op, l, r, e)
        case .assign(let target, let op, let value): try assign(target, op, value); return nil
        case .call(let callee, let args): return try call(e, callee, args)
        case .cast(let a, _): return try cast(a, e)
        case .tuple(let es): return es.isEmpty ? nil : try tupleExpr(e, es)
        case .field(let base, let name): return try fieldExpr(e, base, name)
        case .match(let s, let arms): return try matchExpr(e, s, arms)
        case .block(let blk): return try block(blk)
        case .closure: return try closureExpr(e)
        case .ifExpr(let c, let t, let el): return try ifExpr(e, c, t, el)
        case .whileLoop(let c, let body): try whileLoop(c, body); return nil
        case .forLoop(_, let lo, let hi, let body, let box): try forLoop(lo, hi, body, box); return nil
        case .returnExpr(let v):
            let r = try v.map { try expr($0) } ?? nil
            b.ret(coerce(r, retType))
            startDead()
            return nil
        case .breakExpr:
            guard let l = loops.last else { throw LowerError("break outside a loop") }
            b.br(l.exit, carry(l.ids)); startDead()
            return nil
        case .continueExpr:
            guard let l = loops.last else { throw LowerError("continue outside a loop") }
            b.br(l.continueTarget, carry(l.ids)); startDead()
            return nil
        default:
            throw LowerError("lowering does not support this expression yet: \(e.kind)")
        }
    }

    // MARK: names and operators

    private func ident(_ e: Expr) throws -> IRValue? {
        switch e.resolution {
        case .local(let info)?:
            return readLocal(e, info)       // nil for unit values
        case .global(let name)?:
            return globalRead(e, name)
        case .function(let name)?:
            return try functionValue(e, name)
        case .enumCase(let en, let idx)?:
            guard case .adt(_, let ta) = ty(e) else { return try caseFunctionValue(e, en, idx) }
            return try makeCase(en, ta, idx, [])
        default:
            throw LowerError("lowering does not support this name yet: \(e.kind)")
        }
    }

    private func unary(_ op: UnaryOp, _ a: Expr) throws -> IRValue? {
        let v = try expr(a)!
        switch op {
        case .not: return b.emit(.bnot, [v], result: .bool)
        case .neg: return ty(a) == .float ? b.emit(.fneg, [v], result: .f64) : b.emit(.ineg, [v], result: .i64)
        }
    }

    private func binary(_ op: BinaryOp, _ l: Expr, _ r: Expr, _ e: Expr) throws -> IRValue? {
        if op == .and || op == .or { return try shortCircuit(op, l, r) }
        let a = try expr(l)!
        let c = try expr(r)!
        return try arith(op, a, c, ty(l))
    }

    func arith(_ op: BinaryOp, _ a: IRValue, _ c: IRValue, _ t: Type) throws -> IRValue {
        switch t {
        case .int:
            let code: OpCode
            switch op {
            case .add: code = .iadd
            case .sub: code = .isub
            case .mul: code = .imul
            case .div, .rem:
                b.emit(.checkDivisor, [c])
                code = op == .div ? .isdiv : .isrem
            case .bitAnd: code = .iand
            case .bitOr: code = .ior
            case .bitXor: code = .ixor
            case .shl: code = .ishl
            case .shr: code = .ishr
            case .eq: code = .ieq
            case .ne: code = .ine
            case .lt: code = .ilt
            case .le: code = .ile
            case .gt: code = .igt
            case .ge: code = .ige
            default: throw LowerError("bad Int operator \(op)")
            }
            return b.bin(code, a, c)
        case .float:
            let code: OpCode
            switch op {
            case .add: code = .fadd
            case .sub: code = .fsub
            case .mul: code = .fmul
            case .div: code = .fdiv
            case .eq: code = .feq
            case .ne: code = .fne
            case .lt: code = .flt
            case .le: code = .fle
            case .gt: code = .fgt
            case .ge: code = .fge
            default: throw LowerError("bad Float operator \(op)")
            }
            return b.bin(code, a, c)
        case .string:
            switch op {
            case .add: return rt("str_concat", [a, c], .ref)!
            case .eq: return rt("str_eq", [a, c], .bool)!
            case .ne: return b.emit(.bnot, [rt("str_eq", [a, c], .bool)!], result: .bool)!
            default: throw LowerError("bad String operator \(op)")
            }
        case .bool:
            switch op {
            case .eq: return b.bin(.beq, a, c)
            case .ne: return b.bin(.bne, a, c)
            default: throw LowerError("bad Bool operator \(op)")
            }
        default:
            throw LowerError("lowering does not support operator \(op) on \(t) yet")
        }
    }

    private func shortCircuit(_ op: BinaryOp, _ l: Expr, _ r: Expr) throws -> IRValue? {
        let lhs = try expr(l)!
        let ids = assigned([r])
        let isAnd = op == .and
        // For `a && b`: the left value decides when it is false. For `a || b`: when it is true.
        return try branch(lhs, ids: ids, result: .bool,
                          then: { isAnd ? try self.expr(r) : lhs },
                          els: { isAnd ? lhs : try self.expr(r) })
    }

    private func cast(_ a: Expr, _ e: Expr) throws -> IRValue? {
        let v = try expr(a)!
        switch (ty(a), ty(e)) {
        case (.int, .float): return b.emit(.i2f, [v], result: .f64)
        case (.float, .int): return b.emit(.f2i, [v], result: .i64)
        case (let x, let y) where x == y: return v
        default: throw LowerError("bad cast from \(ty(a)) to \(ty(e))")
        }
    }

    private func assign(_ target: Expr, _ op: BinaryOp?, _ value: Expr) throws {
        if case .index(let a, let i) = target.kind {
            try indexAssign(a, i, op, value)
            return
        }
        if case .field(let base, let name) = target.kind {
            try fieldAssign(base, name, op, value)
            return
        }
        if case .global(let name)? = target.resolution {
            try globalAssign(name, target, op, value)
            return
        }
        guard case .local(let info)? = target.resolution else {
            throw LowerError("lowering does not support this assignment target yet")
        }
        if try assignBoxed(info, target, op, value) { return }
        let old = env[info.id]
        var v = try expr(value)
        if let op = op, let old = old, let rhs = v { v = try arith(op, old, rhs, ty(target)) }
        if let v = v { env[info.id] = v }
    }

    // MARK: control flow

    private func ifExpr(_ e: Expr, _ c: Expr, _ t: Block, _ el: Expr?) throws -> IRValue? {
        let cond = try expr(c)!
        let ids = assigned([], [t]) + assigned(el.map { [$0] } ?? [])
        let all = Array(Set(ids)).sorted()
        return try branch(cond, ids: all, result: ir(ty(e)),
                          then: { try self.block(t) },
                          els: { try el.map { try self.expr($0) } ?? nil })
    }

    private func whileLoop(_ c: Expr, _ body: Block) throws {
        let ids = assigned([c], [body])
        let types = ids.map { b.type(env[$0]!) }
        let header = b.newBlock(types), bodyB = b.newBlock([]), exit = b.newBlock(types)
        b.br(header.block, carry(ids))
        b.current = header.block
        install(ids, header.params[...])
        let cond = try expr(c)!
        b.condBr(cond, bodyB.block, [], exit.block, carry(ids))
        b.current = bodyB.block
        loops.append(LoopCtx(continueTarget: header.block, exit: exit.block, ids: ids))
        _ = try block(body)
        loops.removeLast()
        b.br(header.block, carry(ids))
        b.current = exit.block
        install(ids, exit.params[...])
    }

    private func forLoop(_ lo: Expr, _ hi: Expr, _ body: Block, _ box: VarInfoBox) throws {
        guard let info = box.info else { throw LowerError("for loop without a variable") }
        let start = try expr(lo)!
        let end = try expr(hi)!
        let ids = assigned([], [body])
        let types = ids.map { b.type(env[$0]!) }
        let header = b.newBlock([.i64] + types), bodyB = b.newBlock([])
        let step = b.newBlock(types), exit = b.newBlock(types)
        b.br(header.block, [start] + carry(ids))
        b.current = header.block
        let i = header.params[0]
        install(ids, header.params.dropFirst())
        env[info.id] = i
        note(info)
        b.condBr(b.bin(.ilt, i, end), bodyB.block, [], exit.block, carry(ids))
        b.current = bodyB.block
        loops.append(LoopCtx(continueTarget: step.block, exit: exit.block, ids: ids))
        _ = try block(body)
        loops.removeLast()
        b.br(step.block, carry(ids))
        b.current = step.block
        install(ids, step.params[...])
        b.br(header.block, [b.bin(.iadd, i, b.i(1))] + carry(ids))
        b.current = exit.block
        install(ids, exit.params[...])
    }

    // MARK: calls

    private func call(_ e: Expr, _ callee: Expr, _ args: [CallArg]) throws -> IRValue? {
        switch callee.resolution {
        case .function(let name)?:
            guard let info = prog(name) else { throw LowerError("unknown function \(name)") }
            let idx = try L.instance(info, callee.typeArgs.map { $0.substituting(subst) })
            var vals: [IRValue] = []
            for a in args { if let v = try expr(a.value) { vals.append(v) } }
            return b.emit(.call, vals, result: ir(ty(e)), attr: idx)
        case .builtin(let name)?:
            return try builtin(name, e, callee, args)
        case .structCtor(let name)?:
            return try structCtor(e, name, args)
        case .enumCase(let en, let idx)?:
            return try enumCall(e, en, idx, args)
        default:
            return try indirectCall(e, callee, args)
        }
    }

    private func prog(_ name: String) -> FnInfo? { L.prog.fns[name] }

    private func builtin(_ name: String, _ e: Expr, _ callee: Expr, _ args: [CallArg]) throws -> IRValue? {
        let vals = try args.map { try expr($0.value) }
        let argTypes = args.map { ty($0.value) }
        func f(_ i: Int) -> IRValue { vals[i]! }
        switch name {
        case "print":
            switch argTypes[0] {
            case .int: b.emit(.callRuntime, [f(0)], name: "print_i64")
            case .float: b.emit(.callRuntime, [f(0)], name: "print_f64")
            case .bool: b.emit(.callRuntime, [f(0)], name: "print_bool")
            case .string: rt("print_str", [f(0)])
            default: throw LowerError("lowering does not support print of \(argTypes[0])")
            }
            return nil
        case "sqrt", "sin", "cos", "floor":
            return b.emit(.callRuntime, [f(0)], result: .f64, name: name)
        case "fract":
            let fl = b.emit(.callRuntime, [f(0)], result: .f64, name: "floor")!
            return b.bin(.fsub, f(0), fl)
        case "abs":
            if argTypes[0] == .float { return b.emit(.callRuntime, [f(0)], result: .f64, name: "fabs") }
            let neg = b.emit(.ineg, [f(0)], result: .i64)!
            return b.emit(.select, [b.bin(.ilt, f(0), b.i(0)), neg, f(0)], result: .i64)
        case "min", "max":
            let lt: OpCode = argTypes[0] == .float ? .flt : .ilt
            let gt: OpCode = argTypes[0] == .float ? .fgt : .igt
            let t: IRType = argTypes[0] == .float ? .f64 : .i64
            // Matches the interpreter: min picks y when y < x, max picks y when y > x.
            let c = b.bin(name == "min" ? lt : gt, f(1), f(0))
            return b.emit(.select, [c, f(1), f(0)], result: t)
        case "mix":
            let d = b.bin(.fsub, f(1), f(0))
            return b.bin(.fadd, f(0), b.bin(.fmul, d, f(2)))
        case "clamp":
            let m = b.emit(.select, [b.bin(.fgt, f(1), f(0)), f(1), f(0)], result: .f64)!
            return b.emit(.select, [b.bin(.flt, m, f(2)), m, f(2)], result: .f64)
        default:
            let r = try dataBuiltin(name, vals, argTypes, e)
            if r.handled { return r.value }
            throw LowerError("lowering does not support the builtin '\(name)' yet")
        }
    }
}
