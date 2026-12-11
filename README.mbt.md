# webbit

An agent-first Web framework for MoonBit (`moonc v1.0.0-rc2`), organized as a dual-module `moon.work` workspace.

## Workspace Modules

- `packages/webbit` (`z23cc/webbit`): **Zero third-party dependencies** (`native`, `js`, `wasm-gc`).
  - Root facade (`@wb`): re-exports the canonical authoring API via `pub using`.
  - `schema/`: single-pass cached bidirectional macro-less `ObjectBuilder[S]` (`string`, `int`, `double`, `boolean`, `enum_str`, `nullable`, `array`, `map`, `empty_object`, `req_default`, RFC 6901 pointers, `secret=true` redaction).
  - `spec/`: read-only `pub` contracts (`Access`, `Effect`, `HttpBind`, `McpBind`, all 8 `Fault` categories with RFC 9457 JSON output, `IntoFault`, `OpSpec`).
  - `core/`: `Authenticator` / `AuthResult`, sealed `Principal`, stock `Policy` factories, atomic lease `IdempotencyStore` with SHA-256 canonical input fingerprints and `nocancel` `abort`, `TraceSink`, `App::verify`, and scope-filtered progressive discovery.
- `packages/webbit-native` (`z23cc/webbit_native`): native `moonbitlang/async` runtime adapters and concurrency/cancellation regression suites.

See `AGENTS.md` for canonical authoring patterns and the required 3-target verification loop.
