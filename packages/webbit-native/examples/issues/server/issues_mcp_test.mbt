///|
fn build_issues_mcp_stack(
  router_deps~ : @wb.RuntimeDeps = @wb.RuntimeDeps::default(),
  mcp_deps~ : @wb.RuntimeDeps = @wb.RuntimeDeps::default(),
  exposure~ : @wb.ExposureMode = Direct,
  allowed_origins~ : Array[String] = ["https://app.example.com"],
  allow_loopback_origins~ : Bool = true,
) -> (@wb.Router[IssueService], @wb.McpServer[IssueService]) {
  let base_router = build_issues_router(deps=router_deps)
  let app = base_router.app
  let mcp = @wb.McpServer::new(
    app,
    config=@wb.McpConfig::new(
      server_info=@wb.ServerInfo::new(name="issues-mcp", version="1.0.0"),
      exposure~,
      allowed_origins~,
      allow_loopback_origins~,
      deps=mcp_deps,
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
      deps=router_deps,
      mcp_handler=mcp.http_handler(),
    ),
  )
  (router, mcp)
}

///|
fn parse_json_body(resp : @wb.HttpResponse) -> Json {
  let text = resp.body_text().unwrap()
  try @json.parse(text) catch {
    _ => abort("expected JSON body, got: \{text}")
  } noraise {
    v => v
  }
}

///|
fn init_params(version : String) -> Json {
  Json::object(
    Map([
      ("protocolVersion", Json::string(version)),
      ("capabilities", Json::object(Map([]))),
      (
        "clientInfo",
        Json::object(
          Map([
            ("name", Json::string("webbit-test-client")),
            ("version", Json::string("1.0.0")),
          ]),
        ),
      ),
    ]),
  )
}

