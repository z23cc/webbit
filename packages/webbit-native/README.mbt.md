# z23cc/webbit_native

Native `moonbitlang/async` HTTP/1.1 & STDIO MCP runtime adapters for `z23cc/webbit`.

## Runtime package

- **`z23cc/webbit_native/runtime`** (`supported_targets = "+native"`):
  - `NativeHttpServer::bind` / `NativeHttpServer::bind_with` / `serve` / `serve_graceful` / `serve_http`: direct HTTP/1.1 TCP server over `@socket.TcpServer` with mandatory fail-closed `Router::verify(strict=true)` at startup, lossless multi-value headers, `Expect: 100-continue`, bounded header/body timeouts, SSE heartbeats (`run_sse_with_heartbeat`), signal-aware graceful shutdown (`serve_graceful(on_shutdown?=...)`), and optional transport-level `RuntimeObserver` hooks.
  - `serve_stdio` / `serve_stdio_io`: bounded concurrent STDIO MCP runner with serialized stdout framing, non-blocking stderr diagnostics, `notifications/cancelled` handling on the reader loop, and optional `RuntimeObserver` hooks.
  - `RuntimeEvent`, `RuntimeObserver`, `MemoryRuntimeObserver`: synchronous, non-blocking transport observability hooks covering connections, HTTP request completion/latency/timeouts, graceful shutdown, and STDIO frame rejection/busy/cancellation/backpressure.

## Issues example in the repository

