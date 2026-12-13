///|
struct F7ReplayActor {}

///|
impl @wb.Authenticator for F7ReplayActor with fn authenticate(_, _) {
  Authenticated(
    @wb.Identity::new(subject="editor", tenant="example"),
    via=Bearer,
  )
}

///|
fn[O : Eq] f7_add_write(
  app : @wb.App[Unit],
  output : @wb.Schema[O],
  value : O,
  http? : @wb.HttpBind,
  mcp? : @wb.McpBind,
) -> Ref[Int32] {
  let writes = Ref(0)
  let spec : @wb.OpSpec[Int32, O, @wb.PolicyError] = @wb.OpSpec::new(
    name="write",
    summary="Write a record",
    effect=Mutating,
    input=@wb.object(b => {
      let qty = b.req("qty", @wb.int(min=1), v => v)
      r => r.get(qty)
    }),
    output~,
    http?,
    mcp?,
    input_samples=[1],
    output_samples=[value],
  )
  app.add(
    @wb.bind(spec, @wb.Policy::require_scopes([]), (_, _) => {
      writes.val += 1
      value
    }),
  )
  writes
}

///|
fn f7_replay_router(
  app : @wb.App[Unit],
  target : @wb.App[Unit],
  router_deps : @wb.RuntimeDeps,
  mcp_deps : @wb.RuntimeDeps,
) -> @wb.Router[Unit] {
  let mcp = @wb.McpServer::new(target, config=@wb.McpConfig::new(deps=mcp_deps))
  @wb.Router::new(
    app,
    authenticator=F7ReplayActor::{ },
    config=@wb.RouterConfig::new(deps=router_deps, mcp_mount=mcp.http_mount()),
  )
}

///|
async fn f7_replay_call(
  router : @wb.Router[Unit],
  via_mcp : Bool,
  qty : Int32,
  status~ : Int32 = 200,
  tool~ : String = "local_write",
) -> Json {
  let input : Json = { "qty": Json::number(qty.to_double()) }
  let (path, body) : (String, Json) = if via_mcp {
    (
      "/mcp",
      {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": { "name": Json::string(tool), "arguments": input },
      },
    )
  } else {
    ("/write", input)
  }
  let reply = router.handle(
    (),
    @wb.HttpRequest::json(Post, path, body, headers=[("idempotency-key", "one")]),
  )
  let text = reply.body_text().unwrap()
  assert_eq(reply.status, status, msg=text)
  let body = @json.parse(text)
  if via_mcp {
    guard body is { "result": result, .. } else { fail(text) }
    result
  } else {
    body
  }
}

///|
async fn f7_assert_discovery(
  router : @wb.Router[Unit],
  tool : String,
  local_mcp_visible : Bool,
) -> Unit {
  let listing = router.handle(
    (),
    @wb.HttpRequest::json(Post, "/mcp", {
      "jsonrpc": "2.0",
      "id": 1,
      "method": "tools/list",
    }),
  )
  assert_eq(listing.status, 200)
  let body = listing.body_text().unwrap()
  guard @json.parse(body)
    is { "result": { "tools": [{ "name": String(name), .. }], .. }, .. } else {
    fail(body)
  }
  assert_eq(name, tool)

  let response = router.handle((), @wb.HttpRequest::new(Get, "/llms.txt"))
  assert_eq(response.status, 200)
  let doc = response.body_text().unwrap()
  assert_true(doc.contains("`POST /mcp`"), msg=doc)
  assert_true(doc.contains("`write` [POST /write]"), msg=doc)
  assert_eq(doc.contains("[mcp:local_write]"), local_mcp_visible, msg=doc)
  assert_false(doc.contains("[mcp:external_write]"), msg=doc)
}

///|
fn f7_assert_tool_replay(
  result : Json,
  structured : Json,
  output : Json,
) -> Unit raise {
  guard result
    is {
      "isError": false,
      "structuredContent": actual,
      "content": [{ "text": String(text), .. }],
      ..
    } else {
    fail(result.stringify())
  }
  assert_eq(actual, structured)
  assert_eq(@json.parse(text), output)
}

