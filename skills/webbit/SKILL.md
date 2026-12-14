---
name: webbit
description: Author, test, and verify MoonBit Agent-First HTTP + MCP services with z23cc/webbit@0.3.0, z23cc/webbit_native@0.3.0, and optional z23cc/webbit_browser@0.1.0. Use when building MoonBit APIs, MCP servers, persistent keyed writes, or WebMCP forms with Webbit.
---

# Webbit 0.3 Authoring Skill

Follow this canonical recipe to build compiling, verified MoonBit HTTP + MCP services on the first pass (`moonc v1.0.0-rc2`).

## 1. Module & Package Layout

Add matching core/native versions in `moon.mod`:

```text
import {
  "z23cc/webbit@0.3.0",
  "z23cc/webbit_native@0.3.0",
  "moonbitlang/async@0.22.11",
}
```

Add `"z23cc/webbit_browser@0.1.0"` only in browser JS bundles (`supported_targets = "+js"`).

Split every application cleanly:
- `<name>_api_spec/`: pure multi-target DTOs, `suberror` + `IntoFault`, `@wb.record` / `@wb.object` schemas, and `@wb.OpSpec::new(...)`. Import **only** `"z23cc/webbit" @wb`. Do not name this package `contract` (avoids blackbox alias collisions).
- `server/` (`supported_targets = "+native"`): policies, `@wb.bind(...)`, handlers, and `App[Env]` wiring. Put test-only imports (`moonbitlang/async`, `z23cc/webbit/testkit`) in `for "wbtest"` (for `*_wbtest.mbt`) or `for "test"` (for `*_test.mbt`).
- `cmd/main/` (`supported_targets = "+native"`, `pkgtype(kind: "executable")`): native HTTP/1.1 + STDIO MCP entrypoint.

## 2. Canonical Spec & Fault Contracts

- Derive `#derive(Debug, Eq)` on all input/output/error types (add `ToJson, FromJson` for `@wb.enum_str` enums).
- Use object-shaped root schemas for HTTP/MCP inputs (`@wb.empty_object()` when parameterless). Every `{param}` in `HttpBind::new(verb, path)` must be a top-level scalar field of `input`.
- Use `@wb.record(a => b => Foo::{ a, b, }, ...)` matching constructor argument order, or `@wb.object(...)` for named field handles. Give same-typed fields distinct values in `input_samples` / `output_samples` so strict verification catches field swaps.
- Map every domain `suberror` exhaustively via `IntoFault` with stable `code`, RFC 6901 `pointer` (for field errors), recovery `hint`, and `suggested_ops` (supported on `Fault::validation(..., suggested_ops=[...])` as well).
- For non-repeatable writes (deductions, creations, state transitions), set `effect=Mutating, idempotent=false, replay=Required`. (`idempotent=true` describes safety *without* a key; it does not enable replay storage.)

## 3. Critical Authorization & Write-Safety Rules

1. **`Policy::require_scopes` injects `Principal`, NOT `Env`**:
   - Use `@wb.Policy::authenticated(scopes=["..."], grant=(env, p) => (env, p))` whenever the handler needs `Env`.
   - Never branch on client-supplied `Origin` inside handlers.
2. **Per-record ACL & revocation belong in `bind(..., authorize?=...)`, NOT inside the handler**:
   - Cached replays skip the handler. Pass `authorize=(cap, input) => ...` to `@wb.bind(...)` so resource-level authorization runs after input decoding and `grant`, and **before** `IdempotencyStore::begin`.
3. **Uncertain external writes MUST return `@wb.Fault::outcome_unknown(...)`**:
   - Normal domain errors call `IdempotencyStore::abort` and release the replay key.
   - If a remote/external write times out or fails after it may have committed, return `@wb.Fault::outcome_unknown(...)` (sets `write_outcome=Unknown`). The kernel skips `abort`, clears `lease.active`, calls `abandon(lease)`, and retains the claim as `Uncertain` for reconciliation.
4. **Persistent `IdempotencyStore` & `abandon(lease) nocancel`**:
   - Never ship `MemoryIdempotencyStore` for durable writes that must survive restarts.
   - Implement `async fn abandon(Self, ReplayLease) -> Unit nocancel` on custom stores to immediately roll back uncommitted local DB transactions and release locks/handles on cancellation or `OutcomeUnknown`.
   - Release the replay key inside `abandon` **only** when the local transaction atomically covered *all* side effects of the operation and physically rolled back.
   - Store keys with exact byte length (`BLOB` / `sqlite3_bind_blob` with `Bytes::length()`), never C NUL-terminated string APIs. Never hijack `PRAGMA user_version` for framework tables.
   - Verify every custom store with `@tk.check_idempotency_store_conformance(...)`.
5. **Non-blocking Native Runtime Observability (`0.3.0`)**:
   - Pass `observer=obs as &@rt.RuntimeObserver` into `HttpServerConfig::new` and `StdioServerConfig::new` to observe connections, HTTP status/latency, timeouts (`header`/`body`/`handler`/`write`), graceful/forced shutdown, and STDIO frame rejections/busy/cancel/backpressure.
   - Keep `RuntimeObserver::on_event` synchronous, O(1) memory, non-blocking, and panic-free.

## 4. Verified MoonBit 1.0-rc2 Traps

- Always use modern manifests (`moon.work`, `moon.mod`, `moon.pkg`); separate top-level declarations with `///|`.
- When a library `moon.pkg` sets `options(link: ...)`, explicitly add `pkgtype(kind: "library")`.
- Prefer `Map([])`, `StringBuilder()`, `.trim().to_owned()`, and `#derive(Debug, Eq)`. Avoid reserved keywords (`define`, `method`) as field/param names.
- Never use `try?` or `try ... catch { err => { cleanup; raise err } }` for async cleanup; use `defer` / `errdefer` with `nocancel` cleanup helpers and arrow lambdas `(a, b) => ...` for async callbacks.
- When publishing a module with external dependencies (`moon.mod` has an `import` block), run `moon publish` without `--frozen` so Moon's extracted-package self-check can sync `.mooncakes/`.

## 5. Mandatory Verification Gate

Assert `app.verify(strict=true) == []`, `router.verify(strict=true) == []` (or `harness.verify(strict=true) == []`), `@tk.check_three_transport_replay_parity(...)`, and `@tk.check_idempotency_store_conformance(...)` in tests, then run:

```sh
moon check --deny-warn --target native
moon check --deny-warn --target js <name>_api_spec
moon check --deny-warn --target wasm-gc <name>_api_spec
moon test --verbose --deny-warn --target native server
moon build --deny-warn --target native cmd/main
```

For persistent services, also run a crash-recovery check (`HTTP write -> SIGKILL -> MCP STDIO replay -> HTTP/Streamable HTTP replay`) and, on macOS with C FFI stores, verify under `DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib`.
