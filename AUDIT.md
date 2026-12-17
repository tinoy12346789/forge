# Audit

## Verification Environment

- **Hardware:** Apple Silicon Mac (M5, arm64)
- **OS:** macOS 26.6.2
- **Signing:** Local ad-hoc signature with `App/Forge.entitlements` (`allow-jit`)

## Requirement Checks

- **Desktop GUI launch (Verified):** `build/Forge.app` was double-click launched directly from Finder on macOS 26.6.2 (M5) and opened without crashing.
- **Embedded window check (Verified):** Tested inside a live `NSWindow` during `--selftest` runs.
- **Language, IR, JIT, and GC (Verified):** Built-in unit checks and differential fuzzing (`--selftest`) pass across interpreter, IR evaluator, and ARM64 machine code.
- **Metal shaders (Partial):** Runs on Apple GPU hardware; 32-bit GPU floats match 64-bit CPU floats within tolerance rather than bit for bit.
- **Worker process control (Known limit):** Runaway programs are stopped by a watchdog; manual pausing over the editor worker pipe is not yet implemented.

## Gatekeeper Note

Because the app bundle is signed ad hoc rather than notarized, first-time Finder launches may require right-clicking `build/Forge.app` and selecting **Open** if Gatekeeper prompts.
