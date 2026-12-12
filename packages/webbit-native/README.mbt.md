# z23cc/webbit_native

Native `moonbitlang/async` HTTP/1.1 & STDIO MCP runtime adapters and end-to-end reference application for [`z23cc/webbit`](../webbit/README.mbt.md).

## Packages

- **`z23cc/webbit_native/runtime`** (`supported_targets = "+native"`):
  - `NativeHttpServer::bind` / `NativeHttpServer::bind_with` / `serve_http`: direct HTTP/1.1 TCP server over `@socket.TcpServer` with mandatory fail-closed `Router::verify(strict=true)` at startup, lossless multi-value headers, `Expect: 100-continue`, bounded header/body timeouts, SSE heartbeats (`run_sse_with_heartbeat`), and graceful shutdown.
  - `serve_stdio` / `serve_stdio_io`: bounded concurrent STDIO MCP runner with serialized stdout framing, non-blocking stderr diagnostics, and immediate `notifications/cancelled` propagation.
- **`z23cc/webbit_native/examples/issues/`**:
  - `issues_api_spec/`: multi-target shared contracts (7 operations, schemas, errors, WebMCP bindings).
  - `server/` (`+native`): REST + Streamable HTTP MCP + SSE export stream + SSR/WebMCP workbench (`GET /`, `POST /ui/demo-login`, `POST /ui/issues/*`, optional `GET /assets/web.js`).
  - `cmd/main/` (`+native` executable): dual-mode `--http` / `--stdio` server CLI with post-bind canonical loopback/IPv6 origin derivation.
  - `cmd/web/` (`+js` executable): shared-contract browser WebMCP & progressive-enhancement bundle.

## Quickstart

```sh
moon build --target js
moon build --target native
moon run --target native packages/webbit-native/examples/issues/cmd/main -- \
  --http --addr 127.0.0.1:8080 \
  --web-asset _build/js/debug/build/z23cc/webbit_native/examples/issues/cmd/web/web.js
```

## License

Apache-2.0. See `LICENSE` in the repository root.
