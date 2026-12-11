///|
async test "live native runtime: real TCP HTTP + Streamable HTTP MCP + OS-pipe STDIO three-transport replay parity and live SSE" {
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(
    idempotency=store as &@wb.IdempotencyStore,
    trace=trace as &@wb.TraceSink,
  )
  let app = build_issues_app()
  let mcp = @wb.McpServer::new(
    app,
    config=@wb.McpConfig::new(
      server_info=@wb.ServerInfo::new(name="issues-mcp", version="1.0.0"),
      allowed_origins=["https://app.example.com"],
      deps~,
    ),
  )
  let router = @wb.Router::new(
    app,
    authenticator=DemoAuth::{ } as &@wb.Authenticator,
    config=@wb.RouterConfig::new(
      trusted_origins=["https://app.example.com"],
      discovery=@wb.DiscoveryConfig::new(
        title="Issues API",
        version="1.0.0",
        description="Agent-first issue tracker",
      ),
      deps~,
      mcp_handler=mcp.http_handler(),
    ),
  )
  register_issues_sse_route(router)
  assert_eq(router.verify(strict=true), [])
  assert_eq(mcp.verify(), [])

  let svc = IssueService::new()
  let server = @rt.NativeHttpServer::bind(router, svc, addr="127.0.0.1:0")
  let base = "http://127.0.0.1:\{server.port()}"

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => server.serve())

    // 1. Real loopback TCP HTTP POST /issues with Idempotency-Key
    let (http_resp, http_body) = @ahttp.post(
      "\{base}/issues",
      "{\"title\":\"Live wire parity\",\"tags\":[\"native\"]}",
      headers=Map([
        (@ahttp.CaseInsensitiveString("content-type"), "application/json"),
        (@ahttp.CaseInsensitiveString("authorization"), "Bearer editor-tok"),
        (@ahttp.CaseInsensitiveString("idempotency-key"), "live-wire-1"),
      ]),
    )
    assert_eq(http_resp.code, 201)
    assert_eq(svc.mutations, 1)
    let created_http = @json.parse(http_body.text())

    // 2. Real loopback TCP Streamable HTTP POST /mcp replaying live-wire-1
    let mcp_call = Json::object(
      Map([
        ("jsonrpc", Json::string("2.0")),
        ("id", Json::string("live-mcp-http")),
        ("method", Json::string("tools/call")),
        (
          "params",
          Json::object(
            Map([
              ("name", Json::string("issues_create")),
              (
                "arguments",
                Json::object(
                  Map([
                    ("title", Json::string("Live wire parity")),
                    ("tags", Json::array([Json::string("native")])),
                  ]),
                ),
              ),
              (
                "_meta",
                Json::object(
                  Map([("idempotencyKey", Json::string("live-wire-1"))]),
                ),
              ),
            ]),
          ),
        ),
      ]),
    ).stringify()
    let (mcp_resp, mcp_body) = @ahttp.post(
      "\{base}/mcp",
      mcp_call,
      headers=Map([
        (@ahttp.CaseInsensitiveString("content-type"), "application/json"),
        (@ahttp.CaseInsensitiveString("authorization"), "Bearer editor-tok"),
        (@ahttp.CaseInsensitiveString("mcp-protocol-version"), "2025-11-25"),
      ]),
    )
    assert_eq(mcp_resp.code, 200)
    assert_eq(svc.mutations, 1)
    match @json.parse(mcp_body.text()) {
      Object(root) =>
        match root.get("result") {
          Some(Object(res)) => {
            assert_eq(res.get("isError"), Some(Json::boolean(false)))
            assert_eq(res.get("structuredContent"), Some(created_http))
          }
          _ => abort("expected MCP HTTP result object")
        }
      _ => abort("expected JSON-RPC response object")
    }

    // 3. Real OS-pipe STDIO replaying live-wire-1 for the same subject (agent-alice)
    let session = @wb.StdioSession::new(
      mcp,
      identity=@wb.Identity::new(subject="agent-alice", tenant="acme", scopes=[
        "issues:read", "issues:write",
      ]),
    )
    let (in_r, in_w) = @pipe.pipe()
    let (out_r, out_w) = @pipe.pipe()
    @async.with_task_group(stdio_group => {
      stdio_group.spawn_bg(() => {
        defer {
          in_r.close()
          out_w.close()
        }
        @rt.serve_stdio_io(
          session,
          svc,
          in_r as &@aio.Reader,
          out_w as &@aio.Writer,
        )
      })
      in_w.write("\{mcp_call}\n")
      in_w.close()
      let stdio_line = match out_r.read_until("\n") {
        Some(l) => l
        None => abort("expected STDIO replay frame")
      }
      out_r.close()
      assert_eq(svc.mutations, 1)
      match @json.parse(stdio_line) {
        Object(root) =>
          match root.get("result") {
            Some(Object(res)) => {
              assert_eq(res.get("isError"), Some(Json::boolean(false)))
              assert_eq(res.get("structuredContent"), Some(created_http))
            }
            _ => abort("expected STDIO result object")
          }
        _ => abort("expected JSON-RPC response object from STDIO")
      }
    })

    // 4. Live loopback TCP SSE stream for an export job
    let (sub_resp, sub_body) = @ahttp.post(
      "\{base}/exports",
      "{}",
      headers=Map([
        (@ahttp.CaseInsensitiveString("content-type"), "application/json"),
        (@ahttp.CaseInsensitiveString("authorization"), "Bearer editor-tok"),
      ]),
    )
    assert_eq(sub_resp.code, 202)
    let export_id = match @json.parse(sub_body.text()) {
      Object(m) =>
        match m.get("export_id") {
          Some(String(id)) => id
          _ => abort("expected export_id")
        }
      _ => abort("expected export job JSON")
    }
    let (sse_resp, sse_body) = @ahttp.get(
      "\{base}/exports/\{export_id}/events",
      headers=Map([
        (@ahttp.CaseInsensitiveString("authorization"), "Bearer reader-tok"),
      ]),
    )
    assert_eq(sse_resp.code, 200)
    let wire = sse_body.text()
    assert_true(wire.contains("event: progress"))
    assert_true(wire.contains(export_id))
    assert_true(wire.contains(": keep-alive\n\n"))
  })
}
