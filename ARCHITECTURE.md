# Forge architecture

Platform: Apple Silicon only, macOS 14+. Swift and Apple frameworks only.
Layout: one Swift module compiled by `build.sh` with `swiftc` (no Xcode project).

## Source layout (planned)

```
Sources/
  Language/   Lexer, Token, AST, Parser (with recovery), Types, TypeChecker, Monomorphizer, Exhaustiveness
  IR/         SSA IR, Lowering, Verifier, Passes (fold, DCE, inline), Printer
  Interp/     Value model, tree interpreter (the reference semantics)
  Runtime/    Heap, generational GC, object layouts, builtins, traps
  JIT/        ARM64 encoder, linear-scan allocator, code buffer (MAP_JIT), stack maps, debug info
  Shader/     Shader-subset checker, Metal Shading Language emitter, Metal pipeline
  Editor/     Piece table / rope, cursors, undo tree, highlighter, completion (headless core) and the AppKit text view
  Live/       Worker process, hot swap, watchdog, debugger protocol
  App/        Windows, menus, panes
  SelfTest/   Test harness, unit tests, random program generator, differential runner
build.sh
```

## Pipeline

```
source -> Lexer -> Parser -> AST -> TypeChecker -> typed AST -> Monomorphizer
      typed AST ----------------------------------------> Interpreter   (reference semantics)
      typed AST -> Lowering -> SSA IR -> passes -> JIT (ARM64)           (fast path)
      typed AST -> shader checker -> Metal emitter -> Metal pipeline    (pixel functions)
```

The interpreter works on the typed AST so it shares nothing with the IR or the
JIT. That independence is what makes differential testing meaningful: a bug in
lowering, optimisation, register allocation or encoding shows up as a mismatch.

## Processes and threads

- **Editor process (main app):** UI thread, a background compile thread (parse,
  check, highlight tokens, diagnostics), and the Metal view.
- **Worker process:** the same executable re-launched with `--worker`. It owns the
  JIT code buffer, the Forge heap and the running program. It talks to the editor over
  pipes (length-prefixed binary messages): load code, hot-swap, pause, step,
  inspect, output, heartbeat. User code can loop forever or crash (SIGSEGV, SIGILL); the
  editor kills and restarts the worker and shows the cause. Nothing the program does
  can reach the editor's memory.
- Generated code polls a **safepoint flag** at every loop back-edge and function
  entry. The flag requests: pause (debugger), GC, hot swap, stop (watchdog). A
  step budget in test mode uses the same mechanism.

## Garbage collector (precise, generational)

- **Young generation:** bump-allocated nursery, 4 MB by default, copying
  (Cheney). Survivors are copied to a survivor space, and promoted to old on the second
  survival.
- **Old generation:** mark-sweep with a free list over size-class pages, large objects
  in their own allocation. Triggered when old space grows 2x since the last collection.
- **Write barrier:** a card table; every store of a reference into an object marks its
  card, and minor GC scans dirty cards of old space as roots.
- **Precision:** every heap object has a header (type id, size, mark/forward bits); the
  type id selects a pointer map. Interpreter roots are explicit frames. JIT roots come
  from **stack maps** recorded at each safepoint call site: which frame slots and which
  callee-saved registers hold references. Values are tagged by type, never guessed.
- GC runs only at safepoints, so compiled code never sees an object move mid-operation.
  Reference values in registers across a call are spilled into slots listed in the stack
  map, and reloaded after the call.
- Stress modes for testing: collect at every allocation, and randomised collection.

## SSA IR

Typed three-address IR. Functions are lists of basic blocks with block arguments (no phi
instructions). Value kinds: `i64`, `f64`, `bool`, `ref`. Instructions: constants,
integer/float arithmetic, compares, loads/stores of fields and array elements (with
barrier), calls (direct, indirect, runtime), allocation, safepoint polls, bounds and
zero checks (trap blocks), branches. Passes: constant folding, algebraic
simplification, redundancy elimination (value numbering), dead-code removal, trivial block
parameter removal, block merging, and inlining. A verifier runs after lowering and after
optimisation in tests.

