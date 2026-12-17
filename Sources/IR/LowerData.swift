import Foundation

// Strings and arrays.

extension Lowerer {
    func stringIndex(_ s: String) -> Int {
        if let i = module.strings.firstIndex(of: s) { return i }
        module.strings.append(s)
        return module.strings.count - 1
    }
}

extension FnCtx {
    @discardableResult
    func rt(_ name: String, _ args: [IRValue], _ result: IRType? = nil) -> IRValue? {
        b.emit(.callRuntime, args, result: result, name: name)
    }

    func stringLit(_ s: String) -> IRValue {
        rt("str_lit", [b.i(Int64(L.stringIndex(s)))], .ref)!
    }

    private func elemType(_ t: Type) throws -> Type {
        guard case .array(let el) = t else { throw LowerError("expected an array, found \(t)") }
        return el
    }

    private func code(_ el: Type) -> Int { L.slotType(el).code }

    func arrayLit(_ e: Expr, _ es: [Expr]) throws -> IRValue? {
        let el = try elemType(ty(e))
        let vals = try es.map { try expr($0) }
        let arr = b.emit(.arrayNew, [b.i(Int64(es.count))], result: .ref, attr: code(el))!
        let slot = L.slotType(el)
        for (i, v) in vals.enumerated() {
            b.emit(.arrayStore, [arr, b.i(Int64(i)), v ?? zero(slot)], attr: code(el))
        }
        return arr
    }

    /// Evaluates `a[i]` operands and bounds-checks the index.
    private func checkedIndex(_ arr: IRValue, _ idx: IRValue) {
        let len = b.emit(.arrayLen, [arr], result: .i64)!
        b.emit(.checkIndex, [idx, len])
    }

    func indexExpr(_ a: Expr, _ i: Expr) throws -> IRValue? {
        let el = try elemType(ty(a))
        let arr = try expr(a)!
        let idx = try expr(i)!
        checkedIndex(arr, idx)
        let r = b.emit(.arrayLoad, [arr, idx], result: L.slotType(el), attr: code(el))
        return ir(el) == nil ? nil : r
    }

    /// Order matches the interpreter: array, index, bounds check and old value (compound only),
    /// then the right side, then the bounds check again because the right side may change the length.
    func indexAssign(_ a: Expr, _ i: Expr, _ op: BinaryOp?, _ value: Expr) throws {
        let el = try elemType(ty(a))
        let arr = try expr(a)!
        let idx = try expr(i)!
        var old: IRValue?
        if op != nil {
            checkedIndex(arr, idx)
            old = b.emit(.arrayLoad, [arr, idx], result: L.slotType(el), attr: code(el))
        }
        var v = try expr(value)
        if let op = op, let o = old, let rhs = v { v = try arith(op, o, rhs, el) }
        checkedIndex(arr, idx)
        b.emit(.arrayStore, [arr, idx, v ?? zero(L.slotType(el))], attr: code(el))
    }

    func dataBuiltin(_ name: String, _ vals: [IRValue?], _ argTypes: [Type], _ e: Expr) throws -> (handled: Bool, value: IRValue?) {
        switch name {
        case "len":
            if case .string = argTypes[0] { return (true, rt("str_len", [vals[0]!], .i64)) }
            return (true, b.emit(.arrayLen, [vals[0]!], result: .i64))
        case "push":
            let el = try elemType(argTypes[0])
            let slot = L.slotType(el)
            rt("array_push_\(slot)", [vals[0]!, vals[1] ?? zero(slot)])
            return (true, nil)
        case "pop":
            let el = try elemType(argTypes[0])
            let slot = L.slotType(el)
            let r = rt("array_pop_\(slot)", [vals[0]!], slot)
            return (true, ir(el) == nil ? nil : r)
        case "toString":
            switch argTypes[0] {
            case .int: return (true, rt("to_str_i64", [vals[0]!], .ref))
            case .float: return (true, rt("to_str_f64", [vals[0]!], .ref))
            case .bool: return (true, rt("to_str_bool", [vals[0]!], .ref))
            case .string: return (true, vals[0])
            default: throw LowerError("toString of \(argTypes[0])")
            }
        default:
            return (false, nil)
        }
    }
}
