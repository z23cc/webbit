# z23cc/webbit

Agent-first Web framework core for MoonBit (`moonc v1.0.0-rc2`) with **zero third-party dependencies** across `native`, `js`, and `wasm-gc`.

## Packages

- **`z23cc/webbit`** (root author facade, `@wb`): re-exports the canonical authoring API (`schema`, `spec`, `core`, `http`, `mcp`, `html`) via `pub using`. Never re-exports `browser/`.
- **`z23cc/webbit/schema`**: single-pass cached bidirectional `ObjectBuilder[S]` (`string`, `int`, `double`, `boolean`, `enum_str`, `nullable`, `array`, `map`, `empty_object`, `req_default`, RFC 6901 pointers, `secret=true` redaction, and form coercion/round-trip verification).
- **`z23cc/webbit/spec`**: read-only `pub` contracts (`Access`, `Effect`, `HttpBind`, `McpBind`, `WebMcpBind`, canonical route segment overlap classifier, `Fault` with symmetric `to_json`/`from_json`, `IntoFault`, `OpSpec`).
- **`z23cc/webbit/core`**: `Authenticator`, read-only `Principal`, stock `Policy` factories, atomic lease `IdempotencyStore` with SHA-256 input digests and `nocancel` `complete`/`abort`, `TraceSink`, typed `App::call`, `App::verify`, and scope-filtered discovery.
- **`z23cc/webbit/http`**: Sans-IO lossless `HttpRequest`/`HttpResponse`, streaming `BodySink`, injection-safe `SseEvent`, authenticated `RawRoute` & `RawRoute::form_post`, specificity `Router` with auto `HEAD`/`OPTIONS`, and `/llms.txt` + OpenAPI 3.1 projection.
- **`z23cc/webbit/mcp`**: first-party Sans-IO MCP JSON-RPC 2.0 server (`2025-11-25` / `2025-06-18`), unconditional `Origin` allowlist gate, Streamable HTTP, progressive discovery meta-tools, and bounded STDIO framing + `InFlightRegistry` cancellation.
- **`z23cc/webbit/html`**: XSS-safe `Html` builder (`text`, `el`, `fragment`, `raw_trusted`, `Html::render`), declarative WebMCP `render_op_form`, `render_document`, `page_route`, and `form_action_route`.
- **`z23cc/webbit/browser`**: W3C WebMCP (`document.modelContext.registerTool`) & progressive-enhancement bridge.
  - Multi-target core (`native` / `js` / `wasm-gc`): `ModelContextHost`, `FetchHost`, `ToolDescriptor`, `ToolHandle`, `WebMcpRegistry` (`register_server_tool`, `register_client_tool`, `dispose_all`), `build_op_http_request`, `decide_form_submit`, `parse_fault_json`.
  - JS-only DOM skin (`--target js`, `dom_js.mbt`, not present in native `.mbti`):
    - `BrowserModelContextHost::new()` — wraps `document.modelContext` / `navigator.modelContext` with per-tool `AbortController`.
    - `BrowserFetchHost::new()` — strict same-origin (`mode: "same-origin"`, `credentials: "same-origin"`) JSON fetch adapter.
    - `attach_declarative_form(selector, spec, registry, fetch_host, ...)` — binds rendered `<form toolname="...">` elements for progressive enhancement and WebMCP `SubmitEvent::respondWith`.
- **`z23cc/webbit/testkit`**: zero-port typed `TestHarness[Env]`, `VirtualClock`, HTML WebMCP contract checker, SSE `drain_body`, and three-transport replay/fault/security/privacy conformance checks.

## License

Apache-2.0. See `LICENSE` in the repository root.