**Inlining** (`Inline.swift`) copies the body of a small function (at most 40 instructions and 8
blocks) into its callers. A call splits its block; the callee's `ret`s branch to the second half,
whose parameter is the call's result. Nothing on a call cycle is inlined into or out of, and a
function that calls through a closure counts as calling every function, so recursion keeps exactly
the frames the interpreter has: a recursive program overflows the stack at the same depth,
optimised or not. Cleaning up runs before and after each of up to 3 inlining rounds.

## JIT (ARM64)

- Direct machine-code emission with an instruction encoder written from the ARMv8-A
  encoding tables (`add`, `sub`, `mul`, `sdiv`, `msub`, `ldr`, `str`, `ldp`, `stp`,
  `b`, `b.cond`, `cbz`, `bl`, `blr`, `fadd...`, `fcvtzs`, `scvtf`, `movz/movk`, ...). No
  assembler, no LLVM, no text output.
- Memory: `mmap` with `MAP_JIT`, `pthread_jit_write_protect_np` toggling, and
  `sys_icache_invalidate` after every write. The app is signed ad hoc; `build.sh` adds the
  `allow-jit` entitlement so a hardened build would still work.
- Register allocation: linear scan over live intervals, with spilling. Values that live across a call
  go to callee-saved registers or to the frame. Reference values always stay in frame slots, which is
  how the collector finds and updates them. Registers with a fixed job: `x19` frame base, `x20`
  runtime context, `x21` function table, `x22` stack limit, `x23` remaining call depth.
- Calls to the runtime (allocation, traps, GC, builtins) go through a table of C-ABI
  function pointers.
- All Forge function calls go through a **function table** (indirect `blr`); this is
  what makes hot swapping possible.

## Debugger

Debug builds run as machine code. The same program also runs on the IR evaluator, which the tests
use to check that the machine-code debugger shows exactly what the evaluator shows.

- A debug build is lowered with `debugSource` set and is not optimised. Before every statement
  the lowerer emits a `dbg` instruction carrying the source line and the current value of every
  in-scope variable (shared variables are read through their box; a later `let` of the same
  name hides the earlier one). `IRModule.debugSites` holds each site's variable names and
  types.
