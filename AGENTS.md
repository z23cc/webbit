# Webbit — Coding Agent Guide

`webbit` is an agent-first Web framework written in MoonBit (`moonc v1.0.0-rc2`).
This guide records **verified** toolchain rules, architectural boundaries, and canonical patterns so every change compiles cleanly across targets on the first pass.

## Layered Architecture & Target Rules

- **Tier 0 (`schema/`, `contract/`)**: Pure `moonbitlang/core` only. Zero third-party dependencies, zero `moonbitlang/async` imports, zero OS/server IO. Must pass `moon check --deny-warn` on `native`, `js`, and `wasm-gc`.
- **Tier 1 (`core/`, future `http/`, `mcp/`, `discovery/`, `testkit/`)**: Pure Sans-IO MoonBit only. Never import `moonbitlang/async` or platform sockets in Tier 1; use plain `async` function types and `pub(open) trait` seams (`IdempotencyStore`, `TraceSink`, etc.). Must pass `moon check --deny-warn` on `native`, `js`, and `wasm-gc`.
- **Tier 2 (`runtime/native/`, `phase0_probe/server/`)**: Platform adapters only. Isolate native-only packages with `supported_targets = "+native"` in `moon.pkg`.

## Verified MoonBit 1.0-rc2 Rules & Traps

- **Package manifests**: Always use `moon.mod` and `moon.pkg` (never legacy `moon.mod.json` / `moon.pkg.json`). Separate top-level blocks with `///|`.
- **Modern constructors & stdlib**:
  - Use `Map([])` (not `Map::new()` or ambiguous `{}`), `StringBuilder()` (not `StringBuilder::new()`), and `.trim().to_owned()` (not `.to_string()`).
  - Use `#derive(Debug, Eq)` (not trailing `derive(...)`).
  - Avoid reserved keywords as parameter/field names (`define`, `method` are reserved; use `spec`, `verb`).
- **Error bounds & type erasure**:
  - Struct type parameters cannot carry `: Error` bounds (`struct Op[.., E : Error]` does not compile). Define pure `OpSpec[I, O, E]` data and erase via a bounded generic constructor `bind[Env, C, I : Eq, O : Eq, E : Error + IntoFault](...) -> Op[Env]`.
  - Keep handlers narrow: `async (C, I) -> O raise E`. Never return `Result[O, Err] raise` (triggers `result_error_return` lint). Do not use `try?` (rejected on rc2).
  - `Policy::grant` uses narrow `async (Env, Principal) -> C raise PolicyError`. Async cancellation propagates outside both `PolicyError` and domain `E` catches without triggering `IntoFault`.
- **Async lambda inference (critical)**:
  - Anonymous `async fn(a, b) { ... }` without explicit `raise E` defaults to broad `Error` (error `[4118]`).
  - Prefer arrow lambdas `(a, b) => ...` for inline `grant` / `run` / `@async.with_timeout_opt` callbacks: they infer both `async` and the exact narrow error type, and pure sync lambdas `(_, _) => "pong"` coerce cleanly without `unused_async`.
- **Bidirectional schemas (no macros, no reflection)**:
  - Use the single canonical `@schema.object(b => { let f = b.req("k", ..., s => s.f); ...; r => { f: r.get(f), ... } })` callback. Top-down inference types `s` with zero annotations, avoids arity variants, and keeps JSON Schema, RFC 6901 multi-error decoding, wire encoding, and `secret=true` trace redaction in one source of truth.
- **Async trait objects**:
  - `pub(open) trait` supports `async` methods and erases cleanly to `&Trait` in zero-dependency packages (`&IdempotencyStore`).
- **Package alias hygiene**:
  - Blackbox tests implicitly alias the package under test by its final directory segment (e.g., `foo/contract` -> `@contract`). Give imported framework packages an explicit alias if directory names match, or choose distinct package names.
- **Wire-safe MCP tool names**:
  - Do not put dots in MCP tool names (`issues_rename`, not `issues.rename`); `App::verify()` rejects non-`[A-Za-z0-9_-]+` MCP tool names.

## Required Verification Loop

Run from the repo root before committing any change:

```sh
moon check --deny-warn --target native
moon check --deny-warn --target js
moon check --deny-warn --target wasm-gc
moon test --target native
moon test --target js
moon test --target wasm-gc
moon info && moon fmt
```

Inspect `pkg.generated.mbti` diffs after refactors: an unchanged `.mbti` confirms no public API break.
