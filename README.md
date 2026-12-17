# Forge

A native macOS code editor and programming language, built from scratch in Swift with no third-party dependencies.

Forge is a small, statically typed language with type inference, structs, enums, generics, closures and pattern matching. Programs are compiled to ARM64 machine code at run time by a hand-written JIT (no LLVM, no generated C or Swift), edited in a hand-written text editor, and can be changed while they run.

> **Status:** the code builds and passes its own self-test, and the GUI app has been double-click launched on macOS 26.6.2 (M5). See [AUDIT.md](AUDIT.md) for exactly what was and was not verified.

## What is in it

| Area | What it does | Where |
|------|--------------|-------|
| Language | Hand-written lexer, parser with error recovery, type checker with inference and exhaustiveness checks, tree interpreter (the reference semantics) | `Sources/Language/` |
| IR | SSA intermediate representation, lowering, verifier, constant folding, value numbering, dead-code removal, inlining | `Sources/IR/` |
| JIT | ARM64 instruction encoder, linear-scan register allocator, `MAP_JIT` code buffer, stack maps | `Sources/JIT/` |
| Runtime | Precise generational garbage collector: copying nursery, mark-sweep old space, card-marking write barrier | `Sources/Runtime/` |
| Editor | Piece table, multiple cursors, undo tree, incremental highlighting, autocomplete, inline errors, custom text view (no `NSTextView`) | `Sources/Editor/`, `Sources/App/` |
| Live mode | Programs run in a separate worker process; edits are hot-swapped into the running program and its state is kept | `Sources/Live/` |
| Debugger | Breakpoints, stepping, call stack and variables, running on JIT machine code | `Sources/Live/`, `Sources/JIT/` |
| Shaders | Pixel functions are compiled to Metal and compared against the CPU result | `Sources/Shader/` |
| Tests | Unit tests plus a differential fuzzer (random programs run on the interpreter, the IR evaluator and machine code, results must match) | `Sources/SelfTest/` |

## A taste of the language

```forge
struct Vec2 { var x: Float; var y: Float }

enum Shape {
    Circle(Float)
    Rect(Float, Float)
    Empty
}

fn area(s: Shape) -> Float {
    match s {
        Circle(r) => 3.14159 * r * r,
        Rect(w, h) => w * h,
        Empty => 0.0,
    }
}

var counter = 0          // global state, kept across live edits

fn frame(t: Float) -> Unit {
    counter += 1
}
```

The full language is described in [SPEC.md](SPEC.md).

## Requirements

- A Mac with **Apple Silicon** (arm64 only)
- **macOS 14** or later
- Xcode command line tools (`xcode-select --install`) for `swiftc`

There is no Xcode project; everything is compiled by `build.sh`. The app will not build on Linux or Windows (it uses AppKit, Metal and ARM64 machine code).

## Build and run

```sh
cd forge
chmod +x build.sh
./build.sh          # build build/Forge.app
./build.sh run      # build, then open the app
./build.sh test     # build, then run the self-test (about 4 minutes)
```

The app is signed ad hoc with the `allow-jit` entitlement (`App/Forge.entitlements`) so that run-time code generation works. If Gatekeeper complains, right-click `build/Forge.app` and choose **Open**.

### Useful switches on the same binary

```sh
build/Forge.app/Contents/MacOS/Forge --selftest
build/Forge.app/Contents/MacOS/Forge --editbench            # 100,000-line editor timing
build/Forge.app/Contents/MacOS/Forge --bench "<source>"     # interpreter vs JIT
```

Environment variables: `FORGE_FUZZ_COUNT`, `FORGE_FUZZ_SEED` (fuzzer), `FORGE_SMOKE=<seconds>` (launch, print what the window shows, quit).

## Documentation

- [SPEC.md](SPEC.md): the Forge language
- [ARCHITECTURE.md](ARCHITECTURE.md): how the compiler, JIT, GC, editor, live mode and debugger fit together
- [AUDIT.md](AUDIT.md): requirement-by-requirement check, test results and known limits

## Known limits

- The GUI has been tested both in a real `NSWindow` inside the test process and by double-clicking the app from Finder on macOS 26.6.2 (M5).
- Metal tests need a Mac with a GPU. GPU floats are 32-bit, CPU floats 64-bit, so images match to a tolerance rather than bit for bit.
- Pausing a running program from the editor over the worker pipe is not built; a watchdog stops runaway programs.

## License

MIT. See [LICENSE](LICENSE).
