# Forge

A standalone Swift editor and typed language built for Apple Silicon Macs without external packages. Code compiles directly into native 64-bit ARM instructions while running, and you can edit active programs without losing their state.

**Status:** Self-checks pass and the packaged app has now been tested by launching it directly from Finder on macOS 26.6.2 (M5). See the audit notes for check details.

## Core Pieces

- **Compiler & Runtime (`Sources/Language/`, `Sources/IR/`, `Sources/JIT/`, `Sources/Runtime/`):** Lexing, parsing, type inference, SSA passes, custom machine-code generation, and generational memory collection.
- **Editing & Live Reload (`Sources/Editor/`, `Sources/App/`, `Sources/Live/`):** Custom text view with multi-caret support, undo history, worker-process hot swapping, and breakpoints.
- **Graphics & Checks (`Sources/Shader/`, `Sources/SelfTest/`):** GPU pixel routines compared against CPU math alongside unit checks and random differential runs.

## Sample Syntax

```
struct Point { var px: Float; var py: Float }
var ticks = 0
fn step(dt: Float) -> Unit { ticks += 1 }
```

## Setup

Needs an Apple Silicon Mac on macOS 14 or newer plus Apple's command-line compiler tools. Linux and Windows are unsupported because rendering and code generation rely on native Apple frameworks.

```bash
chmod +x build.sh
./build.sh
./build.sh run
./build.sh test
```

Local ad-hoc signing includes the runtime code-generation permission; use Finder's context menu to open the bundle if macOS prompts on first launch.

## Flags and Env Options

Pass `--selftest`, `--editbench`, or `--bench "<code snippet>"` directly to the compiled binary inside the app bundle. You can also set `FORGE_FUZZ_COUNT`, `FORGE_FUZZ_SEED`, or `FORGE_SMOKE=<seconds>` to control test runs.

## Docs, Limits, and License

Check `SPEC.md`, `ARCHITECTURE.md`, and `AUDIT.md` for full design notes. Desktop double-click launching has been verified on macOS 26.6.2 (M5); GPU shader checks still require Apple graphics hardware (with 32-bit GPU vs 64-bit CPU float tolerances), and runaway worker code relies on a watchdog instead of manual pipe pausing. Released under the MIT license in `LICENSE`.