///|
async test "F7 same-App MCP HTTP replays with Router deps in either order" {
  for mcp_first in [false, true] {
    let app : @wb.App[Unit] = @wb.App::new()
    let writes = f7_add_write(
      app,
      @wb.int(),
      7,
      http=@wb.HttpBind::new(Post, "/write", success_status=200),
      mcp=@wb.McpBind::named("local_write"),
    )
    let router_store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
    let mcp_store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
    let trace = @wb.MemoryTraceSink::new()
    let router = f7_replay_router(
      app,
      app,
      @wb.RuntimeDeps::new(idempotency=router_store, trace~),
      @wb.RuntimeDeps::new(idempotency=mcp_store),
    )
    assert_eq(router.verify(strict=true), [])
    for via_mcp in [mcp_first, !mcp_first] {
      let result = f7_replay_call(router, via_mcp, 1)
      if via_mcp {
        f7_assert_tool_replay(result, { "value": 7 }, 7)
      } else {
        assert_eq(result, 7)
      }
    }
    assert_eq(writes.val, 1)
    assert_eq(trace.events.map(event => event.replayed), [false, true])
    f7_assert_discovery(router, "local_write", true)
  }
}

///|
fn f7_external_apps() -> (@wb.App[Unit], @wb.App[Unit], Ref[Int32], Ref[Int32]) {
  let http_app : @wb.App[Unit] = @wb.App::new()
  let mcp_app : @wb.App[Unit] = @wb.App::new()
  let http_writes = f7_add_write(
    http_app,
    @wb.int(),
    7,
    http=@wb.HttpBind::new(Post, "/write", success_status=200),
    mcp=@wb.McpBind::named("local_write"),
  )
  let mcp_writes = f7_add_write(
    mcp_app,
    @wb.map(@wb.string()),
    Map([("receipt", "mcp")]),
    mcp=@wb.McpBind::named("external_write"),
  )
  (http_app, mcp_app, http_writes, mcp_writes)
}

///|
async fn f7_check_external_replay(mcp_first : Bool) -> Unit {
  let (app, target, http_writes, mcp_writes) = f7_external_apps()
  let router = f7_replay_router(
    app,
    target,
    @wb.RuntimeDeps::new(
      idempotency=@wb.MemoryIdempotencyStore::new(now_ms=@async.now),
    ),
    @wb.RuntimeDeps::new(
      idempotency=@wb.MemoryIdempotencyStore::new(now_ms=@async.now),
    ),
  )
  assert_eq(router.verify(strict=true), [])
  let mcp_output : Json = { "receipt": "mcp" }
  for via_mcp in [mcp_first, !mcp_first, mcp_first, !mcp_first] {
    let result = f7_replay_call(router, via_mcp, 1, tool="external_write")
    if via_mcp {
      f7_assert_tool_replay(result, mcp_output, mcp_output)
    } else {
      assert_eq(result, 7)
    }
  }
  let conflict = f7_replay_call(router, false, 2, status=409)
  assert_true(conflict is { "code": "idempotency.digest_mismatch", .. })
  let result = f7_replay_call(router, true, 2, tool="external_write")
  assert_true(
    result
    is {
      "isError": true,
      "_meta": {
        "webbit_fault": { "code": "idempotency.digest_mismatch", .. },
        ..
      },
      ..
    },
  )
  assert_eq((http_writes.val, mcp_writes.val), (1, 1))
  f7_assert_discovery(router, "external_write", false)
}

///|
async test "F7 external MCP preserves its replay shape after HTTP writes first" {
  f7_check_external_replay(false)
}

///|
async test "F7 HTTP preserves its replay shape after external MCP writes first" {
  f7_check_external_replay(true)
}

///|
async test "F7 external MCP with a directly shared store fails verify and bind" {
  let (app, target, _, _) = f7_external_apps()
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let router = f7_replay_router(
    app,
    target,
    @wb.RuntimeDeps::new(idempotency=store as &@wb.IdempotencyStore),
    @wb.RuntimeDeps::new(idempotency=store as &@wb.IdempotencyStore),
  )
  let verified = router.verify(strict=true).map(issue => issue.code)
  let rejected = try {
    let server = @runtime.NativeHttpServer::bind(router, (), addr="127.0.0.1:0")
    server.close()
    []
  } catch {
    @runtime.RuntimeError::StartupVerifyFailed(issues) =>
      issues.map(issue => issue.code)
    err => raise err
  }
  let expected = ["verify.shared_replay_store"]
  assert_eq((verified, rejected), (expected, expected))
}