///|
async test "MCP Streamable HTTP: pre-auth Origin 403, pre-verb version 400, 2025-11-25/2025-06-18 envelopes, strict params, 64-bit IDs, and /llms.txt" {
  let (router, mcp) = build_issues_mcp_stack()
  assert_eq(router.verify(strict=true), [])
  assert_eq(mcp.verify(), [])
  let svc = IssueService::new()

  let llms = router.handle(svc, @wb.HttpRequest::new(Get, "/llms.txt"))
  assert_eq(llms.status, 200)
  assert_true(llms.body_text().unwrap().contains("POST /mcp"))

  let evil_invalid_bearer = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(1.0)),
          ("method", Json::string("ping")),
        ]),
      ),
      headers=[
        ("authorization", "Bearer WRONG"),
        ("origin", "https://evil.example.com"),
      ],
    ),
  )
  assert_eq(evil_invalid_bearer.status, 403)
  assert_true(
    evil_invalid_bearer.body_text().unwrap().contains("mcp.origin_forbidden"),
  )

  let evil_invalid_cookie = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(1.0)),
          ("method", Json::string("ping")),
        ]),
      ),
      headers=[("cookie", "sid=BAD"), ("origin", "https://evil.example.com")],
    ),
  )
  assert_eq(evil_invalid_cookie.status, 403)
  assert_true(
    evil_invalid_cookie.body_text().unwrap().contains("mcp.origin_forbidden"),
  )

  let evil_get = router.handle(
    svc,
    @wb.HttpRequest::new(Get, "/mcp", headers=[
      ("origin", "https://evil.example.com"),
    ]),
  )
  assert_eq(evil_get.status, 403)

  let bad_ver_get = router.handle(
    svc,
    @wb.HttpRequest::new(Get, "/mcp", headers=[
      ("mcp-protocol-version", "2024-01-01"),
    ]),
  )
  assert_eq(bad_ver_get.status, 400)
  assert_true(
    bad_ver_get
    .body_text()
    .unwrap()
    .contains("mcp.unsupported_protocol_version"),
  )

  let bad_ver_opt = router.handle(
    svc,
    @wb.HttpRequest::new(Options, "/mcp", headers=[
      ("mcp-protocol-version", "2024-01-01"),
    ]),
  )
  assert_eq(bad_ver_opt.status, 400)

  let get_405 = router.handle(svc, @wb.HttpRequest::new(Get, "/mcp"))
  assert_eq(get_405.status, 405)
  assert_eq(get_405.header("allow"), Some("POST, OPTIONS"))
  assert_true(get_405.body_text().unwrap().contains("\"status\":405"))

  let opt_204 = router.handle(svc, @wb.HttpRequest::new(Options, "/mcp"))
  assert_eq(opt_204.status, 204)
  assert_eq(opt_204.header("allow"), Some("POST, OPTIONS"))

  let bad_ct = router.handle(
    svc,
    @wb.HttpRequest::new(
      Post,
      "/mcp",
      headers=[("content-type", "text/plain")],
      body=b"{}",
    ),
  )
  assert_eq(bad_ct.status, 415)

  let parse_err = router.handle(
    svc,
    @wb.HttpRequest::new(
      Post,
      "/mcp",
      headers=[("content-type", "application/json")],
      body=b"{not-json",
    ),
  )
  assert_eq(parse_err.status, 400)
  let parse_text = parse_err.body_text().unwrap()
  assert_true(parse_text.contains("-32700"))
  assert_true(!parse_text.contains("\"id\""))

  let bad_resp_both = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(1.0)),
          ("result", Json::object(Map([]))),
          (
            "error",
            Json::object(
              Map([
                ("code", Json::number(-32000.0)),
                ("message", Json::string("both")),
              ]),
            ),
          ),
        ]),
      ),
    ),
  )
  assert_eq(bad_resp_both.status, 400)

  let bad_resp_err = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(1.0)),
          ("error", Json::boolean(false)),
        ]),
      ),
    ),
  )
  assert_eq(bad_resp_err.status, 400)

  let bad_resp_result_bool = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(1.0)),
          ("result", Json::boolean(false)),
        ]),
      ),
      headers=[("mcp-protocol-version", "2025-11-25")],
    ),
  )
  assert_eq(bad_resp_result_bool.status, 400)

  let valid_idless_err_nov = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          (
            "error",
            Json::object(
              Map([
                ("code", Json::number(-32000.0)),
                ("message", Json::string("client err")),
              ]),
            ),
          ),
        ]),
      ),
      headers=[("mcp-protocol-version", "2025-11-25")],
    ),
  )
  assert_eq(valid_idless_err_nov.status, 202)

  let invalid_idless_err_june = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          (
            "error",
            Json::object(
              Map([
                ("code", Json::number(-32000.0)),
                ("message", Json::string("client err")),
              ]),
            ),
          ),
        ]),
      ),
      headers=[("mcp-protocol-version", "2025-06-18")],
    ),
  )
  assert_eq(invalid_idless_err_june.status, 400)

  let valid_id_err_june = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(4.0)),
          (
            "error",
            Json::object(
              Map([
                ("code", Json::number(-32000.0)),
                ("message", Json::string("client err")),
              ]),
            ),
          ),
        ]),
      ),
      headers=[("mcp-protocol-version", "2025-06-18")],
    ),
  )
  assert_eq(valid_id_err_june.status, 202)

  let bad_notif_params = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("method", Json::string("notifications/initialized")),
          ("params", Json::boolean(true)),
        ]),
      ),
    ),
  )
  assert_eq(bad_notif_params.status, 400)

  let ping_bad_meta = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(31.0)),
          ("method", Json::string("ping")),
          ("params", Json::object(Map([("_meta", Json::boolean(false))]))),
        ]),
      ),
    ),
  )
  assert_eq(ping_bad_meta.status, 200)
  assert_true(ping_bad_meta.body_text().unwrap().contains("-32602"))

  let init_incomplete = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(1.0)),
          ("method", Json::string("initialize")),
          (
            "params",
            Json::object(Map([("protocolVersion", Json::string("2025-11-25"))])),
          ),
        ]),
      ),
    ),
  )
  assert_eq(init_incomplete.status, 200)
  assert_true(init_incomplete.body_text().unwrap().contains("-32602"))

  let init_2025 = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(1.0)),
          ("method", Json::string("initialize")),
          ("params", init_params(" 2025-06-18 ")),
        ]),
      ),
      headers=[("origin", "http://localhost:3000")],
    ),
  )
  assert_eq(init_2025.status, 200)
  assert_true(init_2025.body_text().unwrap().contains("\"2025-06-18\""))

  let init_fallback = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(2.0)),
          ("method", Json::string("initialize")),
          ("params", init_params("2099-01-01")),
        ]),
      ),
    ),
  )
  assert_eq(init_fallback.status, 200)
  assert_true(init_fallback.body_text().unwrap().contains("\"2025-11-25\""))

  let ping_bad_params = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(3.0)),
          ("method", Json::string("ping")),
          ("params", Json::boolean(true)),
        ]),
      ),
    ),
  )
  assert_eq(ping_bad_params.status, 200)
  assert_true(ping_bad_params.body_text().unwrap().contains("-32602"))

  let ping_big_id = router.handle(
    svc,
    @wb.HttpRequest::new(
      Post,
      "/mcp",
      headers=[("content-type", "application/json")],
      body=b"{\"jsonrpc\":\"2.0\",\"id\":9007199254740992,\"method\":\"ping\"}",
    ),
  )
  assert_eq(ping_big_id.status, 200)
  assert_true(ping_big_id.body_text().unwrap().contains("9007199254740992"))

  let notif = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("method", Json::string("notifications/initialized")),
        ]),
      ),
      headers=[("mcp-protocol-version", "2025-11-25")],
    ),
  )
  assert_eq(notif.status, 202)
  assert_eq(notif.body_text(), Some(""))

  let batch_nov = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::array([
        Json::object(
          Map([
            ("jsonrpc", Json::string("2.0")),
            ("id", Json::number(1.0)),
            ("method", Json::string("ping")),
          ]),
        ),
      ]),
      headers=[("mcp-protocol-version", "2025-11-25")],
    ),
  )
  assert_eq(batch_nov.status, 400)
  let batch_nov_text = batch_nov.body_text().unwrap()
  assert_true(batch_nov_text.contains("-32600"))
  assert_true(!batch_nov_text.contains("\"id\""))

  let march_ver_rejected = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(7.0)),
          ("method", Json::string("ping")),
        ]),
      ),
      headers=[("mcp-protocol-version", "2025-03-26")],
    ),
  )
  assert_eq(march_ver_rejected.status, 400)
  assert_true(
    march_ver_rejected
    .body_text()
    .unwrap()
    .contains("mcp.unsupported_protocol_version"),
  )

  let bad_meta_unknown = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::string("m1")),
          ("method", Json::string("tools/call")),
          (
            "params",
            Json::object(
              Map([
                ("name", Json::string("does_not_exist")),
                ("arguments", Json::object(Map([]))),
                ("_meta", Json::boolean(true)),
              ]),
            ),
          ),
        ]),
      ),
      headers=[("authorization", "Bearer editor-tok")],
    ),
  )
  assert_eq(bad_meta_unknown.status, 200)
  let bad_meta_text = bad_meta_unknown.body_text().unwrap()
  assert_true(bad_meta_text.contains("-32602"))
  assert_true(!bad_meta_text.contains("\"isError\""))

  let unknown_tool = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::string("u1")),
          ("method", Json::string("tools/call")),
          (
            "params",
            Json::object(
              Map([
                ("name", Json::string("does_not_exist")),
                ("arguments", Json::object(Map([]))),
              ]),
            ),
          ),
        ]),
      ),
      headers=[("authorization", "Bearer editor-tok")],
    ),
  )
  assert_eq(unknown_tool.status, 200)
  assert_true(unknown_tool.body_text().unwrap().contains("-32602"))

  let bad_input = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::string("v1")),
          ("method", Json::string("tools/call")),
          (
            "params",
            Json::object(
              Map([
                ("name", Json::string("issues_create")),
                ("arguments", Json::object(Map([("title", Json::string("x"))]))),
              ]),
            ),
          ),
        ]),
      ),
      headers=[("authorization", "Bearer editor-tok")],
    ),
  )
  assert_eq(bad_input.status, 200)
  let bad_text = bad_input.body_text().unwrap()
  assert_true(bad_text.contains("\"isError\":true"))
  assert_true(bad_text.contains("/title"))
  assert_true(bad_text.contains("input.invalid"))

  let (strict_router, _) = build_issues_mcp_stack(allow_loopback_origins=false)
  let blocked_loopback = strict_router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(9.0)),
          ("method", Json::string("ping")),
        ]),
      ),
      headers=[("origin", "http://localhost:3000")],
    ),
  )
  assert_eq(blocked_loopback.status, 403)
}

