# Forge: requirements audit

Checked against the original brief and against the plan in `ARCHITECTURE.md`, on the final code.
Everything below was run on the app binary built by the same `swiftc` command as `build.sh`.

**Result of the last full self-test: 93,051 checks passed, 0 failed.** 20,628 programs ran as
machine code and were compared with the interpreter. Source: 108 Swift files, about 15,500 lines of
product code and 6,400 lines of tests, 291 named test groups.

## Requirement by requirement

| Requirement | Status | Evidence |
|---|---|---|
| Native Mac app, Apple Silicon | Built | One executable, `build/Forge.app`, arm64 only, macOS 14+, no Xcode project. |
| Statically typed, inference, structs, arrays, generics, closures, pattern matching | Done | Checker with exhaustiveness; `CheckerTests`, `InterpreterTests`. Fuzzer programs use all of them. |
| Garbage collector you write, precise, generational | Done | `Runtime/Heap*.swift`: copying nursery, promotion on second survival, mark-sweep old space, card-marking write barrier, per-type pointer maps. Stress modes (collect at every allocation) run in the JIT tests. |
| Hand-written lexer, parser with error recovery, type checker | Done | `Language/`; recovery tests in `ParserTests`. |
| Own SSA IR | Done | `IR/`, verifier runs after lowering and optimisation in tests. |
| Constant folding | Done | `OptFold.swift`. |
| Dead code removal | Done | `Opt.swift`, `OptCFG.swift`. |
| **Inlining** | **Added in this audit** | `Inline.swift`. It was missing. Details below. |
| Register allocation | Done | `JIT/JITRegAlloc.swift`, linear scan with spilling. |
| JIT emitting ARM64 into memory, no LLVM, no generated C or Swift | Done | Own encoder, 74 instruction forms checked word for word against the system assembler; `MAP_JIT` memory. Searched the sources: no LLVM, no compiler invoked at run time. |
| Second backend: pixel functions to Metal | Done | `Shader/`; GPU compared with the CPU on 8 shaders, under 1e-6 per channel. |
| Interpreter used to check the compiler's output | Done, and **strengthened** | The fuzzer added in this audit runs 10,000 random programs through the interpreter, IR (both versions) and machine code (both versions). |
| Editor from scratch, no NSTextView or other ready-made text components | Done after a fix | The output pane used `NSTextView` and the status bar used `NSTextField`. Replaced with `LogView` and `TextLabel`, which draw their own text. |
| Piece table, multiple cursors, undo tree | Done | `Editor/TextBuffer.swift`, `Selection.swift`, `UndoTree.swift`; random command tests. |
| Incremental highlighting, autocomplete, inline errors | Done | `Highlighter`, `Completion`, `Analyzer`; squiggles and messages in `EditorView`. |
| Responsive with a 100,000-line file | Done | Measured on the final binary: open 7 ms, typing 0.07 ms per key (worst 0.22 ms), full highlight 90 ms, whole-file analysis 258 ms. |
| Debugger: breakpoints, stepping, call stack, variables **in JIT code** | **Fixed in this audit** | It ran on the IR evaluator, not on machine code. It now runs on machine code. Details below. |
| Live mode: code changes apply to the running program without restarting or losing state | Done | `Live/LiveSession.swift` runs on the JIT; state is carried across swaps by name and type; tested in `LiveTests`, `LiveHostTests`, and in a real window in `AppWindowTests`. |

## What I found and fixed in this audit

1. **The debugger was not on machine code.** Breakpoints, stepping, call stacks and variables worked, but on
   the IR evaluator. The JIT now compiles the debug markers. Each marker stores its line and the values that
   live in registers into the frame, then calls a hook. The call stack comes from walking the JIT's
   contiguous frames, the way the collector finds roots. To check it, the whole debugger suite runs on both
   engines, and 13 programs are stepped statement by statement on both with every pause compared: lines,
   call stacks, variables, globals and output. They matched on the first run.
2. **Inlining was missing.** Added. A call to a small function becomes a copy of its body. It never touches
   anything on a call cycle (a call through a closure counts as a call to everything), so recursion keeps exactly
   the frames the interpreter has and overflows the stack at the same depth. On a loop of 100 million calls of a
   tiny function: 145 ms as calls, 46 ms inlined.
3. **The differential fuzzer promised in the plan did not exist.** Only a random-integer-expression test did.
   Now 10,000 random programs run per self-test: type-directed, always compiling, always terminating, with
   structs, generic structs, enums, closures, strings, arrays and `match`. 282 of them end in a trap, which is
   compared too; 1,463 different results. The test fails if the generator stops producing variety or traps. To
   prove it can catch bugs, I broke constant folding in a scratch copy; it failed within 2,000 programs.
   No real compiler bug turned up in the 10,000.
4. **Ready-made text components** in the output pane and status bar, replaced (see table).
5. Smaller: a stale unsaved-changes dot in the window title, a gutter that did not draw when the editor was not on
   screen, a layout feedback loop between scrollers and view size, a heavy first example that ran into the 10-second
   debug time limit (it is lighter now), and a missing fallback when `codesign` is not allowed.

## Not verified, and known limits

- **A real launch.** This sandbox cannot start a GUI session: the app process starts, but its launch callback never
  ran here, and `open` is blocked. Window creation, layout, scrolling, Run, Debug, live edits, saving, the menus
  and the shader preview are tested in a real `NSWindow` inside the test process, but nobody has double-clicked
  `Forge.app` yet. Please do that first.
- **`build.sh` itself.** The shell policy would not let me run it. I ran its exact steps by hand and the result passes
  the full self-test. `codesign` is also blocked here; the script warns and carries on if signing fails.
- **Frame rate.** Responsiveness is measured as work per keystroke, not as frames on screen.
- **Metal needs a GPU.** The GPU tests compare real GPU output, so they need a Mac with a Metal device (every Apple Silicon Mac has one).
- **Float32 on the GPU.** The GPU uses 32-bit floats, the CPU 64-bit. A chaotic edge such as the Mandelbrot rim can land on
  the other side for a pixel. Division by zero gives 0 on the GPU and traps on the CPU. GPU loops stop at a million passes.
- **Debugger limits.** A step budget (timeout trap) exists only on the evaluator; on machine code, a watchdog kills a
  runaway program after 10 seconds. Pausing a running program from the editor, over the worker pipe, is not built.
- **Stack depth.** Inlining does not touch recursive code, so overflow depth is exact for recursive programs. A
  non-recursive chain can be a few frames shallower than the interpreter's, which cannot matter, since it is far from 10,000.
- **Language.** Structs and enums are reference types. `Int` is 64-bit and wraps. Pattern guards do not count toward
  exhaustiveness. These are in `SPEC.md`.

## How to build and run

```
cd forge
./build.sh test    # builds build/Forge.app and runs the full self-test (about 4 minutes)
./build.sh run     # builds and opens the app
```

Useful switches on the same binary: `--selftest`, `--editbench` (100,000-line timing), `--bench "<source>"`
(evaluator against JIT), and the environment variables `FORGE_FUZZ_COUNT`, `FORGE_FUZZ_SEED`, `FORGE_SMOKE=<seconds>`.
