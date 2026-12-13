# z23cc/webbit_native

Native `moonbitlang/async` HTTP/1.1 & STDIO MCP runtime adapters for `z23cc/webbit`.

## Runtime package

- **`z23cc/webbit_native/runtime`** (`supported_targets = "+native"`):
  - `NativeHttpServer::bind` / `NativeHttpServer::bind_with` / `serve_http`: direct HTTP/1.1 TCP server over `@socket.TcpServer` with mandatory fail-closed `Router::verify(strict=true)` at startup, lossless multi-value headers, `Expect: 100-continue`, bounded header/body timeouts, SSE heartbeats (`run_sse_with_heartbeat`), and graceful shutdown.
  - `serve_stdio` / `serve_stdio_io`: bounded concurrent STDIO MCP runner with serialized stdout framing, non-blocking stderr diagnostics, and immediate `notifications/cancelled` propagation.

## Issues example in the repository

The [Issues source](https://github.com/z23cc/webbit/tree/main/packages/webbit-native/examples/issues)
ships in the repository only. Use a checkout to run the example. The native
module archive contains the runtime and its tests.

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
success shows the new revision and prepares the next edit. Revision here
identifies an edit for replay. It provides no optimistic locking against
other writers, and restarting this demo clears both issues and replay data.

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
  tasks.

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

## Consume local candidate archives

Extract both module ZIPs as siblings of your application. Create a parent
`moon.work` with `members = ["./webbit", "./webbit-native", "./my-app"]`.
Use the module names from the manifests, including the underscore in
`webbit_native`. For an app with native asynchronous tests, add this block to
`my-app/moon.mod`.

```text
import {
  "z23cc/webbit@0.1.0",
  "z23cc/webbit_native@0.1.0",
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
The JS executable uses `supported_targets = "+js"` and imports
`"z23cc/webbit/browser"` directly.

Run `moon check --deny-warn --target native` from the workspace root to resolve
the declared dependencies. Run the native tests against an actual package
directory such as `moon test --target native my-app/native`. A successful
workspace build only verifies local resolution.

## Run the Issues demo from the Webbit repository root

```sh
moon build --target js
moon build --target native
moon run --target native packages/webbit-native/examples/issues/cmd/main -- \
  --http --addr 127.0.0.1:8080 \
  --web-asset _build/js/debug/build/z23cc/webbit_native/examples/issues/cmd/web/web.js
```

## License

Apache-2.0. See `LICENSE` in this module.
