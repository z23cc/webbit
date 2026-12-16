# Webbit — Coding Agent Guide

`webbit` is an agent-first Web framework written in MoonBit (`moonc v1.0.0-rc2`).
This guide records **verified** toolchain rules, workspace boundaries, and the single canonical authoring recipe so coding agents produce compiling, drift-free code on the first pass.

## Multi-Module Workspace Layout (`moon.work`)

- **`packages/webbit` (`z23cc/webbit`)**: **Physically zero third-party dependencies** (`moon.mod` has no `import` block) and **zero `extern "js"`**. Contains:
  - Root author facade (`facade.mbt`): re-exports common primitives via `pub using` so app slices import only `"z23cc/webbit" @wb`.
  - Tier 0 (`schema/`, `spec/`): pure data, schemas (`record`/`object` with `Record`/`FirstField`/`Field`/`Rest` params), `Access`, `Effect`, `WriteOutcome`, `Fault`, `IntoFault`, `OpSpec` (with `reconcile_ops`).
  - Tier 1 (`core/`, `http/`, `mcp/`, `html/`, `testkit/`): pure Sans-IO execution kernel (`App::call`, `App::verify`), `Authenticator`, atomic `IdempotencyStore` (with `nocancel` `complete`/`abort`/`abandon`), `TraceSink` (`TraceEvent.tenant`), Sans-IO HTTP router/merge/form-post CSRF/SSE/discovery (`/llms.txt`, `/openapi.json`), first-party dual-transport MCP (`Streamable HTTP` + `STDIO`), XSS-safe `webbit/html` (`render_op_form`, `page_route`, `form_action_route`), and zero-port typed `TestHarness` (accepting optional custom `idempotency?` store) + conformance suite (`z23cc/webbit/testkit`).
