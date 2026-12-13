# webbit

Webbit is an agent-first web framework for MoonBit. Define a typed operation
once. HTTP clients and MCP agents run the same policy, handler, validation
and replay logic. Agents can discover how to retry a write before calling it.

## Start with one operation

- [Read a book](packages/webbit/README.mbt.md#author-one-operation) to learn how a schema, policy and handler fit together.
- [Deduct stock once](packages/webbit/README.mbt.md#try-a-keyed-write) to test a write across HTTP, MCP HTTP and MCP STDIO. The example checks that three calls produce one mutation.
- [Run the Issues application](#quickstart-examplesissues) for a native server, browser forms and an MCP server.

Try the stock example in a fresh workspace from this checkout (`moonc v1.0.0-rc2`).

```sh
moon check --target native
python3 scripts/verify_packages.py
demo=$(mktemp -d)
unzip -q _build/candidates/z23cc-webbit-0.1.0.zip -d "$demo/webbit"
unzip -q _build/stock-example.zip -d "$demo"
(cd "$demo" && moon test --target native stock/server)
echo "$demo/stock"
```

## Workspace Modules

- `packages/webbit` (`z23cc/webbit`): **Zero third-party dependencies** (`native`, `js`, `wasm-gc`).
  - Root facade (`@wb`): re-exports the canonical authoring API via `pub using` (never re-exports `browser/`).
  - `schema/`: single-pass cached bidirectional macro-less `ObjectBuilder[S]` (`string`, `int`, `double`, `boolean`, `enum_str`, `nullable`, `array`, `map`, `empty_object`, `req_default`, RFC 6901 pointers, `secret=true` redaction, and canonical `coerce_form_pairs` / `roundtrips_via_form`).
  - `spec/`: read-only `pub` contracts (`Access`, `Effect`, `HttpBind`, `McpBind`, `WebMcpBind`, canonical route segment parser/overlap classifier, `Fault` with symmetric `to_json`/`from_json`, `IntoFault`, `OpSpec`).
  - `core/`: `Authenticator` / `AuthResult`, read-only `Principal`, stock `Policy` factories, atomic lease `IdempotencyStore` with SHA-256 canonical input fingerprints and `nocancel` `complete`/`abort`, `TraceSink`, typed `App::call`, `App::verify` (including WebMCP static & form round-trip rules), and scope-filtered progressive discovery.
  - `http/`: Sans-IO lossless `HttpRequest`/`HttpResponse` (`html`, `redirect_see_other`), streaming `BodySink`, injection-safe `SseEvent`, authenticated `RawRoute` & explicit `RawRoute::form_post` (session-bound `_csrf` + `Origin` + `Sec-Fetch-Site` without relaxing JSON `X-CSRF-Token`), unified specificity `Router` with auto `HEAD`/`OPTIONS`, auth-before-merge 422, and built-in `/llms.txt` + OpenAPI 3.1.
  - `mcp/`: First-party Sans-IO MCP JSON-RPC 2.0 server with version negotiation (`2025-11-25` / `2025-06-18`), unconditional `Origin` allowlist gate, stateless Streamable HTTP (`202`/`405`/`415`/batch rejection), `mcp_index`-isolated progressive discovery meta-tools, and bounded STDIO framing + `InFlightRegistry` cancellation.
  - `html/`: Zero-dep multi-target XSS-safe `Html` builder (`text`, `el` with raw-text/active tag blocking & URL/`srcset` allowlist, `fragment`, `raw_trusted`, `Html::render`), declarative WebMCP `render_op_form` (runtime fail-closed `auto_submit`/`secret` gates, recursive `writeOnly` password no-echo, RFC 6901 `Fault.field_errors` + `Fault.pointer` inline alignment, disjoint role-prefixed HTML IDs), `render_document`, `page_route`, and `form_action_route`.
  - `browser/`: Zero-dep W3C WebMCP (`document.modelContext.registerTool(tool, { signal })`) & progressive-enhancement bridge — pure multi-target `ModelContextHost`, `FetchHost`, `WebMcpRegistry` (`register_server_tool`, `register_client_tool`, `dispose_all`, W3C `consequentialHint`), `build_op_http_request`, and `decide_form_submit`, plus a thin `js`-only `extern "js"` skin (`BrowserModelContextHost`, same-origin `mode: "same-origin"` `BrowserFetchHost`, `attach_declarative_form`, exported on `--target js` only).
  - `testkit/`: Zero-port, zero-dependency testing harness (`VirtualClock`, `TestHarness[Env]`, strongly typed `call`/`http_call`/`mcp_http_call`/`mcp_stdio_call`/`page_get`/`form_post`, HTML-parser `check_webmcp_form_contract`, SSE `drain_body`, and three-transport replay/security/privacy conformance checks).
- `packages/webbit-native` (`z23cc/webbit_native`): native `moonbitlang/async` runtime (`supported_targets = "+native"`) and multi-target `examples/issues/` (`issues_api_spec/` multi-target, `server/` + `cmd/main/` `+native`, `cmd/web/` `+js`).
  - `runtime/`: native HTTP/1.1 TCP adapter (`NativeHttpServer::bind`, `NativeHttpServer::bind_with`, `serve_http`) and bounded concurrent STDIO MCP runner (`serve_stdio` / `serve_stdio_io`).
  - `examples/issues/`: end-to-end 7-op issue tracker + SSE export + SSR/WebMCP workbench (`issues_api_spec/`, `server/`, dual-mode native CLI `cmd/main/`, and shared-contract `+js` browser bundle `cmd/web/`).

## Quickstart (`examples/issues`)

```sh
# 1. Build the shared-contract JS WebMCP bundle + native server
moon build --target js
moon build --target native

# 2. Run HTTP/1.1 + SSR Workbench (GET /) + Streamable HTTP MCP (/mcp) + SSE + /assets/web.js
moon run --target native packages/webbit-native/examples/issues/cmd/main -- \
  --http --addr 127.0.0.1:8080 \
  --web-asset _build/js/debug/build/z23cc/webbit_native/examples/issues/cmd/web/web.js

# 3. Or run MCP over STDIO (stdout carries strictly JSON-RPC 2.0 frames; diagnostics go to stderr)
moon run --target native packages/webbit-native/examples/issues/cmd/main -- \
  --stdio --subject local-agent --scopes issues:read,issues:write

# 4. Run full real-subprocess verification (--stdio + --http + SSR workbench + /assets/web.js)
python3 scripts/verify_subprocess.py

# 5. Exercise compiled JS with a simulated WebMCP host and out-of-order responses
node scripts/verify_workbench.mjs _build/js/debug/build/z23cc/webbit_native/examples/issues/cmd/web/web.js
```

## Verify candidate packages locally

The package check above validates both modules' licenses, readmes, manifests
and dependency versions. It extracts the stock files directly from the packaged
guide, runs their test, and saves them as `_build/stock-example.zip`.
The [catalog consumer](scripts/fixtures/consumer) exercises real loopback HTTP,
testkit STDIO and a JS build. Verified module archives go to `_build/candidates/`.
Nothing is published. Registry installation remains a separate check.

See the [authoring guide](packages/webbit/README.mbt.md) and
[native setup](packages/webbit-native/README.mbt.md) in the module readmes.

## Local Chrome WebMCP Manual Smoke Checklist

1. Launch Chrome with experimental WebMCP enabled (`chrome://flags/#enable-webmcp-testing`), or any UA exposing `document.modelContext`.
2. Start the server with `--http --addr 127.0.0.1:8080 --web-asset _build/js/debug/build/z23cc/webbit_native/examples/issues/cmd/web/web.js` (by default `--addr 127.0.0.1:8080` derives trusted loopback origins `http://127.0.0.1:8080` and `http://localhost:8080`; pass `--allowed-origin` to override).
3. Open `http://127.0.0.1:8080/` and verify:
   - Anonymous visitors see only the public sign-in shell (zero private issues exposed).
   - Click **Sign in as Demo Editor (human-carol)** (`POST /ui/demo-login`, sets `HttpOnly; SameSite=Lax` cookie `sid=editor-cookie` and redirects `303` to `/`).
   - The initial page exposes `issues_list` with `toolautosubmit`. Filter by `closed`. Even a single result requires explicit selection. Click **Select ISS-2**. Exactly one `issues_rename` form appears with the selected ID, current title and revision. No raw cookie value appears in HTML.
   - `issues_create` renders `audit_token` as `type="password"` (never exposed to WebMCP, never echoed on `422` validation failure).
   - With JS disabled, submitting `Create Issue` returns `422 text/html` inline errors on short titles and `303 See Other` PRG on valid titles; invalid filter query `/?status=closed&limit=0` returns `422 text/html`.
   - Rename ISS-2, refresh and check that both the filter and selection persist. The revision should advance once. Clearing the filter removes the selection.
   - With a WebMCP client, run `issues_list` with `status=closed`. Inspect `issues_ui_summary` for `visible_ids`, `selected_id` and `selected_revision`. Run `issues_select` with `{"id":"ISS-2"}`, then submit `issues_rename` with a new title. Verify the summary and the visible row agree. A new search retires the old form immediately.

See `AGENTS.md` for canonical authoring patterns and the required 3-target verification loop.
