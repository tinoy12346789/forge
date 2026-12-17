import Foundation

// Runs small hand-assembled functions in real executable memory.

func executeTests(_ t: TestRunner) {
    t.test("arm64.execute") {
        guard let mem = ExecutableMemory() else { t.check(false, "could not map executable memory"); return }
        func install(_ a: Assembler) -> UnsafeMutableRawPointer? {
            let p = mem.install(a.finish())
            t.check(p != nil, "code did not fit")
            return p
        }
        typealias F0 = @convention(c) () -> Int64
        typealias F1 = @convention(c) (Int64) -> Int64
        typealias F2 = @convention(c) (Int64, Int64) -> Int64
        typealias G2 = @convention(c) (Double, Double) -> Double

        let a0 = Assembler()
        a0.emit(A64.movz(0, 42)); a0.emit(A64.ret())
        if let p = install(a0) { t.check(unsafeBitCast(p, to: F0.self)() == 42, "return 42") }

        // sum of 1...n with a loop and labels
        let a1 = Assembler()
        let loop = a1.newLabel(), done = a1.newLabel()
        a1.emit(A64.movz(1, 0))
        a1.bind(loop)
        a1.cbz(0, done)
        a1.emit(A64.add(1, 1, 0))
        a1.emit(A64.sub(0, 0, imm: 1))
        a1.b(loop)
        a1.bind(done)
        a1.emit(A64.mov(0, 1)); a1.emit(A64.ret())
        if let p = install(a1) {
            let f = unsafeBitCast(p, to: F1.self)
            t.check(f(100) == 5050 && f(0) == 0 && f(1) == 1, "loop sum")
        }

        // remainder with sdiv and msub, and a comparison with cset
        let a2 = Assembler()
        a2.emit(A64.sdiv(2, 0, 1)); a2.emit(A64.msub(0, 2, 1, 0)); a2.emit(A64.ret())
        if let p = install(a2) {
            let f = unsafeBitCast(p, to: F2.self)
            t.check(f(17, 5) == 2 && f(-17, 5) == -2 && f(17, -5) == 2, "remainder")
        }
        let a3 = Assembler()
        a3.emit(A64.cmp(0, 1)); a3.emit(A64.cset(0, .lt)); a3.emit(A64.ret())
        if let p = install(a3) {
            let f = unsafeBitCast(p, to: F2.self)
            t.check(f(1, 2) == 1 && f(2, 1) == 0 && f(-5, 3) == 1 && f(Int64.min, Int64.max) == 1, "signed compare")
        }
        let a4 = Assembler()   // max with csel
        a4.emit(A64.cmp(0, 1)); a4.emit(A64.csel(0, 0, 1, .gt)); a4.emit(A64.ret())
        if let p = install(a4) {
            let f = unsafeBitCast(p, to: F2.self)
            t.check(f(3, 9) == 9 && f(9, 3) == 9 && f(-1, -2) == -1, "csel max")
        }

        // double arithmetic
        let a5 = Assembler()
        a5.emit(A64.fmul(0, 0, 1)); a5.emit(A64.fadd(0, 0, 1)); a5.emit(A64.ret())
        if let p = install(a5) { t.check(unsafeBitCast(p, to: G2.self)(1.5, 4.0) == 10.0, "double math") }

        // every constant shape
        let consts: [UInt64] = [0, 1, 0xFFFF, 0x1_0000, UInt64.max, 0xFFFF_FFFF_FFFF_0000, 0x1234_5678_9ABC_DEF0,
                                UInt64(bitPattern: Int64.min), UInt64(bitPattern: -2), 0x0000_FFFF_0000_FFFF,
                                0xFFFF_0000_FFFF_0000, 0xFFFF_FFFF_0000_FFFF, 0x8000_0000_0000_0001, 1 << 32, 0xDEAD_BEEF]
        for c in consts {
            let a = Assembler()
            a.movImm(0, c); a.emit(A64.ret())
            if let p = install(a) {
                let got = UInt64(bitPattern: unsafeBitCast(p, to: F0.self)())
                t.check(got == c, "constant \(String(c, radix: 16)) came back as \(String(got, radix: 16))")
            }
        }

        // a conditional branch both ways, and a call through blr
        let helper = Assembler()
        helper.emit(A64.add(0, 0, imm: 100)); helper.emit(A64.ret())
        if let hp = install(helper) {
            let a = Assembler()
            let skip = a.newLabel()
            a.emit(A64.stpPre(29, 30, A64.sp, -16))
            a.movImm(16, UInt64(UInt(bitPattern: hp)))
            a.emit(A64.cmp(0, imm: 0))
            a.bcond(.lt, skip)
            a.emit(A64.blr(16))
            a.bind(skip)
            a.emit(A64.ldpPost(29, 30, A64.sp, 16))
            a.emit(A64.ret())
            if let p = install(a) {
                let f = unsafeBitCast(p, to: F1.self)
                t.check(f(5) == 105 && f(-5) == -5, "branch and indirect call")
            }
        }
    }
}