- **`packages/webbit-native` (`z23cc/webbit_native`)**: depends on `z23cc/webbit` and `moonbitlang/async@0.22.11`. Contains native HTTP/1.1 & STDIO runtime adapters (`runtime/`), signal-aware `NativeHttpServer::serve_graceful(on_shutdown?=...)`, transport `RuntimeObserver` hooks, and native concurrency/wire integration suites. Native-only packages must declare `supported_targets = "+native"`.
- **`packages/webbit-browser` (`z23cc/webbit_browser`)**: independent experimental `0.x` W3C WebMCP & progressive-enhancement browser bridge (`preferred_target = "js"`), depending only on `z23cc/webbit`. Contains the portable multi-target core plus `js`-only `dom_js.mbt`.
- **`examples/issues` (`z23cc/issues_example`)**: standalone top-level example module (`issues_api_spec`, `taskdesk_api_spec`, `workbench_ui`, `server`, `cmd/main`, `cmd/web`, `cmd/contract_ir`) consuming all three modules; excluded from published archives. Browser-only executables declare `supported_targets = "+js"`. `taskdesk_api_spec` mirrors an external five-operation task surface as the `Contract IR` conformance fixture (closed enum, bounded int, `writeOnly` audit note, `revision_pointer`, `reconcile_ops`), and `cmd/contract_ir <issues|taskdesk>` prints that surface's IR on stdout.
- **`tools/webbit-tsgen`**: zero-npm-dependency Bun generator turning a `Contract IR` document into one strict TypeScript module (`cli.ts`, `generate.ts`, `ir.ts`, `verify.ts`). Lives outside `packages/webbit/` so the core keeps its purity guarantee; `bun run tools/webbit-tsgen/verify.ts` drives both surfaces live and asserts positive and negative `bun check` outcomes.
- **`skills/webbit/SKILL.md`**: standalone external Coding Agent skill (verified through 3 rounds of isolated clean-room blind tests; synced with [`z23cc/webbit-starter`](https://github.com/z23cc/webbit-starter)).

## Canonical Authoring Recipe (1 Op Slice)

For a complete write, start from [the tested stock example](packages/webbit/README.mbt.md#try-a-keyed-write).
`scripts/verify_packages.py` extracts its exact files from the packaged README and
runs them in a separate workspace. Edit that guide to change the example.

1. Put pure multi-target DTOs, `suberror` + exhaustive `IntoFault`, `@wb.record(...)` schemas, and `@wb.OpSpec::new(...)` in a spec package (name it `*_api_spec`, not `contract`, to avoid default blackbox alias collisions) importing only `"z23cc/webbit" @wb`.
2. Derive `#derive(Debug, Eq)` on input/output/error structs (`bind` requires `I : Eq, O : Eq` for sample round-trip verification).
3. Use object-shaped root schemas for all HTTP/MCP-bound inputs (`@wb.empty_object()` for parameterless ops); every `{param}` in `HttpBind::new(verb, path)` must be a scalar top-level field of `input`.
4. Use stock policies (`@wb.Policy::public_unit()`, `@wb.Policy::require_scopes([...])`) or `@wb.Policy::authenticated(scopes~, grant=...)`. Never branch on client-supplied origin inside handlers.
5. Keep handlers narrow: `async (C, I) -> O raise E`. Register with `@wb.bind(spec, policy, handler)`.
6. Always assert `app.verify(strict=true) == []` (or `router.verify(strict=true) == []` for HTTP apps, which also checks `RawRoute` collisions and `/llms.txt` budget) in tests.

For a deduction that must be protected against duplicate submissions, use
`effect=Mutating, idempotent=false, replay=Required` and declare `reconcile_ops=["..."]`
for read/lookup recovery hints on `idempotency.outcome_unknown` and `settle_failed`.
The `idempotent` hint describes repeated execution without a key. Replay defaults to
`Optional`, so unkeyed writes execute independently. Required replay needs
an authenticated policy, a host `IdempotencyStore` and an HTTP authenticator
when served over HTTP. Use `bind(..., authorize=...)` for per-record ACLs that must
also block cached replays. Check the actual Router or MCP server in addition
to `TestHarness` (which defaults to an in-memory store unless `idempotency?=...` is supplied).

## Verified MoonBit 1.0-rc2 Rules & Traps

- **Package manifests**: Always use `moon.work`, `moon.mod`, and `moon.pkg` (never legacy `.json` manifests). Separate top-level blocks with `///|`. When a library `moon.pkg` sets `options(link: ...)`, explicitly declare `pkgtype(kind: "library")`.
- **Async tests**: Declare `moonbitlang/async` in the consumer module and import it in the test package. Put test-only imports in `for "wbtest"` for `*_wbtest.mbt` or `for "test"` for `*_test.mbt`. For a successful response with a body, assert `Ok(status, value)` for HTTP and `ToolOk(value)` for MCP. Inspect failures with `fault_view()`.
- **Modern constructors, stdlib & strict `--deny-warn` traps**:
  - Use `Map([])` (not `Map::new()` or ambiguous `{}`), `StringBuilder()` (not `StringBuilder::new()`), `Ref(x)` (not deprecated `Ref::new(x)`), `!expr` (not deprecated `not(expr)`), `x is None` (not deprecated `Option::is_empty()`), and `.trim().to_owned()` (not deprecated `StringView.to_string()`).
  - Trait implementations on `pub` types require `pub impl ... with fn ...` (omit `async` after `with fn`), otherwise `--deny-warn` rejects them as `unused_value`.
  - Use `#derive(Debug, Eq)` (not trailing `derive(...)`). No `pub typealias` syntax on rc2.
  - Avoid reserved keywords as parameter/field names (`define`, `method` are reserved; use `spec`, `verb`).
  - When publishing a module with external dependencies (`webbit-native`, `webbit-browser`), run `moon publish` without `--frozen` so Moon's extracted-package self-check can sync `.mooncakes/`.
- **API evolution hygiene**: Keep evolving structs (`HttpBind`, `McpBind`, `Fault`, `Principal`, `OpMeta`, `AuthInput`) `pub` (read-only) with labelled constructors rather than `pub(all)` struct literals.
- **Error bounds & type erasure**:
  - Struct type parameters cannot carry `: Error` bounds (`struct Op[.., E : Error]` fails to parse). Erase via bounded generic `bind`.
  - Never return `Result[O, Err] raise` (`result_error_return` lint). Do not use `try?` (rejected on rc2).
- **Async lambda inference & cancellation cleanup (critical)**:
  - Anonymous `async fn(a, b) { ... }` without explicit `raise E` defaults to broad `Error` (`[4118]`). Prefer arrow lambdas `(a, b) => ...` for inline `grant` / `run` / `@async.with_timeout_opt` callbacks.
  - Never use `try ... catch { err => { cleanup; raise err } }` for async cleanup (`[0092] fragile_catch_all`). Use `defer` / `errdefer`.
  - Any `async` cleanup or post-commit settlement called inside `defer` / `errdefer` or protected from cancellation must be marked `nocancel` (`[0098] cancellable_defer`), as in `IdempotencyStore::abort` and `IdempotencyStore::complete`.
- **Bidirectional schemas (single-pass cached, no macros)**:
  - Use `@wb.record(id => qty => Take::{ id, qty, }, b => b.req("id", @wb.string(), v => v.id).req("qty", @wb.int(min=1), v => v.qty))`. Match the constructor order. Give same-typed fields distinct values in samples so strict verification can detect swaps.
  - For named field handles, use `@wb.object(b => { let f = b.req("k", ..., s => s.f); ...; r => { f: r.get(f), ... } })`. `ObjectBuilder` decodes each field once per call (no $O(2^d)$ re-decoding) and keeps JSON Schema, RFC 6901 pointers, encoding, and `secret=true` redaction in one source of truth.
  - Use `b.req_default(...)` for defaulted fields, `@wb.enum_str(...)` for closed string enums, `@wb.nullable(...)` for explicit JSON `null` (`b.opt` rejects explicit `null` unless wrapped in `nullable(...)`), and `String` IDs when 64-bit precision matters.

## Required Verification Loop

Run from the workspace root before every commit:

```sh
diff -u README.md README.mbt.md
python3 scripts/check_purity.py
moon check --deny-warn --target native
moon check --deny-warn --target js
moon check --deny-warn --target wasm-gc
moon test --target native
moon test --target js
moon test --target wasm-gc
moon build --target native
moon build --target js
python3 scripts/verify_subprocess.py
node scripts/verify_workbench.mjs _build/js/debug/build/z23cc/issues_example/cmd/web/web.js
moon info && moon fmt
python3 scripts/verify_packages.py
python3 -B scripts/verify_listener.py
sh examples/ledger/check.sh
bun run tools/webbit-tsgen/verify.ts
```

Notes on CI gates:
- Tier 0/1 zero-dependency purity, zero `extern "js"` inside `packages/webbit/`, clean `packages/webbit-native/` (no `examples/` or `webbit_browser`), and isolated `packages/webbit-browser/` are enforced by `python3 scripts/check_purity.py`.
- On `wasm-gc`, `async test` blocks are reported as `unsupported` and exit `0`; treat `wasm-gc` as gating `moon check --deny-warn` plus all synchronous tests, and run async concurrency/cancellation tests on `native` (and `js` where supported).
- Inspect `pkg.generated.mbti` diffs after refactors to confirm intentional public API changes. The package check compares all supported targets of `z23cc/webbit` and `z23cc/webbit_native` against their `pkg.generated.mbti` files and the series checksum baseline. For `z23cc/webbit_browser` (`preferred_target = "js"`), `js` is compared to `packages/webbit-browser/pkg.generated.mbti`, while `native`/`wasm-gc` are compared to `scripts/fixtures/api/browser.portable.mbti`.
- The package check also compares packaged core/native public declarations to the [API baseline](scripts/fixtures/api/README.md). Review changes before updating checksums. Breaking changes require a new minor version and migration guidance.
- Keep `z23cc/webbit` and `z23cc/webbit_native` versions in sync (`z23cc/webbit_browser` versions independently on `0.x`). Run `sh examples/ledger/check.sh` after building the archives to check existing SQLite receipts against the candidate.
- Keep `scripts/fixtures/consumer` outside the root `moon.work`. The package check runs this consumer against extracted ZIPs, including the spec and handler shown in the core module README. It verifies local candidates only and never publishes.