///|
async test "Three-transport parity: RouterConfig single RuntimeDeps threads to MCP HTTP and replays identically with STDIO" {
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(
    idempotency=store as &@wb.IdempotencyStore,
    trace=trace as &@wb.TraceSink,
  )
  let (router_only_deps, _) = build_issues_mcp_stack(router_deps=deps)
  let svc = IssueService::new()

  let http_resp = router_only_deps.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/issues",
      Json::object(
        Map([
          ("title", Json::string("Cross-transport write")),
          ("tags", Json::array([Json::string("mcp")])),
        ]),
      ),
      headers=[
        ("authorization", "Bearer editor-tok"),
        ("idempotency-key", "cross-tx-1"),
      ],
    ),
  )
  assert_eq(http_resp.status, 201)
  assert_eq(svc.mutations, 1)
  let created_http = parse_json_body(http_resp)

  let mcp_http_resp = router_only_deps.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::string("replay-http")),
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
                      ("title", Json::string("Cross-transport write")),
                      ("tags", Json::array([Json::string("mcp")])),
                    ]),
                  ),
                ),
                (
                  "_meta",
                  Json::object(
                    Map([("idempotencyKey", Json::string("cross-tx-1"))]),
                  ),
                ),
              ]),
            ),
          ),
        ]),
      ),
      headers=[
        ("authorization", "Bearer editor-tok"),
        ("mcp-protocol-version", "2025-11-25"),
      ],
    ),
  )
  assert_eq(mcp_http_resp.status, 200)
  assert_eq(svc.mutations, 1)
  match parse_json_body(mcp_http_resp) {
    Object(root) =>
      match root.get("result") {
        Some(Object(res)) => {
          assert_eq(res.get("isError"), Some(Json::boolean(false)))
          assert_eq(res.get("structuredContent"), Some(created_http))
        }
        _ => abort("expected MCP result object")
      }
    _ => abort("expected JSON-RPC response object")
  }

  let (_, mcp_stdio) = build_issues_mcp_stack(router_deps=deps, mcp_deps=deps)
  let stdio = @wb.StdioSession::new(
    mcp_stdio,
    identity=@wb.Identity::new(subject="agent-alice", tenant="acme", scopes=[
      "issues:read", "issues:write",
    ]),
  )
  let stdio_line = Json::object(
    Map([
      ("jsonrpc", Json::string("2.0")),
      ("id", Json::number(3.0)),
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
                  ("title", Json::string("Cross-transport write")),
                  ("tags", Json::array([Json::string("mcp")])),
                ]),
              ),
            ),
            (
              "_meta",
              Json::object(
                Map([("idempotencyKey", Json::string("cross-tx-1"))]),
              ),
            ),
          ]),
        ),
      ),
    ]),
  ).stringify()
  match stdio.handle_line(svc, stdio_line) {
    Write(frame) => {
      assert_eq(svc.mutations, 1)
      let decoded = @json.parse(@utf8.decode_lossy(frame))
      match decoded {
        Object(root) =>
          match root.get("result") {
            Some(Object(res)) => {
              assert_eq(res.get("isError"), Some(Json::boolean(false)))
              assert_eq(res.get("structuredContent"), Some(created_http))
            }
            _ => abort("expected STDIO result object")
          }
        _ => abort("expected JSON-RPC object")
      }
    }
    _ => abort("expected Write frame from STDIO")
  }

  let mismatch_line = Json::object(
    Map([
      ("jsonrpc", Json::string("2.0")),
      ("id", Json::number(4.0)),
      ("method", Json::string("tools/call")),
      (
        "params",
        Json::object(
          Map([
            ("name", Json::string("issues_create")),
            (
              "arguments",
              Json::object(
                Map([("title", Json::string("Different title same key"))]),
              ),
            ),
            (
              "_meta",
              Json::object(
                Map([("idempotencyKey", Json::string("cross-tx-1"))]),
              ),
            ),
          ]),
        ),
      ),
    ]),
  ).stringify()
  match stdio.handle_line(svc, mismatch_line) {
    Write(frame) => {
      let wire = @utf8.decode_lossy(frame)
      assert_true(wire.contains("\"isError\":true"))
      assert_true(wire.contains("idempotency.digest_mismatch"))
    }
    _ => abort("expected Write frame for digest mismatch")
  }

  let reader_forbidden = router_only_deps.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(5.0)),
          ("method", Json::string("tools/call")),
          (
            "params",
            Json::object(
              Map([
                ("name", Json::string("issues_create")),
                (
                  "arguments",
                  Json::object(
                    Map([("title", Json::string("Cross-transport write"))]),
                  ),
                ),
                (
                  "_meta",
                  Json::object(
                    Map([("idempotencyKey", Json::string("cross-tx-1"))]),
                  ),
                ),
              ]),
            ),
          ),
        ]),
      ),
      headers=[("authorization", "Bearer reader-tok")],
    ),
  )
  assert_eq(reader_forbidden.status, 200)
  let forb_text = reader_forbidden.body_text().unwrap()
  assert_true(forb_text.contains("\"isError\":true"))
  assert_true(forb_text.contains("auth.forbidden"))
  assert_true(forb_text.contains("issues:write"))
}

