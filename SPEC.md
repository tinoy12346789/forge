# Forge language specification (v0.1)

Forge is a small, statically typed, expression-oriented language with type
inference. It is designed to be fully implementable in this project: every
feature listed here is in scope for the interpreter, the JIT and the type
checker. Anything not listed is not part of the language.

## 1. Lexical structure

- Source is UTF-8. Whitespace separates tokens. Newlines are not significant.
- Comments: `// to end of line` and nestable `/* block */`.
- Identifiers: `[A-Za-z_][A-Za-z0-9_]*`. Keywords: `fn let var struct enum match if else while for in
  return break continue true false as`.
- Integer literals: decimal `42`, hex `0xFF`, with `_` separators. Type `Int`.
- Float literals: `3.14`, `1e-3`, `2.5e10`. Type `Float`.
- String literals: `"text"` with escapes `\n \t \\ \" \u{XXXX}`.
- Operators, lowest to highest precedence:
  `||`, `&&`, `== != < <= > >=`, `..` (range, only in `for`), `| ^`, `&`, `<< >>`, `+ -`, `* / %`,
  unary `- !`, postfix call `()`, index `[]`, field `.`, cast `as`.

## 2. Types

| Type | Meaning |
|------|---------|
| `Int` | 64-bit two's-complement integer. Arithmetic wraps. |
| `Float` | IEEE 754 binary64. |
| `Bool` | `true` / `false`. |
| `Unit` | The empty value `()`. |
| `String` | Immutable UTF-8 string. Supports `+`, `len(s)`, `==`, and printing. |
| `[T]` | Growable array of `T`, bounds-checked. |
| `(A, B)` | Tuple, 2 to 4 elements. |
| `(A, B) -> R` | Function / closure type. |
| `S<T...>` | Struct or enum, optionally generic. |

There are no implicit conversions. `x as Float` and `y as Int` (truncates toward
zero, saturating; NaN becomes 0) are the only casts.

## 3. Declarations

```forge
struct Vec2 { var x: Float; var y: Float }
struct Pair<A, B> { let first: A; let second: B }

enum Shape {
    Circle(Float)
    Rect(Float, Float)
    Empty
}
enum Option<T> { Some(T); None }

fn area(s: Shape) -> Float {
    match s {
        Circle(r) => 3.14159 * r * r,
        Rect(w, h) => w * h,
        Empty => 0.0,
    }
}

fn map<T, U>(a: [T], f: (T) -> U) -> [U] {
    var out: [U] = []
    for i in 0..len(a) { push(out, f(a[i])) }
    out
}

let scale = 2.0          // global, immutable
var counter = 0          // global, mutable (this is the "live state")
```

- Top level holds `fn`, `struct`, `enum`, `let`, `var`. Order does not matter.
- Parameters must be annotated. Return types may be omitted and are inferred.
- Struct fields are `let` or `var`. **Structs and enums are reference types**
  (heap objects); assignment copies the reference. Construction: `Vec2(x: 1.0, y: 2.0)`;
  enum cases: `Circle(2.0)` (unambiguous cases need no prefix; `Shape.Circle(2.0)` also works).
- Generics are parametric, no constraints. They are monomorphised: the compiler
  emits one specialised copy per distinct type-argument list.

## 4. Expressions and statements

Everything is an expression; a block `{ ...; e }` has the value of its last
expression (or `()` if it ends with `;` or a statement).

- `let x = e` / `let x: T = e` immutable; `var x = e` mutable. Shadowing is allowed.
- `if c { a } else { b }`; without `else` the type is `Unit`.
- `while c { ... }`, `for i in lo..hi { ... }` (`hi` exclusive, `Int` only), `break`, `continue`.
- `return e`.
- Assignment: `x = e`, `x += e` (all arithmetic ops), `a[i] = e`, `s.f = e` (field must be `var`).
- Closures: `{ (x: Int) -> Int in x + 1 }` or with inferred types `{ x in x + 1 }`.
  Captured `let` values are copied; captured `var` variables are shared through a heap cell.
