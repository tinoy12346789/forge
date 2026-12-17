.text
add x0, x1, x2
add x3, x4, #5
sub x0, x1, x2
sub x3, x4, #4095
subs x0, x1, x2
adds x0, x1, #7
mul x0, x1, x2
sdiv x0, x1, x2
msub x0, x1, x2, x3
and x0, x1, x2
orr x0, x1, x2
eor x0, x1, x2
lslv x0, x1, x2
asrv x0, x1, x2
neg x0, x1
mvn x0, x1
mov x0, x1
movz x0, #1234
movz x0, #1, lsl #16
movk x0, #65535, lsl #48
movn x0, #5
cmp x1, x2
cmp x1, #9
csel x0, x1, x2, eq
cset x0, lt
cset w0, hi
ldr x0, [x1]
ldr x0, [x1, #8]
ldr x0, [x1, #32760]
str x0, [x1, #16]
ldur x0, [x1, #-8]
stur x0, [x1, #-16]
ldp x29, x30, [sp, #16]
stp x29, x30, [sp, #-16]!
ldp x29, x30, [sp], #16
stp x19, x20, [sp, #32]
ldr x0, [x1, x2, lsl #3]
str x0, [x1, x2, lsl #3]
ldrb w0, [x1]
strb w0, [x1, #3]
b #8
bl #-8
cbz x0, #12
cbnz x0, #-12
b.eq #16
b.ne #-16
b.lt #8
b.hs #8
blr x16
br x17
ret
ret x1
fadd d0, d1, d2
fsub d0, d1, d2
fmul d0, d1, d2
fdiv d0, d1, d2
fneg d0, d1
fcmp d0, d1
fmov d0, x1
fmov x0, d1
fmov d0, d1
scvtf d0, x1
fcvtzs x0, d1
ldr d0, [x1, #8]
str d0, [x1, #8]
ldr d0, [x1, x2, lsl #3]
stp d8, d9, [sp, #16]
ldp d8, d9, [sp, #16]
brk #0
nop
sxtw x0, w1
uxtb w0, w1
tst x1, x2
sbfx x0, x1, #0, #8