- **In machine code**, a `dbg` stores its site and line, and the values of the variables that live in
  registers, into the function's frame, then calls a hook with the frame base and the call depth.
  Reference variables are already in frame slots (the collector's), constants are known at compile time.
  Every call gets a number from a counter in the runtime context, so the debugger can tell one call
  from the next. The call stack is found the way the collector finds roots: frames are contiguous
  on the value stack and slot 0 of each names its function (`JITDebug.swift`). `dbg` counts as a
  call for register allocation, so variables survive it. To stop the program the hook throws,
  which becomes a trap that unwinds the machine-code stack as any other trap does.
- On the evaluator, a stack of debug frames plays the same role. The hook (in
  `Debugger.swift`) is shared and decides whether to stop: a breakpoint on that line, a step in / over / out
  by call depth, an entry stop, or a pause request. A statement on the same line as the one
  just before it in the same call never stops by itself. While stopped, the program waits
  inside the `onPause` call, so no extra thread is needed.
- A pause carries the call stack (innermost first, each with its line and variables), the
  globals, and everything printed so far. Values are read with `StateCodec`; arrays are cut at
  100 elements and nesting at 60 levels, so a pause is small and always fits one message.
- In the worker process the conversation stays request, then reply: `debugStart` and each
  `debugCommand` are answered with `debugPaused` or `debugDone`. While the program is stopped
  nothing is owed, so the watchdog cannot fire on a program that is merely waiting at a
  breakpoint. A program that runs too long without stopping is killed
  (`DebugHost.runTimeout`). Breakpoints travel with every command, so they can change while
  stopped.
- Live mode can be debugged too: breakpoints fire inside `frame(t)` and the globals are shown. The worker
  process always debugs on machine code. A step budget (timeout trap) exists only on the evaluator.
- Not built: pausing a running program from the editor over the pipe (the worker is busy and
  does not read). In-process `requestPause` exists; over the pipe, the watchdog is the way out.

## Metal backend

The emitter works from the typed AST, not the SSA IR as first planned: Forge's `if`, loops and
blocks are structured, so they map straight onto MSL, while SSA would need its loops rebuilt.

- `ShaderCheck.swift` decides whether a function can be a shader and reports every blocking
  construct with its position: arrays, strings, closures, tuples, enums, `match`, globals,
  recursion, generics, `print`, and any value type outside Int, Float, Bool and structs of those.
  A pixel function is `fn name(x: Float, y: Float, t: Float) -> Vec4`.
- `MSLEmitter.swift` writes Metal source: each Forge expression becomes statements plus a pure
  C expression; `if` and blocks used as values go through temporaries; operands are saved in
  temporaries when a later operand has side effects, so evaluation order is the CPU's.
  Locals are renamed `name_id`, so shadowing works. Structs become `S_Name` structs.
- `ShaderRender.swift` compiles the source at run time (no offline Metal toolchain needed, fast
  math off), draws into a buffer, and has the CPU renderers (interpreter, IR evaluator, JIT) and
  the image comparison. Pixel (c, r) samples x = (c + 0.5) / width, y = (r + 0.5) / height.

Matches the CPU exactly: Int wraps, `/` and `%` follow the interpreter (MIN / -1 included), shifts
mask the amount to 6 bits, Float to Int saturates (NaN gives 0), and fract, mix, clamp, min, max
and abs use the interpreter's formulas. Differs, and cannot be helped:

- Float is 32-bit on the GPU and 64-bit on the CPU, so images agree to a tolerance (measured:
  under 1e-6 per channel on the sample shaders), not bit for bit. Chaotic edges (such as the rim
  of the Mandelbrot set) can fall on different sides for a few pixels.
- Division or remainder by zero gives 0 on the GPU; on the CPU it traps.
- A loop stops after 1,000,000 passes on the GPU, so a runaway loop cannot hang the display.

## Live mode

1. The editor compiles on each pause in typing. Errors never replace running code.
2. On success the worker receives the new module, compiles it into a fresh code region,
   and at the next safepoint between two `frame` calls swaps function-table entries
   and migrates state according to SPEC section 8.
3. A heartbeat per frame, plus the safepoint stop flag, lets the editor kill a stuck worker
   after 2 seconds and restart with the last good code and **last known state snapshot**
   (state is serialised to the editor every second).

## Editor (from scratch)

- **Storage:** piece table over an append-only buffer, with a line index (balanced tree
  of line lengths) for O(log n) line/offset conversion.
- **Cursors:** a sorted set of selections; every edit is applied to all cursors in one
  transaction.
- **Undo:** a tree of transactions; undo/redo walk the tree, and branches are kept.
- **Rendering:** a custom `NSView` drawing with Core Text lines, only the visible range,
  own caret, selection and scrolling. Key input goes through `NSTextInputClient`, so input
  methods and dead keys work (the plan first said to skip that). No `NSTextView`,
  `NSTextField` text storage or `NSLayoutManager`.
- **Highlighting:** the lexer is resumable per line with a small state (in a block
  comment or not, string or not); edits invalidate from the edited line until the lexer
  state at a line start matches the cached state again.
- **Autocomplete:** scope-aware identifiers, struct fields after `.`, enum cases,
  builtins, using the last good typed AST plus the partial AST.
- **Inline errors:** diagnostics with ranges, drawn as underlines and end-of-line messages.
- **Performance target:** open and scroll a 100,000-line file; typing latency under
  16 ms. Verified in the self-test by measuring edit, highlight and layout work on a
  generated 100,000-line file (GUI frame rate itself is verified by hand).

## App shell (Sources/App)

One executable. `main.swift` dispatches on the first argument: `--selftest`, `--worker` (the
isolated worker, the same file started again), or, with no command, the app.

- `EditorMetrics` is the pure layout arithmetic (columns, tab stops, byte offset to screen
  column, visible lines), tested without a window.
- `EditorView` draws a `Document` (colours from the incremental highlighter, squiggles from
  the analyzer, selections, blinking carets, a gutter with line numbers, breakpoints and the
  stopped-line arrow) and turns keys, the mouse and menu actions into document edits. Breakpoints
  follow their lines when text is added or removed. `CompletionPopup` shows suggestions.
- `SessionController` runs what the editor holds, with no views: a plain run (`RunHost`: the worker
  compiles with the optimiser and runs `main` on the JIT), a live program (`LiveHost`, hot swap
  while typing), the debugger (`DebugHost`), or a shader preview (Metal, in this process). It
  reports through callbacks on a queue it is given, so tests drive it headlessly.
- `EditorWindowController` assembles the window: editor, then on the right the shader picture
  (only for shaders), the call stack and variables (only while stopped) and the output; a
  toolbar, and a status bar. Panes are added and removed, because a split view brings hidden
  panes back when a divider moves.
- No ready-made text component is used anywhere in the window: the editor, the output log
  (`LogView`) and the status labels (`TextLabel`, also in the variables panel) are views that draw
  their own text. The only stock controls are buttons, split views, scroll views and the outline
  view that lists variables.
- `ForgeAppDelegate` has the menu bar (File, Edit, Run, View, Window), several windows, open and
  save, and four examples.
- `FORGE_SMOKE=<seconds>` makes the real app run its first program, print what its window shows
  and quit, so a build can be checked for launching without a person.

Analysis (parse and check) runs on the main thread, 0.2 s after the last edit; it is fast enough
for a program a person edits live. The plan's separate compile thread was not needed.

`build.sh` compiles everything with `swiftc` into `build/Forge.app`, signs it ad hoc with the JIT
entitlement, and can run the self-test (`./build.sh test`) or open the app (`./build.sh run`).

## Test plan

1. **Unit tests (200+):** lexer, parser incl. recovery, checker, exhaustiveness, interpreter,
   GC (including stress modes), IR passes, encoder (each instruction checked against
   the architecture reference encodings), regalloc, piece table, cursors, undo tree,
   highlighter, completion, shader emitter output.
2. **Differential fuzzing (built, `FuzzTests.swift`):** a type-directed generator creates terminating random
   programs (bounded loops, bounded recursion) using ints, floats, bools, arrays,
   structs, enums, generics, closures, strings and `match`. Each program runs on the interpreter,
   the IR evaluator (before and after optimisation) and machine code (both versions); the result,
   the printed output and the trap must be identical (floats are compared in their printed form).
   10,000 programs per `--selftest`, seeded and reproducible (`FORGE_FUZZ_COUNT`,
   `FORGE_FUZZ_SEED`); a failure prints the program with its seed on the first line. The run
   also checks that the generator keeps producing variety and a few per cent of trapping programs,
   so it cannot pass by producing trivial programs. Deliberately breaking constant folding in a
   scratch copy made it fail within 2,000 programs.
3. **Isolation tests:** infinite loop, deep recursion, a deliberate crash instruction and
   a runaway allocation in the worker must leave the editor responsive.

## Staged delivery

| Stage | Contents | Gate |
|-------|----------|------|
| 1 | Lexer, AST, parser with recovery, type checker (inference, generics, patterns, exhaustiveness) | unit tests pass |
| 2 | Values, heap and generational GC, tree interpreter, builtins, traps | tests + GC stress pass |
| 3 | SSA IR, lowering, verifier, optimisation passes, IR evaluator check | tests pass; IR output equals interpreter on fuzz |
| 4 | ARM64 encoder, register allocator, JIT, stack maps, JIT GC integration | 10,000 program differential run passes |
| 5 | Piece table, cursors, undo tree, highlighter, completion (headless) | tests + 100,000-line timing pass |
| 6 | Worker process, live hot swap, watchdog, debugger | isolation tests pass |
| 7 | Metal backend | CPU vs GPU image comparison on sample shaders |
| 8 | AppKit editor view and app shell, `build.sh`, final review | app builds and launches |

## Known risks

1. **JIT correctness** (encodings, register allocation, stack maps): mitigated by encoder
   tests against reference encodings and the 10,000-program differential run.
2. **GC and JIT interplay** (a missed root is a silent corruption): GC stress mode in every
   differential run.
3. **Hot swap with changed struct layouts:** migration by field name, tested with scripted edits.
4. **Editor performance at 100,000 lines:** every operation must be O(log n) or O(visible); tested
   with timings.
5. **Scope:** this is far more than one session can finish at once; delivery is staged
   and each stage reports exactly what is done and what is not.