- Builtins: `len(a|s)`, `push(a, x)`, `pop(a)` (traps if empty), `print(x)` for
  `Int Float Bool String`, `sqrt sin cos abs min max floor` on `Float`/`Int` as typed,
  `toString(x)`.

### Pattern matching

```
pattern := _                         wildcard
         | name                      binding (always matches)
         | literal                   Int, Bool, String, Float
         | Case(p, ...) | Case       enum case
         | StructName(f: p, ...)     struct pattern (listed fields only)
         | (p, p)                    tuple
         | p | p                     alternatives (same bindings)
         | p if guard                guard (after a pattern, in an arm)
```

`match` must be exhaustive; the checker rejects non-exhaustive matches (guards
do not count toward exhaustiveness).

## 5. Type inference

Hindley-Milner style unification within a function body:

- `let` and `var` without annotation take the initialiser's type.
- Closure parameters without annotation are inferred from use or expected type.
- Empty array literals `[]` need a known element type from context or annotation.
- Integer literals are `Int`, float literals `Float` (no literal polymorphism).
- Generic function calls instantiate type variables by unification with the arguments.
- Function signatures (parameters) are the only place types are mandatory.

## 6. Runtime semantics and traps

Both the interpreter and the JIT implement exactly the same behaviour. A *trap*
stops the program with a named error; it never corrupts the host.

| Situation | Result |
|-----------|--------|
| Integer `+ - *` overflow | wraps (two's complement) |
| `/` or `%` by zero | trap `DivideByZero`. `Int.min / -1` wraps to `Int.min`, `Int.min % -1` is 0 |
| Shifts | shift count taken `& 63` |
| Array index out of range | trap `IndexOutOfRange` |
| `pop` on empty | trap `EmptyArray` |
| Float ops | IEEE 754, no traps; `==` on NaN is false |
| Float to Int cast | truncate toward zero, saturate, NaN -> 0 |
| Stack depth over 10,000 frames | trap `StackOverflow` |
| Heap exhausted (default 256 MB) | trap `OutOfMemory` |
| Step budget exceeded (live mode / tests) | trap `Timeout` |

Evaluation order is left to right. `&&` and `||` short-circuit. Strings compare
by value.

## 7. Memory

Automatic, precise, generational garbage collection (see ARCHITECTURE.md). There
is no manual memory management and no way to observe addresses.

## 8. Live mode contract

A *live program* is a set of top-level declarations that includes:

```forge
fn frame(t: Float) -> Unit        // called repeatedly by the host (default 60 times a second)
```

- Top-level `var`/`let` globals form the program **state**.
- On edit, the new code is compiled; if it type-checks, running code is
  replaced between two `frame` calls. Globals keep their values when a global with
  the same name and type still exists; new or retyped globals are initialised from their
  initialiser; removed globals are dropped. Struct values in state are migrated field by
  field by name (new fields get zero values: `0`, `0.0`, `false`, `""`, `[]`, or
  the first nullary enum case).
- If the new code does not compile, the old code keeps running and the errors
  are shown inline.

## 9. Pixel functions (Metal backend)

A pixel function is any function with this exact shape:

```forge
fn shade(x: Float, y: Float, t: Float) -> Vec4      // x, y in 0..1; Vec4 is a built-in struct (r, g, b, a: Float)
```

Allowed in the shader subset: `Int`, `Float`, `Bool`, `Vec2`, `Vec3`, `Vec4` (built-in structs
whose fields are `Float`), arithmetic, comparisons, `if`, `while`/`for` with bounded counts,
calls to other shader-subset functions, and `sin cos sqrt abs min max floor fract mix clamp`.
Not allowed: arrays, strings, closures, enums, recursion, heap allocation. The checker reports
exactly which construct blocks a function from being a shader. The CPU path (interpreter and
JIT) accepts the same function, so the Metal output can be compared to the CPU output.

## 10. Diagnostics

Errors carry a source range, a message and an optional fix hint. The parser
recovers at statement and declaration boundaries (synchronising on `;`, `}`,
and the start of the next declaration), so one file can report many errors,
and a broken file still produces a partial AST for highlighting and
autocomplete.
