///|
fn m20_reservation_call(key : String) -> @wb.HttpRequest {
  @wb.HttpRequest::json(Post, "/mcp", {
    "jsonrpc": "2.0",
    "id": 1,
    "method": "tools/call",
    "params": {
      "name": "reserve",
      "arguments": { "qty": 1 },
      "_meta": { "idempotencyKey": Json::string(key) },
    },
  })
}

///|
fn m20_assert_capacity_fault(view : @tk.FaultView) -> Unit raise {
  assert_eq(view.status, 503)
  assert_eq(view.code, "idempotency.capacity_exhausted")
  assert_false(view.retryable)
  assert_eq(view.retry_after_ms, None)
}

///|
async test "M20 HTTP and MCP reject new keys at capacity and replay retained keys" {
  let spec = reserve_spec()
  let app : @wb.App[Unit] = @wb.App::new()
  let mut writes = 0
  app.add(
    @wb.bind(spec, @wb.Policy::public_unit(), (_, _) => {
      writes += 1
      2
    }),
  )
  let store = @wb.MemoryIdempotencyStore::new(capacity=1, now_ms=() => 0L)
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(idempotency=store, trace~)
  let mcp = @wb.McpServer::new(app, config=@wb.McpConfig::new(deps~))
  let router = @wb.Router::new(
    app,
    authenticator=SettlementActor::{ },
    config=@wb.RouterConfig::new(deps~, mcp_mount=mcp.http_mount()),
  )
  assert_eq(router.verify(strict=true), [])
  let retained = @tk.build_http_request(spec, 1, replay_key="retained").unwrap()
  let filled = router.handle((), retained)
  assert_eq(filled.status, 200)
  let saved = @json.parse(filled.body_text().unwrap())
  assert_eq(saved, 2)
  assert_eq(writes, 1)
  writes = 0

  let http = router.handle(
    (),
    @tk.build_http_request(spec, 1, replay_key="new-http").unwrap(),
  )
  assert_eq(http.status, 503)
  assert_eq(http.header("Retry-After"), None)
  let problem = @json.parse(http.body_text().unwrap())
  m20_assert_capacity_fault(@tk.FaultView::from_json(problem).unwrap())
  assert_eq(writes, 0)

  let rpc = router.handle((), m20_reservation_call("new-mcp"))
  assert_eq(rpc.status, 200)
  assert_eq(rpc.header("Retry-After"), None)
  m20_assert_capacity_fault(tool_failure_view(rpc.body_text().unwrap()))
  assert_eq(writes, 0)

  let replay = router.handle((), retained)
  assert_eq(replay.status, 200)
  assert_eq(@json.parse(replay.body_text().unwrap()), saved)
  let rpc_replay = router.handle((), m20_reservation_call("retained"))
  assert_eq(rpc_replay.status, 200)
  guard @json.parse(rpc_replay.body_text().unwrap()) is { "result": result, .. } else {
    fail("expected a replayed MCP result")
  }
  f7_assert_tool_replay(result, { "value": 2 }, saved)
  assert_eq(writes, 0)
  assert_eq(trace.events.map(event => event.replayed), [
    false, false, false, true, true,
  ])
}