The [Issues source](https://github.com/z23cc/webbit/tree/main/examples/issues)
lives as a standalone top-level module (`z23cc/issues_example`) in the repository
only. Use a checkout to run the example. The native module archive contains only
the runtime and its tests.

- `issues_api_spec/`: multi-target shared contracts (7 operations, schemas, errors, WebMCP bindings).
- `workbench_ui/`: shared issue list, explicit selection and rename rendering for native and JS.
- `server/` (`+native`): REST + Streamable HTTP MCP + SSE export stream + SSR/WebMCP workbench (`GET /`, `POST /ui/demo-login`, `POST /ui/issues/*`, optional `GET /assets/web.js`).
- `cmd/main/` (`+native` executable): dual-mode `--http` / `--stdio` server CLI with post-bind canonical loopback/IPv6 origin derivation.
- `cmd/web/` (`+js` executable): shared-contract browser WebMCP & progressive-enhancement bundle.

## Selecting and renaming an issue

Use `/?status=closed&selected=ISS-2` to open a specific result. Selection
requires an ID on the authorized page. The same rule applies to the tab-local
`issues_select` tool. A new `issues_list` query clears that selection.
The browser tool `issues_ui_summary` reports visible IDs and the selected
ID and revision. Human form submissions still work with JavaScript disabled.

A rendered rename action includes the original revision and filters. The
native POST and the browser PATCH share a replay key such as
`issues-rename-ISS-2-r1` under the same principal. Within the in-memory
replay window, retrying the original action with the same input returns
the saved result. Changed input under that key conflicts. Refreshing after
success shows the new revision and prepares the next edit.

For a new write, the shared handler checks `expected_revision` immediately
before changing the title. The form supplies the revision it displayed.
If another writer has advanced it, the request fails with
`409 revision_conflict`. Review the current title before resubmitting the
draft. A direct HTTP or MCP caller may omit the field for an unconditional
rename. A retained receipt takes precedence over the current revision
on an exact retry. Restarting this demo clears both issues and receipts.

## Startup checks

HTTP verifies the Router at bind and again before accepting connections.
If the second check fails, the listener closes. STDIO checks the target
App's common contracts, MCP tools and server configuration before reading
the first frame. Unused HTTP routes and form bindings are outside that check.
Finish registration before serving and keep it fixed while running.

## HTTP time limits and shutdown

`HttpServerConfig::new` accepts three additional budgets in milliseconds.
Each defaults to 30,000. Nonpositive values use 1,000.
The runtime records each deadline when the operation starts. Synchronous
work before its first suspension counts toward the budget.

- `handler_timeout_ms` covers router dispatch after reading a complete request,
  including authentication, handler execution and replay settlement. On expiry
  the server cancels dispatch, attempts one non-retryable HTTP 504
  `http.handler_timeout` response and closes the connection. This is a
  transport timeout even for a mounted MCP request.
- `write_timeout_ms` applies to each socket write, including headers,
  `100 Continue`, fixed bodies and stream frames. A fixed body is one
  write. Partial progress does not restart its timer. For a large response
  to a slow reader, stream smaller frames or allow more time. A failed
  write ends the response without a second status line. SSE producers can
  wait between events. Acquire resources inside the producer, since a
  header write can fail before it starts. Propagate sink failures and
  release resources in `defer`.
- `shutdown_grace_ms` lets admitted handlers and streams finish after
  the first call to `server.close()`. The listener and incomplete reads stop
  immediately, including pipelined request prefixes. Repeated calls do not
  extend the grace period. On expiry the server cancels remaining connection
  tasks. For CLI servers that should drain cleanly on `SIGINT`/`SIGTERM` (the
  default global cancellation signals in `moonbitlang/async`) and flush metrics
  or shutdown logs before exit, call `listener.serve_graceful(on_shutdown=...)`
  instead of `listener.serve()`.

These deadlines use cooperative cancellation. CPU-bound work must yield.
Protected cleanup and store settlement can delay a 504 or the return of
`serve()` beyond a deadline. Bound I/O inside custom stores independently.

When either the handler or shutdown deadline interrupts a keyed HTTP or
mounted MCP operation, the framework retains the claim. A matching request
can replay a saved outcome. If the write has no confirmed result or live
owner, expect `idempotency.outcome_unknown` and reconcile the original key
with business state. A timed-out response alone cannot prove rollback.
With the in-memory store, retain the concrete store handle so trusted
application code can inspect `uncertain_claims()` and confirm a receipt
or a proven rollback as described in the core README.
Raw routes, unkeyed writes and application-managed transactions require
their own recovery rules.

## Running a STDIO host

Read stdout and stderr concurrently while sending requests. After closing
stdin, continue reading through EOF before waiting for the child to exit.
Use a shutdown deadline in the parent. A full OS pipe can otherwise block
the final flush.

Cancellation received before the worker starts skips the operation. Once a
handler starts, cancellation is cooperative. For a required keyed write,
an interrupted handler clears `lease.active`, invokes
`IdempotencyStore::abandon(lease)` so local database connections or write locks
can be reclaimed, and leaves the claim for reconciliation by default. An
optional keyed write normally releases its claim via `abort` on client
cancellation. A missing reply alone cannot confirm rollback.

When all worker slots are occupied, new requests get a busy response
(`-32001`). If the bounded reply queue fills during a burst, the reader
allows up to 100 ms for a slot to open for an inline reply. A stalled
queue then fails the session with `StdioOutputBackpressure`.

## Runtime observability

Pass `observer=obs as &@rt.RuntimeObserver` to `HttpServerConfig::new` or
`StdioServerConfig::new` to receive synchronous, non-blocking `RuntimeEvent`
callbacks without changing `z23cc/webbit` core:

- **HTTP**: `HttpConnectionOpened(active_connections~)`,
  `HttpConnectionClosed(active_connections~)`,
  `HttpRequestCompleted(verb~, path~, status~, duration_ms~)`,
  `HttpRequestTimedOut(stage~)` (`"header"`, `"body"`, `"handler"`, `"write"`),
  `HttpShutdownStarted(grace_ms~)`, `HttpShutdownCompleted(forced~)`.
- **STDIO**: `StdioFrameRejected(reason~)`, `StdioRequestBusy(limit~)`,
  `StdioRequestCancelled`, `StdioBackpressure(queue_cap~)`.

Use `MemoryRuntimeObserver::new()` in tests and diagnostics, or implement
`pub(open) trait RuntimeObserver` to bridge into counters, histograms, or
structured logs. Keep `on_event` synchronous, O(1) memory, non-blocking, and
panic-free. To flush metrics or shutdown logs on `SIGINT`/`SIGTERM`, pair your
observer with `listener.serve_graceful(on_shutdown=...)` (`on_shutdown` is
`async () -> Unit nocancel`: use sync `eprintln(...)` or wrap cancellable async
I/O inside `@async.protect_from_cancel`). For a complete production starter
combining SQLite atomic receipts, `RuntimeObserver`, and `serve_graceful`, see
[`z23cc/webbit-starter`](https://github.com/z23cc/webbit-starter).

## Install from Mooncakes or consume local candidate archives

Install the published modules from Mooncakes with `moon add z23cc/webbit@0.4.0`
and `moon add z23cc/webbit_native@0.4.0` in your application module. Keep
the versions in sync. Note for maintainers: when publishing a module with
external dependencies (such as `z23cc/webbit_native`), run `moon publish`
without `--frozen` because Moon's extracted package check syncs `.mooncakes/`.
The local candidate workflow below works offline with cached dependencies.

Extract both module ZIPs as siblings of your application. Create a parent
`moon.work` with `members = ["./webbit", "./webbit-native", "./my-app"]`.
Use the module names from the manifests, including the underscore in
`webbit_native`. For an app with native asynchronous tests, add this block to
`my-app/moon.mod`.

```text
import {
  "z23cc/webbit@0.4.0",
  "z23cc/webbit_native@0.4.0",
  "moonbitlang/async@0.22.11",
}
```

The core module's **Author one operation** guide covers the shared spec.
Start with **Try a keyed write** in the same guide for a runnable test of
one deduction over HTTP, MCP HTTP and STDIO, before binding a socket.
Import `"z23cc/webbit_native/runtime"` in the host package and set
`supported_targets = "+native"`. Import `"moonbitlang/async"` in the package
running `async test` as well. Use `for "test"` for `*_test.mbt` imports
and `for "wbtest"` for `*_wbtest.mbt` imports.
The JS executable uses `supported_targets = "+js"` and imports the separate
`"z23cc/webbit_browser"` module.

Run `moon check --deny-warn --target native` from the workspace root to resolve
the declared dependencies. Run the native tests against an actual package
directory such as `moon test --target native my-app/native`. A successful
workspace build only verifies local resolution.

## Serve the keyed stock example

Start with the core module's **Try a keyed write** files and both local
candidate archives. From an empty directory, unpack the core archive into
`webbit/`, the native archive into `webbit-native/`, and `stock-example.zip`
into the current directory. The stock ZIP is generated alongside the module
archives by `python3 scripts/verify_packages.py` in a Webbit checkout.
Keep `stock/stock_api_spec/` and `stock/server/` from that example.

Replace the workspace and application manifests, then add a native executable.

`moon.work`

```text
members = ["./webbit", "./webbit-native", "./stock"]
```

`stock/moon.mod`

```text
name = "demo/stock"

version = "0.1.0"

import {
  "z23cc/webbit@0.4.0",
  "z23cc/webbit_native@0.4.0",
  "moonbitlang/async@0.22.11",
}
```

`stock/cmd/moon.pkg`

```text
import {
  "demo/stock/server" @stock,
  "moonbitlang/async" @async,
  "moonbitlang/async/stdio",
  "moonbitlang/core/encoding/utf8",
  "moonbitlang/core/env",
  "z23cc/webbit" @wb,
  "z23cc/webbit_native/runtime" @rt,
}

supported_targets = "+native"

pkgtype(kind: "executable")
```

`stock/cmd/main.mbt`

```moonbit nocheck
///|
struct DemoAuth {
  identity : @wb.Identity
}

///|
impl @wb.Authenticator for DemoAuth with fn authenticate(self, input) {
  match input.headers_all("authorization") {
    [] => Anonymous
    ["Bearer stock-demo"] => Authenticated(self.identity, via=Bearer)
    _ => Invalid(@wb.PolicyError::Unauthenticated("invalid demo bearer token"))
  }
}

///|
async fn main {
  let identity = @wb.Identity::new(subject="buyer", scopes=["stock:write"])
  let stock = @stock.Stock::new()
  let app = @stock.stock_app()
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let deps = @wb.RuntimeDeps::new(idempotency=store as &@wb.IdempotencyStore)
  let mcp = @wb.McpServer::new(app, config=@wb.McpConfig::new(deps~))
  if @env.args().get(1) is Some("--stdio") {
    @rt.serve_stdio(@wb.StdioSession::new(mcp, identity~), stock)
  } else {
    let router = @wb.Router::new(
      app,
      authenticator=({ identity, } : DemoAuth) as &@wb.Authenticator,
      config=@wb.RouterConfig::new(deps~, mcp_mount=mcp.http_mount()),
    )
    let listener = @rt.NativeHttpServer::bind(router, stock, addr="127.0.0.1:0")
    defer listener.close()
    @stdio.stderr.write(
      @utf8.encode("Listening on http://127.0.0.1:\{listener.port()}\n"),
    )
    listener.serve()
  }
}
```

This loopback demo maps a fixed bearer token to a scoped identity. Use your
application's credential verification for a deployed listener. The STDIO
identity is assigned by the host when it starts the session. REST and MCP
HTTP use the same App, business state, identity and replay store. In a host
that runs STDIO in the same process, pass the same state and runtime
dependencies to it too. The two commands below start separate processes,
each with its own five bolts and empty replay store. Sharing replay across
processes requires shared business state and a shared replay store. An
in-memory store also loses its history on restart.

From the directory containing `moon.work`, start the HTTP listener.

```sh
moon check --deny-warn --target native
moon run --target native stock/cmd
```

In another terminal, set `base` to the URL printed by the listener. On a
fresh listener, both requests report `{"remaining":3}`. The MCP call
returns it under `result.structuredContent`, using the receipt from the
REST request.

```sh
base=http://127.0.0.1:PORT
curl --fail-with-body "$base/items/bolts/take" \
  -H 'Authorization: Bearer stock-demo' -H 'Content-Type: application/json' \
  -H 'Idempotency-Key: order-1' -d '{"qty":2}'
curl --fail-with-body "$base/mcp" \
  -H 'Authorization: Bearer stock-demo' -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' -H 'MCP-Protocol-Version: 2025-11-25' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"stock_take","arguments":{"id":"bolts","qty":2},"_meta":{"idempotencyKey":"order-1"}}}'
```

For MCP over STDIO, run `moon run --target native stock/cmd -- --stdio`.
Enter these frames one at a time, waiting for the response to `initialize`
and to each `tools/call`. `notifications/initialized` has no response.
Both calls return `{"remaining":3}` under `result.structuredContent`.

```jsonl
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"stock-client","version":"1.0"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"stock_take","arguments":{"id":"bolts","qty":2},"_meta":{"idempotencyKey":"order-1"}}}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"stock_take","arguments":{"id":"bolts","qty":2},"_meta":{"idempotencyKey":"order-1"}}}
```

## Run the Issues demo from the Webbit repository root

```sh
moon build --target js
moon build --target native
moon run --target native examples/issues/cmd/main -- \
  --http --addr 127.0.0.1:8080 \
  --web-asset _build/js/debug/build/z23cc/issues_example/cmd/web/web.js
```

## License

Apache-2.0. See `LICENSE` in this module.