///|
async test "MCP progressive discovery aligns tools/list with tools/call and isolates mcp: None ops" {
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let deps = @wb.RuntimeDeps::new(idempotency=store as &@wb.IdempotencyStore)
  let (router, _) = build_issues_mcp_stack(
    router_deps=deps,
    exposure=Progressive(threshold=2),
  )

  let http_only_spec : @wb.OpSpec[Unit, Unit, @api.IssueError] = @wb.OpSpec::new(
    name="http_only_admin",
    toolset="admin",
    summary="HTTP-only admin op not bound to MCP",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    input_samples=[()],
    output_samples=[()],
    http=@wb.HttpBind::new(Get, "/admin/secret-stats"),
  )
  router.app.add(
    @wb.bind(http_only_spec, @wb.Policy::public_unit(), (_, _) => ()),
  )
  assert_eq(router.verify(strict=true), [])
  let svc = IssueService::new()

  let anon_list = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(1.0)),
          ("method", Json::string("tools/list")),
        ]),
      ),
    ),
  )
  let anon_text = anon_list.body_text().unwrap()
  assert_true(anon_text.contains("system_ping"))
  assert_true(!anon_text.contains("issues_create"))
  assert_true(!anon_text.contains("http_only_admin"))

  let anon_meta_blocked = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(11.0)),
          ("method", Json::string("tools/call")),
          (
            "params",
            Json::object(
              Map([
                ("name", Json::string("webbit_list_toolsets")),
                ("arguments", Json::object(Map([]))),
              ]),
            ),
          ),
        ]),
      ),
    ),
  )
  assert_true(anon_meta_blocked.body_text().unwrap().contains("-32602"))

  let editor_list = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(2.0)),
          ("method", Json::string("tools/list")),
        ]),
      ),
      headers=[("authorization", "Bearer editor-tok")],
    ),
  )
  let editor_text = editor_list.body_text().unwrap()
  assert_true(editor_text.contains("webbit_list_toolsets"))
  assert_true(editor_text.contains("webbit_describe_op"))
  assert_true(editor_text.contains("webbit_call_op"))
  assert_true(!editor_text.contains("issues_create"))
  assert_true(!editor_text.contains("http_only_admin"))

  let direct_blocked_in_progressive = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(12.0)),
          ("method", Json::string("tools/call")),
          (
            "params",
            Json::object(
              Map([
                ("name", Json::string("issues_create")),
                (
                  "arguments",
                  Json::object(Map([("title", Json::string("Direct bypass"))])),
                ),
              ]),
            ),
          ),
        ]),
      ),
      headers=[("authorization", "Bearer editor-tok")],
    ),
  )
  assert_true(
    direct_blocked_in_progressive.body_text().unwrap().contains("-32602"),
  )
  assert_eq(svc.mutations, 0)

  let list_ts = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(3.0)),
          ("method", Json::string("tools/call")),
          (
            "params",
            Json::object(
              Map([
                ("name", Json::string("webbit_list_toolsets")),
                ("arguments", Json::object(Map([]))),
              ]),
            ),
          ),
        ]),
      ),
      headers=[("authorization", "Bearer editor-tok")],
    ),
  )
  let ts_text = list_ts.body_text().unwrap()
  assert_true(ts_text.contains("\"issues\""))
  assert_true(!ts_text.contains("\"admin\""))

  let bypass_attempt = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(4.0)),
          ("method", Json::string("tools/call")),
          (
            "params",
            Json::object(
              Map([
                ("name", Json::string("webbit_call_op")),
                (
                  "arguments",
                  Json::object(
                    Map([("tool_name", Json::string("http_only_admin"))]),
                  ),
                ),
              ]),
            ),
          ),
        ]),
      ),
      headers=[("authorization", "Bearer editor-tok")],
    ),
  )
  let bypass_text = bypass_attempt.body_text().unwrap()
  assert_true(bypass_text.contains("\"isError\":true"))
  assert_true(bypass_text.contains("mcp.tool_not_found"))

  let prog_call = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/mcp",
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", Json::number(5.0)),
          ("method", Json::string("tools/call")),
          (
            "params",
            Json::object(
              Map([
                ("name", Json::string("webbit_call_op")),
                (
                  "arguments",
                  Json::object(
                    Map([
                      ("tool_name", Json::string("issues_create")),
                      (
                        "arguments",
                        Json::object(
                          Map([("title", Json::string("Via progressive call"))]),
                        ),
                      ),
                      ("idempotency_key", Json::string("prog-k1")),
                    ]),
                  ),
                ),
              ]),
            ),
          ),
        ]),
      ),
      headers=[("authorization", "Bearer editor-tok")],
    ),
  )
  assert_true(prog_call.body_text().unwrap().contains("Via progressive call"))
  assert_eq(svc.mutations, 1)
}

