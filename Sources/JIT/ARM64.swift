import Foundation

// ARM64 instruction encoder. Each function returns one 32-bit instruction word.
// Registers are numbers 0...31. In the integer forms, 31 means xzr or sp depending on the
// instruction, exactly as in the architecture manual. All integer forms are 64-bit unless the name says w.
// Branch offsets are in bytes and must be multiples of 4.

enum Cond: UInt32 {
    case eq = 0, ne, hs, lo, mi, pl, vs, vc, hi, ls, ge, lt, gt, le
    var inverted: Cond { Cond(rawValue: rawValue ^ 1)! }
}

enum A64 {
    static let sp = 31, xzr = 31, fp = 29, lr = 30

    private static func r(_ x: Int) -> UInt32 { UInt32(x & 31) }

    // MARK: arithmetic and logic (register)

    private static func rrr(_ base: UInt32, _ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 {
        base | r(rm) << 16 | r(rn) << 5 | r(rd)
    }
    static func add(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0x8B00_0000, rd, rn, rm) }
    static func adds(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0xAB00_0000, rd, rn, rm) }
    static func sub(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0xCB00_0000, rd, rn, rm) }
    static func subs(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0xEB00_0000, rd, rn, rm) }
    static func and(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0x8A00_0000, rd, rn, rm) }
    static func orr(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0xAA00_0000, rd, rn, rm) }
    static func eor(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0xCA00_0000, rd, rn, rm) }
    static func ands(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0xEA00_0000, rd, rn, rm) }
    static func orn(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0xAA20_0000, rd, rn, rm) }
    static func mul(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0x9B00_7C00, rd, rn, rm) }
    static func sdiv(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0x9AC0_0C00, rd, rn, rm) }
    static func udiv(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0x9AC0_0800, rd, rn, rm) }
    static func lslv(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0x9AC0_2000, rd, rn, rm) }
    static func lsrv(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0x9AC0_2400, rd, rn, rm) }
    static func asrv(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0x9AC0_2800, rd, rn, rm) }
    /// rd = ra - rn * rm
    static func msub(_ rd: Int, _ rn: Int, _ rm: Int, _ ra: Int) -> UInt32 {
        0x9B00_8000 | r(rm) << 16 | r(ra) << 10 | r(rn) << 5 | r(rd)
    }
    static func neg(_ rd: Int, _ rm: Int) -> UInt32 { sub(rd, xzr, rm) }
    static func asr(_ rd: Int, _ rn: Int, imm s: Int) -> UInt32 { 0x9340_0000 | UInt32(s) << 16 | 63 << 10 | r(rn) << 5 | r(rd) }
    static func lsr(_ rd: Int, _ rn: Int, imm s: Int) -> UInt32 { 0xD340_0000 | UInt32(s) << 16 | 63 << 10 | r(rn) << 5 | r(rd) }
    static func mvn(_ rd: Int, _ rm: Int) -> UInt32 { orn(rd, xzr, rm) }
    static func mov(_ rd: Int, _ rm: Int) -> UInt32 { orr(rd, xzr, rm) }
    static func cmp(_ rn: Int, _ rm: Int) -> UInt32 { subs(xzr, rn, rm) }
    static func tst(_ rn: Int, _ rm: Int) -> UInt32 { ands(xzr, rn, rm) }

    // MARK: arithmetic (immediate)

    private static func imm12(_ base: UInt32, _ rd: Int, _ rn: Int, _ imm: Int) -> UInt32 {
        precondition(imm >= 0 && imm < 4096, "immediate out of range")
        return base | UInt32(imm) << 10 | r(rn) << 5 | r(rd)
    }
    static func add(_ rd: Int, _ rn: Int, imm: Int) -> UInt32 { imm12(0x9100_0000, rd, rn, imm) }
    static func adds(_ rd: Int, _ rn: Int, imm: Int) -> UInt32 { imm12(0xB100_0000, rd, rn, imm) }
    static func sub(_ rd: Int, _ rn: Int, imm: Int) -> UInt32 { imm12(0xD100_0000, rd, rn, imm) }
    static func subs(_ rd: Int, _ rn: Int, imm: Int) -> UInt32 { imm12(0xF100_0000, rd, rn, imm) }
    static func cmp(_ rn: Int, imm: Int) -> UInt32 { subs(xzr, rn, imm: imm) }

    // MARK: moves

    static func movz(_ rd: Int, _ imm: UInt16, shift: Int = 0) -> UInt32 {
        0xD280_0000 | UInt32(shift / 16) << 21 | UInt32(imm) << 5 | r(rd)
    }
    static func movk(_ rd: Int, _ imm: UInt16, shift: Int = 0) -> UInt32 {
        0xF280_0000 | UInt32(shift / 16) << 21 | UInt32(imm) << 5 | r(rd)
    }
    static func movn(_ rd: Int, _ imm: UInt16, shift: Int = 0) -> UInt32 {
        0x9280_0000 | UInt32(shift / 16) << 21 | UInt32(imm) << 5 | r(rd)
    }

    // MARK: conditional select, bit-field moves, extensions

    static func csel(_ rd: Int, _ rn: Int, _ rm: Int, _ c: Cond) -> UInt32 {
        0x9A80_0000 | r(rm) << 16 | c.rawValue << 12 | r(rn) << 5 | r(rd)
    }
    static func csinc(_ rd: Int, _ rn: Int, _ rm: Int, _ c: Cond) -> UInt32 {
        0x9A80_0400 | r(rm) << 16 | c.rawValue << 12 | r(rn) << 5 | r(rd)
    }
    /// rd = condition ? 1 : 0 (64-bit register)
    static func cset(_ rd: Int, _ c: Cond) -> UInt32 { csinc(rd, xzr, xzr, c.inverted) }
    /// 32-bit form: writes w-register rd and clears the upper half.
    static func csetw(_ rd: Int, _ c: Cond) -> UInt32 {
        0x1A80_0400 | r(xzr) << 16 | c.inverted.rawValue << 12 | r(xzr) << 5 | r(rd)
    }
    static func sbfm(_ rd: Int, _ rn: Int, immr: Int, imms: Int) -> UInt32 {
        0x9340_0000 | UInt32(immr) << 16 | UInt32(imms) << 10 | r(rn) << 5 | r(rd)
    }
    static func sxtw(_ rd: Int, _ rn: Int) -> UInt32 { sbfm(rd, rn, immr: 0, imms: 31) }
    /// 32-bit zero-extend of the low byte: rd = rn & 0xFF
    static func uxtbw(_ rd: Int, _ rn: Int) -> UInt32 { 0x5300_1C00 | r(rn) << 5 | r(rd) }

    // MARK: loads and stores

    private static func unsignedOffset(_ base: UInt32, _ rt: Int, _ rn: Int, _ off: Int, scale: Int) -> UInt32 {
        precondition(off >= 0 && off % scale == 0 && off / scale < 4096, "offset out of range")
        return base | UInt32(off / scale) << 10 | r(rn) << 5 | r(rt)
    }
    private static func unscaled(_ base: UInt32, _ rt: Int, _ rn: Int, _ off: Int) -> UInt32 {
        precondition(off >= -256 && off < 256, "offset out of range")
        return base | (UInt32(bitPattern: Int32(off)) & 0x1FF) << 12 | r(rn) << 5 | r(rt)
    }
    static func ldr(_ rt: Int, _ rn: Int, _ off: Int = 0) -> UInt32 { unsignedOffset(0xF940_0000, rt, rn, off, scale: 8) }
    static func str(_ rt: Int, _ rn: Int, _ off: Int = 0) -> UInt32 { unsignedOffset(0xF900_0000, rt, rn, off, scale: 8) }
    static func ldur(_ rt: Int, _ rn: Int, _ off: Int) -> UInt32 { unscaled(0xF840_0000, rt, rn, off) }
    static func stur(_ rt: Int, _ rn: Int, _ off: Int) -> UInt32 { unscaled(0xF800_0000, rt, rn, off) }
    static func ldrb(_ rt: Int, _ rn: Int, _ off: Int = 0) -> UInt32 { unsignedOffset(0x3940_0000, rt, rn, off, scale: 1) }
    static func strb(_ rt: Int, _ rn: Int, _ off: Int = 0) -> UInt32 { unsignedOffset(0x3900_0000, rt, rn, off, scale: 1) }
    /// ldr rt, [rn, rm, lsl #3]
    static func ldr(_ rt: Int, _ rn: Int, index rm: Int) -> UInt32 { 0xF860_7800 | r(rm) << 16 | r(rn) << 5 | r(rt) }
    static func str(_ rt: Int, _ rn: Int, index rm: Int) -> UInt32 { 0xF820_7800 | r(rm) << 16 | r(rn) << 5 | r(rt) }

    private static func pair(_ base: UInt32, _ rt: Int, _ rt2: Int, _ rn: Int, _ off: Int) -> UInt32 {
        precondition(off % 8 == 0 && off >= -512 && off <= 504, "pair offset out of range")
        return base | (UInt32(bitPattern: Int32(off / 8)) & 0x7F) << 15 | r(rt2) << 10 | r(rn) << 5 | r(rt)
    }
    static func ldp(_ rt: Int, _ rt2: Int, _ rn: Int, _ off: Int) -> UInt32 { pair(0xA940_0000, rt, rt2, rn, off) }
    static func stp(_ rt: Int, _ rt2: Int, _ rn: Int, _ off: Int) -> UInt32 { pair(0xA900_0000, rt, rt2, rn, off) }
    static func stpPre(_ rt: Int, _ rt2: Int, _ rn: Int, _ off: Int) -> UInt32 { pair(0xA980_0000, rt, rt2, rn, off) }
    static func ldpPost(_ rt: Int, _ rt2: Int, _ rn: Int, _ off: Int) -> UInt32 { pair(0xA8C0_0000, rt, rt2, rn, off) }
    static func ldpD(_ rt: Int, _ rt2: Int, _ rn: Int, _ off: Int) -> UInt32 { pair(0x6D40_0000, rt, rt2, rn, off) }
    static func stpD(_ rt: Int, _ rt2: Int, _ rn: Int, _ off: Int) -> UInt32 { pair(0x6D00_0000, rt, rt2, rn, off) }

    // MARK: branches

    private static func off19(_ bytes: Int) -> UInt32 {
        precondition(bytes % 4 == 0 && abs(bytes) < (1 << 20), "branch out of range")
        return (UInt32(bitPattern: Int32(bytes / 4)) & 0x7FFFF) << 5
    }
    static func b(_ bytes: Int) -> UInt32 {
        precondition(bytes % 4 == 0 && abs(bytes) < (1 << 27), "branch out of range")
        return 0x1400_0000 | (UInt32(bitPattern: Int32(bytes / 4)) & 0x03FF_FFFF)
    }
    static func bl(_ bytes: Int) -> UInt32 { b(bytes) | 0x8000_0000 }
    static func cbz(_ rt: Int, _ bytes: Int) -> UInt32 { 0xB400_0000 | off19(bytes) | r(rt) }
    static func cbnz(_ rt: Int, _ bytes: Int) -> UInt32 { 0xB500_0000 | off19(bytes) | r(rt) }
    static func bcond(_ c: Cond, _ bytes: Int) -> UInt32 { 0x5400_0000 | off19(bytes) | c.rawValue }
    static func blr(_ rn: Int) -> UInt32 { 0xD63F_0000 | r(rn) << 5 }
    static func br(_ rn: Int) -> UInt32 { 0xD61F_0000 | r(rn) << 5 }
    static func ret(_ rn: Int = 30) -> UInt32 { 0xD65F_0000 | r(rn) << 5 }
    static func brk(_ imm: Int = 0) -> UInt32 { 0xD420_0000 | UInt32(imm & 0xFFFF) << 5 }
    static let nop: UInt32 = 0xD503_201F

    // MARK: floating point (double precision)

    static func fadd(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0x1E60_2800, rd, rn, rm) }
    static func fsub(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0x1E60_3800, rd, rn, rm) }
    static func fmul(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0x1E60_0800, rd, rn, rm) }
    static func fdiv(_ rd: Int, _ rn: Int, _ rm: Int) -> UInt32 { rrr(0x1E60_1800, rd, rn, rm) }
    static func fneg(_ rd: Int, _ rn: Int) -> UInt32 { 0x1E61_4000 | r(rn) << 5 | r(rd) }
    static func fsqrt(_ rd: Int, _ rn: Int) -> UInt32 { 0x1E61_C000 | r(rn) << 5 | r(rd) }
    static func frintm(_ rd: Int, _ rn: Int) -> UInt32 { 0x1E65_4000 | r(rn) << 5 | r(rd) }
    static func fabs(_ rd: Int, _ rn: Int) -> UInt32 { 0x1E60_C000 | r(rn) << 5 | r(rd) }
    static func fcmp(_ rn: Int, _ rm: Int) -> UInt32 { 0x1E60_2000 | r(rm) << 16 | r(rn) << 5 }
    static func fmovToD(_ d: Int, _ x: Int) -> UInt32 { 0x9E67_0000 | r(x) << 5 | r(d) }
    static func fmovToX(_ x: Int, _ d: Int) -> UInt32 { 0x9E66_0000 | r(d) << 5 | r(x) }
    static func fmov(_ rd: Int, _ rn: Int) -> UInt32 { 0x1E60_4000 | r(rn) << 5 | r(rd) }
    static func scvtf(_ d: Int, _ x: Int) -> UInt32 { 0x9E62_0000 | r(x) << 5 | r(d) }
    static func fcvtzs(_ x: Int, _ d: Int) -> UInt32 { 0x9E78_0000 | r(d) << 5 | r(x) }
    static func ldrD(_ rt: Int, _ rn: Int, _ off: Int = 0) -> UInt32 { unsignedOffset(0xFD40_0000, rt, rn, off, scale: 8) }
    static func strD(_ rt: Int, _ rn: Int, _ off: Int = 0) -> UInt32 { unsignedOffset(0xFD00_0000, rt, rn, off, scale: 8) }
    static func ldrD(_ rt: Int, _ rn: Int, index rm: Int) -> UInt32 { 0xFC60_7800 | r(rm) << 16 | r(rn) << 5 | r(rt) }
    static func strD(_ rt: Int, _ rn: Int, index rm: Int) -> UInt32 { 0xFC20_7800 | r(rm) << 16 | r(rn) << 5 | r(rt) }
}
