# webbit

An agent-first Web framework for MoonBit (`moonc v1.0.0-rc2`), organized as a dual-module `moon.work` workspace.

## Workspace Modules

- `packages/webbit` (`z23cc/webbit`): **Zero third-party dependencies** (`native`, `js`, `wasm-gc`).
  - Root facade (`@wb`): re-exports the canonical authoring API via `pub using`.
  - `schema/`: single-pass cached bidirectional macro-less `ObjectBuilder[S]` (`string`, `int`, `double`, `boolean`, `enum_str`, `nullable`, `array`, `map`, `empty_object`, `req_default`, RFC 6901 pointers, `secret=true` redaction).
  - `spec/`: read-only `pub` contracts (`Access`, `Effect`, `HttpBind`, `McpBind`, canonical route segment parser/overlap classifier, `Fault` with RFC 9457 JSON output, `IntoFault`, `OpSpec`).
  - `core/`: `Authenticator` / `AuthResult`, read-only `Principal`, stock `Policy` factories, atomic lease `IdempotencyStore` with SHA-256 canonical input fingerprints and `nocancel` `complete`/`abort`, `TraceSink`, `App::verify`, and scope-filtered progressive discovery.
  - `http/`: Sans-IO lossless `HttpRequest`/`HttpResponse`, streaming `BodySink`, injection-safe `SseEvent`, authenticated `RawRoute`, unified specificity `Router` with auto `HEAD`/`OPTIONS`, auth-before-merge 422, Cookie CSRF, and built-in `/llms.txt` + OpenAPI 3.1.
  - `mcp/`: First-party Sans-IO MCP JSON-RPC 2.0 server with version negotiation (`2025-11-25` / `2025-06-18`), unconditional `Origin` allowlist gate, stateless Streamable HTTP (`202`/`405`/`415`/batch rejection), `mcp_index`-isolated progressive discovery meta-tools, and bounded STDIO framing + `InFlightRegistry` cancellation.
  - `testkit/`: Zero-port, zero-dependency testing harness (`VirtualClock`, `TestHarness[Env]`, strongly typed `call`/`http_call`/`mcp_http_call`/`mcp_stdio_call`, SSE `drain_body`, and three-transport replay/security/privacy conformance checks).
- `packages/webbit-native` (`z23cc/webbit_native`): native `moonbitlang/async` runtime and examples (`supported_targets = "+native"`).
  - `runtime/`: native HTTP/1.1 TCP adapter (`NativeHttpServer` / `serve_http` with bounded body cap, RFC 9457 413/501, mutex-serialized SSE `BodySink` + `run_sse_with_heartbeat`) and bounded concurrent STDIO MCP runner (`serve_stdio` / `serve_stdio_io` with `StdioFrameBuffer`, `InFlightRegistry` cancellation/backpressure, mutex-serialized stdout, stderr-only diagnostics, and clean EOF draining).
  - `examples/issues/`: end-to-end 7-op issue tracker + SSE export example (`issues_api_spec/`, reusable `server/`, and runnable dual-mode CLI `cmd/main/`) verified with zero-port `testkit`, live loopback TCP, OS-pipe STDIO, and real subprocess tests.

## Quickstart (`examples/issues`)

```sh
# HTTP/1.1 + Streamable HTTP MCP (/mcp) + /llms.txt + /openapi.json + SSE
moon run --target native packages/webbit-native/examples/issues/cmd/main -- --http --addr 127.0.0.1:8080

# MCP over STDIO (stdout carries strictly JSON-RPC 2.0 frames; diagnostics go to stderr)
moon run --target native packages/webbit-native/examples/issues/cmd/main -- --stdio --subject local-agent --scopes issues:read,issues:write
```

See `AGENTS.md` for canonical authoring patterns and the required 3-target verification loop.