///|
async test "STDIO concurrent runner admits before spawn, holds capacity during cancel cleanup, negotiates version, and cancels slow call cleanly" {
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let deps = @wb.RuntimeDeps::new(idempotency=store as &@wb.IdempotencyStore)
  let (_, mcp) = build_issues_mcp_stack(router_deps=deps, mcp_deps=deps)
  let stdio = @wb.StdioSession::new(
    mcp,
    identity=@wb.Identity::new(subject="agent-alice", tenant="acme", scopes=[
      "issues:read", "issues:write",
    ]),
  )
  let svc = IssueService::new()

  let june_init = Json::object(
    Map([
      ("jsonrpc", Json::string("2.0")),
      ("id", Json::number(1.0)),
      ("method", Json::string("initialize")),
      ("params", init_params("2025-06-18")),
    ]),
  ).stringify()
  assert_true(stdio.handle_line(svc, june_init) is Write(_))
  assert_eq(stdio.protocol_version(), "2025-06-18")

  svc.slow_ms = 250
  let slow_line = Json::object(
    Map([
      ("jsonrpc", Json::string("2.0")),
      ("id", Json::number(10.0)),
      ("method", Json::string("tools/call")),
      (
        "params",
        Json::object(
          Map([
            ("name", Json::string("issues_create")),
            (
              "arguments",
              Json::object(Map([("title", Json::string("Slow stdio call"))])),
            ),
            (
              "_meta",
              Json::object(
                Map([("idempotencyKey", Json::string("stdio-cancel-1"))]),
              ),
            ),
          ]),
        ),
      ),
    ]),
  ).stringify()
  let ping_line = Json::object(
    Map([
      ("jsonrpc", Json::string("2.0")),
      ("id", Json::number(11.0)),
      ("method", Json::string("ping")),
    ]),
  ).stringify()
  let cancel_line = Json::object(
    Map([
      ("jsonrpc", Json::string("2.0")),
      ("method", Json::string("notifications/cancelled")),
      ("params", Json::object(Map([("requestId", Json::number(10.0))]))),
    ]),
  ).stringify()

  let registry = @wb.InFlightRegistry::new(max_in_flight=1)
  let written : Array[String] = []
  @async.with_task_group(group => {
    let parsed_slow = match @wb.peek_stdio_line(slow_line) {
      CancellableRequest(Int(10L), j) => j
      _ => abort("expected CancellableRequest(10)")
    }
    let ticket = match registry.try_admit(Int(10L)) {
      Admitted(t) => t
      _ => abort("expected slow task admission before spawn")
    }
    let slow_task = group.spawn(allow_failure=true, () => {
      defer registry.complete(ticket)
      if stdio.handle_json(svc, parsed_slow) is Write(frame) {
        written.push(@utf8.decode_lossy(frame))
      }
    })
    registry.attach_cancel(ticket, () => slow_task.cancel())

    let busy = registry.try_admit(Int(12L))
    assert_eq(busy, AtCapacity(limit=1))
    assert_true(
      @utf8.decode_lossy(stdio.rejection_frame(Int(12L), busy).unwrap()).contains(
        "-32001",
      ),
    )

    @async.sleep(15)
    match stdio.handle_line(svc, ping_line) {
      Write(frame) => written.push(@utf8.decode_lossy(frame))
      _ => abort("expected ping response while slow task is running")
    }
    assert_eq(written.length(), 1)
    assert_true(written[0].contains("\"id\":11"))

    match @wb.peek_stdio_line(cancel_line) {
      CancelNotification(target_id) => assert_true(registry.cancel(target_id))
      _ => abort("expected CancelNotification")
    }
    let bad_cancel_line = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":10,\"_meta\":false}}"
    match @wb.peek_stdio_line(bad_cancel_line) {
      Other(Some(parsed_bad)) =>
        match stdio.handle_json(svc, parsed_bad) {
          Write(frame) =>
            assert_true(@utf8.decode_lossy(frame).contains("-32600"))
          _ => abort("expected -32600 error frame for malformed cancel _meta")
        }
      _ =>
        abort(
          "expected malformed cancel notification not to trigger fast-path CancelNotification",
        )
    }
    assert_eq(registry.try_admit(Int(13L)), AtCapacity(limit=1))
    let _ = slow_task.try_wait()
  })

  assert_eq(svc.mutations, 0)
  assert_eq(registry.len(), 0)

  svc.slow_ms = 0
  match stdio.handle_line(svc, slow_line) {
    Write(frame) => {
      let wire = @utf8.decode_lossy(frame)
      assert_true(wire.contains("Slow stdio call"))
      assert_eq(svc.mutations, 1)
    }
    _ =>
      abort(
        "expected retried STDIO call to succeed after cancellation released lease",
      )
  }
}
