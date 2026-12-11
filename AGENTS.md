# Webbit — Coding Agent Guide

`webbit` is an agent-first Web framework written in MoonBit (`moonc v1.0.0-rc2`).
This guide records **verified** toolchain rules, workspace boundaries, and the single canonical authoring recipe so coding agents produce compiling, drift-free code on the first pass.

## Dual-Module Workspace Layout (`moon.work`)

- **`packages/webbit` (`z23cc/webbit`)**: **Physically zero third-party dependencies** (`moon.mod` has no `import` block). Contains:
  - Root author facade (`facade.mbt`): re-exports common primitives via `pub using` so app slices import only `"z23cc/webbit" @wb`.
  - Tier 0 (`schema/`, `spec/`): pure data, schemas, `Access`, `Effect`, `Fault`, `IntoFault`, `OpSpec`.
  - Tier 1 (`core/`, `http/`, `mcp/`, `testkit/`): pure Sans-IO execution kernel, `Authenticator`, atomic `IdempotencyStore`, `TraceSink`, `App::verify`, Sans-IO HTTP router/merge/SSE/discovery (`/llms.txt`, `/openapi.json`), first-party dual-transport MCP (`Streamable HTTP` + `STDIO`), and zero-port typed `TestHarness` + three-transport conformance suite (`z23cc/webbit/testkit`).
- **`packages/webbit-native` (`z23cc/webbit_native`)**: depends on `z23cc/webbit` and `moonbitlang/async@0.22.11`. Contains native HTTP/1.1 & STDIO runtime adapters (`runtime/`: `NativeHttpServer` / `serve_http`, `run_sse_with_heartbeat`, `serve_stdio` / `serve_stdio_io`), examples (`examples/issues`), and native concurrency/wire integration suites. Native-only runtime and integration packages must declare `supported_targets = "+native"` in `moon.pkg`.

## Canonical Authoring Recipe (1 Op Slice)

1. Put pure multi-target DTOs, `suberror` + exhaustive `IntoFault`, `@wb.object(...)` schemas, and `@wb.OpSpec::new(...)` in a spec package (name it `*_api_spec`, not `contract`, to avoid default blackbox alias collisions) importing only `"z23cc/webbit" @wb`.
2. Derive `#derive(Debug, Eq)` on input/output/error structs (`bind` requires `I : Eq, O : Eq` for sample round-trip verification).
3. Use `object` root schemas for all HTTP/MCP-bound inputs (`@wb.empty_object()` for parameterless ops); every `{param}` in `HttpBind::new(verb, path)` must be a scalar top-level field of `input`.
4. Use stock policies (`@wb.Policy::public_unit()`, `@wb.Policy::require_scopes([...])`) or `@wb.Policy::authenticated(scopes~, grant=...)`. Never branch on client-supplied origin inside handlers.
5. Keep handlers narrow: `async (C, I) -> O raise E`. Register with `@wb.bind(spec, policy, handler)`.
6. Always assert `app.verify(strict=true) == []` (or `router.verify(strict=true) == []` for HTTP apps, which also checks `RawRoute` collisions and `/llms.txt` budget) in tests.

## Verified MoonBit 1.0-rc2 Rules & Traps

- **Package manifests**: Always use `moon.work`, `moon.mod`, and `moon.pkg` (never legacy `.json` manifests). Separate top-level blocks with `///|`.
- **Modern constructors & stdlib**:
  - Use `Map([])` (not `Map::new()` or ambiguous `{}`), `StringBuilder()` (not `StringBuilder::new()`), and `.trim().to_owned()` (not `.to_string()`).
  - Use `#derive(Debug, Eq)` (not trailing `derive(...)`).
  - Avoid reserved keywords as parameter/field names (`define`, `method` are reserved; use `spec`, `verb`).
- **API evolution hygiene**: Keep evolving structs (`HttpBind`, `McpBind`, `Fault`, `Principal`, `OpMeta`, `AuthInput`) `pub` (read-only) with labelled constructors rather than `pub(all)` struct literals.
- **Error bounds & type erasure**:
  - Struct type parameters cannot carry `: Error` bounds (`struct Op[.., E : Error]` fails to parse). Erase via bounded generic `bind`.
  - Never return `Result[O, Err] raise` (`result_error_return` lint). Do not use `try?` (rejected on rc2).
- **Async lambda inference & cancellation cleanup (critical)**:
  - Anonymous `async fn(a, b) { ... }` without explicit `raise E` defaults to broad `Error` (`[4118]`). Prefer arrow lambdas `(a, b) => ...` for inline `grant` / `run` / `@async.with_timeout_opt` callbacks.
  - Never use `try ... catch { err => { cleanup; raise err } }` for async cleanup (`[0092] fragile_catch_all`). Use `defer` / `errdefer`.
  - Any `async` cleanup or post-commit settlement called inside `defer` / `errdefer` or protected from cancellation must be marked `nocancel` (`[0098] cancellable_defer`), as in `IdempotencyStore::abort` and `IdempotencyStore::complete`.
- **Bidirectional schemas (single-pass cached, no macros)**:
  - Use `@wb.object(b => { let f = b.req("k", ..., s => s.f); ...; r => { f: r.get(f), ... } })`. `ObjectBuilder` decodes each field once per call (no $O(2^d)$ re-decoding) and keeps JSON Schema, RFC 6901 pointers, encoding, and `secret=true` redaction in one source of truth.
  - Use `b.req_default(...)` for defaulted fields, `@wb.enum_str(...)` for closed string enums, `@wb.nullable(...)` for explicit JSON `null` (`b.opt` rejects explicit `null` unless wrapped in `nullable(...)`), and `String` IDs when 64-bit precision matters.

## Required Verification Loop

Run from the workspace root before every commit:

```sh
moon check --deny-warn --target native
moon check --deny-warn --target js
moon check --deny-warn --target wasm-gc
moon test --target native
moon test --target js
moon test --target wasm-gc
moon info && moon fmt
```

Notes on CI gates:
- Tier 0/1 zero-dependency purity is enforced physically by `packages/webbit/moon.mod` having no external `import`.
- On `wasm-gc`, `async test` blocks are reported as `unsupported` and exit `0`; treat `wasm-gc` as gating `moon check --deny-warn` plus all synchronous tests, and run async concurrency/cancellation tests on `native` (and `js` where supported).
- Inspect `pkg.generated.mbti` diffs after refactors to confirm intentional public API changes.
