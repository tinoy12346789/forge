import Foundation

private let w = IREvaluator.word as (Int64) -> UInt64

private func makeModule(_ fns: [IRFunction], layouts: [IRLayout] = [], sigs: [IRSig] = []) -> IRModule {
    var m = IRModule()
    m.functions = fns; m.layouts = layouts; m.signatures = sigs
    m.runtimeSigs = IREvaluator.defaultRuntimeSigs
    return m
}

private func runOn(_ t: TestRunner, _ m: IRModule, _ name: String, _ args: [Int64] = [],
                   heap: Heap = Heap(), budget: Int = 100_000_000) -> IREvalResult {
    let problems = verifyIR(m)
    t.check(problems.isEmpty, problems.joined(separator: " | "))
    let e = IREvaluator(module: m, heap: heap, stepBudget: budget)
    return e.run(name, args.map(w))
}

private func intResult(_ r: IREvalResult) -> Int64? { r.value.map { Int64(bitPattern: $0) } }

private func binop(_ name: String, _ op: OpCode, checked: Bool = false) -> IRFunction {
    let b = FunctionBuilder(name: name, sig: IRSig(params: [.i64, .i64], ret: .i64))
    let p = b.params(of: 0)
    if checked { b.emit(.checkDivisor, [p[1]]) }
    b.ret(b.bin(op, p[0], p[1]))
    return b.finish()
}

private func fibFunction() -> IRFunction {
    let b = FunctionBuilder(name: "fib", sig: IRSig(params: [.i64], ret: .i64))
    let n = b.params(of: 0)[0]
    let base = b.newBlock([]), rec = b.newBlock([])
    b.condBr(b.bin(.ilt, n, b.i(2)), base.block, [], rec.block, [])
    b.current = base.block; b.ret(n)
    b.current = rec.block
    let x = b.emit(.call, [b.bin(.isub, n, b.i(1))], result: .i64, attr: 0)!
    let y = b.emit(.call, [b.bin(.isub, n, b.i(2))], result: .i64, attr: 0)!
    b.ret(b.bin(.iadd, x, y))
    return b.finish()
}

/// Builds a linked list of n nodes in a loop (allocating, with a safepoint per iteration), then sums it.
private func listFunction() -> IRFunction {
    let b = FunctionBuilder(name: "list", sig: IRSig(params: [.i64], ret: .i64))
    let n = b.params(of: 0)[0]
    let head = b.newBlock([.i64, .ref]), body = b.newBlock([]), sumHead = b.newBlock([.ref, .i64])
    let sumBody = b.newBlock([]), done = b.newBlock([])
    b.br(head.block, [b.i(0), b.const(.null)])
    b.current = head.block
    let i = head.params[0], list = head.params[1]
    b.condBr(b.bin(.ilt, i, n), body.block, [], sumHead.block, [list, b.i(0)])
    b.current = body.block
    let node = b.emit(.alloc, result: .ref, attr: 0)!
    b.emit(.store, [node, i], attr: 0, layout: 0)
    b.emit(.store, [node, list], attr: 1, layout: 0)
    b.emit(.safepoint)
    b.br(head.block, [b.bin(.iadd, i, b.i(1)), node])
    // The loop-exit edge above passes values defined in `head`; the sum loop starts here.
    b.current = sumHead.block
    let p = sumHead.params[0], acc = sumHead.params[1]
    b.condBr(b.bin(.req, p, b.const(.null)), done.block, [], sumBody.block, [])
    b.current = sumBody.block
    let v = b.emit(.load, [p], result: .i64, attr: 0, layout: 0)!
    let next = b.emit(.load, [p], result: .ref, attr: 1, layout: 0)!
    b.br(sumHead.block, [next, b.bin(.iadd, acc, v)])
    b.current = done.block
    b.ret(acc)
    return b.finish()
}

