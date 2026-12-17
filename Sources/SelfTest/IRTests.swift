import Foundation

func sumLoop() -> IRFunction {
    let b = FunctionBuilder(name: "sum", sig: IRSig(params: [.i64], ret: .i64))
    let n = b.params(of: 0)[0]
    let head = b.newBlock([.i64, .i64]), body = b.newBlock([]), done = b.newBlock([])
    b.br(head.block, [b.i(0), b.i(0)])
    b.current = head.block
    let i = head.params[0], acc = head.params[1]
    b.condBr(b.bin(.ilt, i, n), body.block, [], done.block, [])
    b.current = body.block
    let acc2 = b.bin(.iadd, acc, i)
    b.br(head.block, [b.bin(.iadd, i, b.i(1)), acc2])
    b.current = done.block
    b.ret(acc)
    return b.finish()
}

private func problems(_ f: IRFunction, _ m: IRModule? = nil) -> String {
    verifyIR(f, in: m).joined(separator: " | ")
}

func irTests(_ t: TestRunner) {
    t.test("ir.valid.loop") {
        let f = sumLoop()
        t.check(verifyIR(f).isEmpty, problems(f))
        let text = printIR(f)
        t.check(text.contains("condbr") && text.contains("iadd") && text.hasPrefix("fn sum(i64) -> i64"), text)
        t.check(reversePostorder(f).count == 4 && reversePostorder(f)[0] == 0)
    }
    t.test("ir.dominators") {
        let b = FunctionBuilder(name: "diamond", sig: IRSig(params: [.bool], ret: .i64))
        let l = b.newBlock([]), r = b.newBlock([]), j = b.newBlock([.i64])
        b.condBr(b.params(of: 0)[0], l.block, [], r.block, [])
        b.current = l.block; b.br(j.block, [b.i(1)])
        b.current = r.block; b.br(j.block, [b.i(2)])
        b.current = j.block; b.ret(j.params[0])
        let f = b.finish()
        t.check(verifyIR(f).isEmpty, problems(f))
        t.check(immediateDominators(f) == [0, 0, 0, 0], "\(immediateDominators(f))")
    }
    t.test("ir.rejects.type.mismatch") {
        let b = FunctionBuilder(name: "bad", sig: IRSig(params: [], ret: .i64))
        let x = b.bin(.iadd, b.i(1), b.f(2.0))
        b.ret(x)
        t.check(problems(b.finish()).contains("iadd expects"))
    }
    t.test("ir.rejects.bad.branches") {
        let b = FunctionBuilder(name: "bad", sig: IRSig(params: [], ret: nil))
        let blk = b.newBlock([.i64])
        b.br(blk.block, [])                    // missing argument
        b.current = blk.block
        b.br(blk.block, [blk.params[0]])       // fine
        t.check(problems(b.finish()).contains("passes []"))

        let c = FunctionBuilder(name: "bad2", sig: IRSig(params: [.i64], ret: nil))
        let x = c.newBlock([])
        c.condBr(c.params(of: 0)[0], x.block, [], x.block, [])   // condition is not a bool
        c.current = x.block; c.ret()
        t.check(problems(c.finish()).contains("non-bool"))

        let d = FunctionBuilder(name: "bad3", sig: IRSig(params: [], ret: nil))
        let y = d.newBlock([])
        d.br(y.block)
        d.current = y.block; d.br(0)           // back to the entry
        t.check(problems(d.finish()).contains("entry block"))
    }
    t.test("ir.rejects.returns") {
        let b = FunctionBuilder(name: "bad", sig: IRSig(params: [], ret: .i64))
        b.ret(b.f(1.0))
        t.check(problems(b.finish()).contains("returns f64"))
        let c = FunctionBuilder(name: "bad2", sig: IRSig(params: [], ret: .i64))
        c.ret()
        t.check(problems(c.finish()).contains("returns nothing"))
        let d = FunctionBuilder(name: "bad3", sig: IRSig(params: [], ret: nil))
        _ = d.i(1)
        t.check(problems(d.finish()).contains("no terminator"))
    }
    t.test("ir.rejects.scoping") {
        // A value defined in one arm of a diamond is used after the join.
        let b = FunctionBuilder(name: "bad", sig: IRSig(params: [.bool], ret: .i64))
        let l = b.newBlock([]), r = b.newBlock([]), j = b.newBlock([])
        b.condBr(b.params(of: 0)[0], l.block, [], r.block, [])
        b.current = l.block; let x = b.i(1); b.br(j.block)
        b.current = r.block; b.br(j.block)
        b.current = j.block; b.ret(x)
        t.check(problems(b.finish()).contains("outside its scope"))

        // Use before definition inside one block.
        let c = FunctionBuilder(name: "bad2", sig: IRSig(params: [.i64], ret: .i64))
        let one = c.i(1)
        let sum = c.bin(.iadd, c.params(of: 0)[0], one)
        c.ret(sum)
        var f = c.finish()
        f.blocks[0].insts.swapAt(0, 1)
        t.check(problems(f).contains("before it is defined"))

        // Defined twice.
        var g = sumLoop()
        let r0 = g.blocks[2].insts[0].result!
        g.blocks[2].insts[1].result = r0
        t.check(problems(g).contains("defined more than once"))
    }
    t.test("ir.module.checks") {
        var m = IRModule()
        m.layouts = [IRLayout(name: "Point", slots: [.i64, .ref])]
        m.runtimeSigs["print"] = IRSig(params: [.ref], ret: nil)
        let callee = FunctionBuilder(name: "inc", sig: IRSig(params: [.i64], ret: .i64))
        callee.ret(callee.bin(.iadd, callee.params(of: 0)[0], callee.i(1)))
        m.functions.append(callee.finish())

        let b = FunctionBuilder(name: "main", sig: IRSig(params: [], ret: .i64))
        let p = b.emit(.alloc, result: .ref, attr: 0)!
        b.emit(.store, [p, b.i(5)], attr: 0, layout: 0)
        let v = b.emit(.load, [p], result: .i64, attr: 0, layout: 0)!
        let r = b.emit(.call, [v], result: .i64, attr: 0)!
        b.emit(.callRuntime, [p], name: "print")
        b.ret(r)
        m.functions.append(b.finish())
        t.check(verifyIR(m).isEmpty, verifyIR(m).joined(separator: " | "))

        func broken(_ build: (FunctionBuilder, IRValue) -> Void) -> String {
            let c = FunctionBuilder(name: "bad", sig: IRSig(params: [], ret: nil))
            let q = c.emit(.alloc, result: .ref, attr: 0)!
            build(c, q)
            c.ret()
            var mm = m
            mm.functions.append(c.finish())
            return verifyIR(mm.functions.last!, in: mm).joined(separator: " | ")
        }
        t.check(broken { c, q in c.emit(.store, [q, c.f(1.0)], attr: 0, layout: 0) }.contains("store expects"), "store type")
        t.check(broken { c, q in _ = c.emit(.load, [q], result: .ref, attr: 0, layout: 0) }.contains("load should produce i64"), "load type")
        t.check(broken { c, q in _ = c.emit(.load, [q], result: .i64, attr: 9, layout: 0) }.contains("unknown layout or slot"), "slot range")
        t.check(broken { c, _ in _ = c.emit(.call, [c.f(1.0)], result: .i64, attr: 0) }.contains("call expects"), "call args")
        t.check(broken { c, _ in _ = c.emit(.call, [c.i(1)], result: .f64, attr: 0) }.contains("call should produce i64"), "call result")
        t.check(broken { c, q in c.emit(.callRuntime, [q], name: "nope") }.contains("unknown runtime function"), "runtime name")
        t.check(broken { c, _ in _ = c.emit(.alloc, result: .ref, attr: 7) }.contains("unknown layout"), "alloc layout")
    }
}