/// Fills an array of n nodes (ref elements) and an array of n squares (word elements), then sums both.
private func arrayFunction() -> IRFunction {
    let b = FunctionBuilder(name: "arrays", sig: IRSig(params: [.i64], ret: .i64))
    let n = b.params(of: 0)[0]
    let nodes = b.emit(.arrayNew, [n], result: .ref, attr: IRType.ref.code)!
    let squares = b.emit(.arrayNew, [n], result: .ref, attr: IRType.i64.code)!
    let fill = b.newBlock([.i64]), fillBody = b.newBlock([]), sum = b.newBlock([.i64, .i64]), sumBody = b.newBlock([]), done = b.newBlock([])
    b.br(fill.block, [b.i(0)])
    b.current = fill.block
    let i = fill.params[0]
    b.condBr(b.bin(.ilt, i, n), fillBody.block, [], sum.block, [b.i(0), b.i(0)])
    b.current = fillBody.block
    let len = b.emit(.arrayLen, [nodes], result: .i64)!
    b.emit(.checkIndex, [i, len])
    let node = b.emit(.alloc, result: .ref, attr: 0)!
    b.emit(.store, [node, i], attr: 0, layout: 0)
    b.emit(.arrayStore, [nodes, i, node], attr: IRType.ref.code)
    b.emit(.arrayStore, [squares, i, b.bin(.imul, i, i)], attr: IRType.i64.code)
    b.br(fill.block, [b.bin(.iadd, i, b.i(1))])
    b.current = sum.block
    let j = sum.params[0], acc = sum.params[1]
    b.condBr(b.bin(.ilt, j, n), sumBody.block, [], done.block, [])
    b.current = sumBody.block
    let nd = b.emit(.arrayLoad, [nodes, j], result: .ref, attr: IRType.ref.code)!
    let a = b.emit(.load, [nd], result: .i64, attr: 0, layout: 0)!
    let sq = b.emit(.arrayLoad, [squares, j], result: .i64, attr: IRType.i64.code)!
    b.br(sum.block, [b.bin(.iadd, j, b.i(1)), b.bin(.iadd, acc, b.bin(.iadd, a, sq))])
    b.current = done.block
    b.ret(acc)
    return b.finish()
}

private let nodeLayout = IRLayout(name: "Node", slots: [.i64, .ref])

func irEvalTests(_ t: TestRunner) {
    t.test("ireval.loops.and.calls") {
        let m = makeModule([sumLoop(), fibFunction()])
        t.check(intResult(runOn(t, m, "sum", [10])) == 45)
        t.check(intResult(runOn(t, m, "sum", [0])) == 0)
        let fibM = makeModule([fibFunction()])
        t.check(intResult(runOn(t, fibM, "fib", [15])) == 610)
    }
    t.test("ireval.integer.semantics") {
        let m = makeModule([binop("div", .isdiv, checked: true), binop("rem", .isrem, checked: true),
                            binop("shl", .ishl), binop("shr", .ishr), binop("add", .iadd), binop("mul", .imul)])
        t.check(intResult(runOn(t, m, "div", [7, 2])) == 3)
        t.check(intResult(runOn(t, m, "div", [-7, 2])) == -3)
        t.check(intResult(runOn(t, m, "div", [Int64.min, -1])) == Int64.min, "wrapping division")
        t.check(intResult(runOn(t, m, "rem", [Int64.min, -1])) == 0)
        t.check(intResult(runOn(t, m, "rem", [-7, 3])) == -1)
        t.check(runOn(t, m, "div", [7, 0]).trap == .divideByZero)
        t.check(runOn(t, m, "rem", [7, 0]).trap == .divideByZero)
        t.check(intResult(runOn(t, m, "shl", [1, 65])) == 2, "shift count & 63")
        t.check(intResult(runOn(t, m, "shr", [-8, 1])) == -4, "arithmetic shift right")
        t.check(intResult(runOn(t, m, "add", [Int64.max, 1])) == Int64.min, "wrapping add")
        t.check(intResult(runOn(t, m, "mul", [Int64.max, 2])) == -2, "wrapping multiply")
    }
    t.test("ireval.floats.and.conversions") {
        let b = FunctionBuilder(name: "conv", sig: IRSig(params: [.f64], ret: .i64))
        b.ret(b.emit(.f2i, [b.params(of: 0)[0]], result: .i64)!)
        let m = makeModule([b.finish()])
        func conv(_ d: Double) -> Int64? {
            let e = IREvaluator(module: m)
            return e.run("conv", [d.bitPattern]).value.map { Int64(bitPattern: $0) }
        }
        t.check(conv(3.9) == 3 && conv(-3.9) == -3, "truncates toward zero")
        t.check(conv(.nan) == 0 && conv(1e30) == Int64.max && conv(-1e30) == Int64.min, "saturates")

        let c = FunctionBuilder(name: "cmp", sig: IRSig(params: [.f64, .f64], ret: .bool))
        let p = c.params(of: 0)
        c.ret(c.bin(.fne, p[0], p[1]))
        let m2 = makeModule([c.finish()])
        let r = IREvaluator(module: m2).run("cmp", [Double.nan.bitPattern, Double.nan.bitPattern])
        t.check(r.value == 1, "nan != nan")
    }
    t.test("ireval.output") {
        let b = FunctionBuilder(name: "main", sig: IRSig(params: [], ret: nil))
        b.emit(.callRuntime, [b.i(42)], name: "print_i64")
        b.emit(.callRuntime, [b.f(2.5)], name: "print_f64")
        b.emit(.callRuntime, [b.b(true)], name: "print_bool")
        b.ret()
        let r = runOn(t, makeModule([b.finish()]), "main")
        t.check(r.output == "42\n2.5\ntrue\n" && r.trap == nil, r.output)
    }
    t.test("ireval.traps") {
        let a = FunctionBuilder(name: "oob", sig: IRSig(params: [.i64], ret: .i64))
        let arr = a.emit(.arrayNew, [a.i(3)], result: .ref, attr: IRType.i64.code)!
        let len = a.emit(.arrayLen, [arr], result: .i64)!
        a.emit(.checkIndex, [a.params(of: 0)[0], len])
        a.ret(a.emit(.arrayLoad, [arr, a.params(of: 0)[0]], result: .i64, attr: IRType.i64.code)!)
        let rec = FunctionBuilder(name: "rec", sig: IRSig(params: [], ret: nil))
        rec.emit(.call, [], attr: 1)
        rec.ret()
        let loop = FunctionBuilder(name: "spin", sig: IRSig(params: [], ret: nil))
        let l = loop.newBlock([])
        loop.br(l.block); loop.current = l.block; loop.br(l.block)
        let tr = FunctionBuilder(name: "boom", sig: IRSig(params: [], ret: nil))
        tr.trap(.matchFailure)
        let m = makeModule([a.finish(), rec.finish(), loop.finish(), tr.finish()])
        t.check(intResult(runOn(t, m, "oob", [2])) == 0, "in range, zero initialised")
        t.check(runOn(t, m, "oob", [3]).trap == .indexOutOfRange)
        t.check(runOn(t, m, "oob", [-1]).trap == .indexOutOfRange)
        t.check(runOn(t, m, "rec").trap == .stackOverflow)
        t.check(runOn(t, m, "spin", budget: 5000).trap == .timeout)
        t.check(runOn(t, m, "boom").trap == .matchFailure)
    }
    t.test("ireval.closures") {
        let adder = FunctionBuilder(name: "adder", sig: IRSig(params: [.ref, .i64], ret: .i64))
        let ap = adder.params(of: 0)
        let captured = adder.emit(.load, [ap[0]], result: .i64, attr: 1, layout: 0)!
        adder.ret(adder.bin(.iadd, captured, ap[1]))
        let main = FunctionBuilder(name: "main", sig: IRSig(params: [], ret: .i64))
        let c = main.emit(.alloc, result: .ref, attr: 0)!
        main.emit(.store, [c, main.i(0)], attr: 0, layout: 0)       // function index of adder
        main.emit(.store, [c, main.i(10)], attr: 1, layout: 0)
        main.ret(main.emit(.callIndirect, [c, main.i(5)], result: .i64, attr: 0)!)
        let closureLayout = IRLayout(name: "Closure", slots: [.i64, .i64])
        let m = makeModule([adder.finish(), main.finish()], layouts: [closureLayout],
                           sigs: [IRSig(params: [.i64], ret: .i64)])
        t.check(intResult(runOn(t, m, "main")) == 15)
    }
    t.test("ireval.gc.list") {
        let m = makeModule([listFunction()], layouts: [nodeLayout])
        let small = HeapConfig(edenBytes: 64 << 10, survivorBytes: 16 << 10, maxHeapBytes: 16 << 20, minMajorThreshold: 256 << 10)
        for mode in [StressMode.none, .everyAllocation, .random(seed: 5, oneIn: 8)] {
            let heap = Heap(small)
            heap.verifyAfterCollection = true
            heap.stress = mode
            let n: Int64 = { if case .everyAllocation = mode { return 400 } else { return 20000 } }()
            let r = runOn(t, m, "list", [n], heap: heap)
            t.check(intResult(r) == n * (n - 1) / 2, "sum for \(mode): \(String(describing: r.trap)) \(String(describing: r.value))")
            t.check(heap.verifyFailures.isEmpty, "\(heap.verifyFailures.prefix(3))")
            t.check(heap.stats.minorCollections > 3)
        }
    }
    t.test("ireval.gc.arrays") {
        let m = makeModule([arrayFunction()], layouts: [nodeLayout])
        let small = HeapConfig(edenBytes: 64 << 10, survivorBytes: 16 << 10, maxHeapBytes: 16 << 20, minMajorThreshold: 256 << 10)
        for (mode, n) in [(StressMode.none, Int64(3000)), (.everyAllocation, 150), (.random(seed: 9, oneIn: 6), 2000)] {
            let heap = Heap(small)
            heap.verifyAfterCollection = true
            heap.stress = mode
            let expected = (0..<n).reduce(Int64(0)) { $0 + $1 + $1 * $1 }
            let r = runOn(t, m, "arrays", [n], heap: heap)
            t.check(intResult(r) == expected, "arrays \(mode): \(String(describing: r.trap)) \(String(describing: r.value)) want \(expected)")
            t.check(heap.verifyFailures.isEmpty, "\(heap.verifyFailures.prefix(3))")
        }
    }
}
