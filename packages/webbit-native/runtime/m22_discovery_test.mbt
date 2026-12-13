///|
struct M22DiscoveryEditor {}

///|
impl @wb.Authenticator for M22DiscoveryEditor with fn authenticate(_, _) {
  Authenticated(
    @wb.Identity::new(subject="editor", tenant="acme", scopes=[
      "issues:read", "issues:write",
    ]),
    via=Bearer,
  )
}

///|
fn m22_discovery_deps(store : Bool, replay_ttl_ms : Int32) -> @wb.RuntimeDeps {
  let idempotency : &@wb.IdempotencyStore? = if store {
    Some(@wb.MemoryIdempotencyStore::new(now_ms=@async.now))
  } else {
    None
  }
  @wb.RuntimeDeps::new(idempotency?, replay_ttl_ms~)
}

///|
fn[Env] m22_discovery_router(
  app : @wb.App[Env],
  deps : @wb.RuntimeDeps,
  exposure : @wb.ExposureMode,
  authenticator? : &@wb.Authenticator,
) -> @wb.Router[Env] {
  // Invert store availability and use a different TTL to detect MCP config leaking into the mount.
  let mcp = @wb.McpServer::new(
    app,
    config=@wb.McpConfig::new(
      exposure~,
      deps=m22_discovery_deps(deps.idempotency is None, 9_000),
    ),
  )
  @wb.Router::new(
    app,
    authenticator?,
    config=@wb.RouterConfig::new(deps~, mcp_mount=mcp.http_mount()),
  )
}

///|
async fn[Env] m22_discovery_rpc(
  router : @wb.Router[Env],
  env : Env,
  request : Json,
) -> Json {
  let reply = router.handle(env, @wb.HttpRequest::json(Post, "/mcp", request))
  let body = reply.body_text().unwrap()
  assert_eq(reply.status, 200, msg=body)
  f6_rpc_result(@json.parse(body))
}

///|
fn m22_assert_replay(
  replay : Json,
  key : String,
  required : Bool,
  effective_ttl : Int32?,
) -> Unit raise {
  assert_eq(f4_json_field(replay, "required"), Json::boolean(required), msg=key)
  assert_eq(
    f4_json_field(replay, "available"),
    Json::boolean(effective_ttl is Some(_)),
    msg=key,
  )
  if effective_ttl is Some(ttl) {
    assert_eq(f4_json_field(replay, "key"), Json::string(key))
    assert_eq(f4_json_field(replay, "ttl_ms"), Json::number(ttl.to_double()))
  } else {
    assert_false(replay is { "key": _, .. }, msg=replay.stringify())
    assert_false(replay is { "ttl_ms": _, .. }, msg=replay.stringify())
  }
}

///|
fn m22_idempotency_headers(op : Json) -> Array[Json] {
  if op is { "parameters": Array(params), .. } {
    params.filter(param => {
      param is { "in": "header", "name": "Idempotency-Key", .. }
    })
  } else {
    []
  }
}

///|
async fn[Env] m22_check_discovery(
  direct : @wb.Router[Env],
  progressive : @wb.Router[Env],
  env : Env,
  write : (String, @wb.HttpMethod, String),
  effective_ttl : Int32?,
  required~ : Bool = false,
  check_issues_read~ : Bool = false,
) -> Unit {
  let (name, verb, path) = write
  let http_key = "Idempotency-Key"
  let direct_key = "params._meta.idempotencyKey"
  let progressive_key = "arguments.idempotency_key"
  let response = direct.handle(env, @wb.HttpRequest::new(Get, "/openapi.json"))
  assert_eq(response.status, 200)
  let openapi = @json.parse(response.body_text().unwrap())
  let op = f4_operation(openapi, verb, path)
  m22_assert_replay(
    f4_json_field(op, "x-webbit-replay"),
    http_key,
    required,
    effective_ttl,
  )
  let headers = m22_idempotency_headers(op)
  assert_eq(headers.length(), if effective_ttl is Some(_) { 1 } else { 0 })

  let llms = direct.handle(env, @wb.HttpRequest::new(Get, "/llms.txt"))
  assert_eq(llms.status, 200)
  let markdown = llms.body_text().unwrap()
  if effective_ttl is Some(_) {
    assert_true(markdown.contains(http_key), msg=markdown)
  }

  let listing = m22_discovery_rpc(direct, env, f6_rpc("tools/list", {}))
  guard listing is { "tools": Array(tools), .. } else {
    fail(listing.stringify())
  }
  let tool = f6_named(tools, "name", name)
  let meta = f4_json_field(tool, "_meta")
  m22_assert_replay(
    f4_json_field(meta, "webbit_replay"),
    direct_key,
    required,
    effective_ttl,
  )
  if effective_ttl is Some(_) {
    guard tool is { "description": String(description), .. } else {
      fail(tool.stringify())
    }
    assert_true(description.contains(direct_key), msg=description)
  }

  let description = m22_discovery_rpc(
    progressive,
    env,
    f6_call("webbit_describe_op", {}),
  )
  guard description
    is { "structuredContent": { "operations": Array(operations), .. }, .. } else {
    fail(description.stringify())
  }
  let described = f6_named(operations, "tool_name", name)
  m22_assert_replay(
    f4_json_field(described, "replay"),
    progressive_key,
    required,
    effective_ttl,
  )

  if check_issues_read {
    let read_op = f4_operation(openapi, Get, "/issues")
    assert_false(read_op is { "x-webbit-replay": _, .. })
    assert_eq(m22_idempotency_headers(read_op), [])
    let read_tool = f6_named(tools, "name", "issues_list")
    assert_false(read_tool is { "_meta": { "webbit_replay": _, .. }, .. })
    guard read_tool is { "description": String(read_description), .. } else {
      fail(read_tool.stringify())
    }
    assert_false(read_description.contains(direct_key))
    let read_described = f6_named(operations, "tool_name", "issues_list")
    assert_false(read_described is { "replay": _, .. })
  }
}

///|
async test "M22 Issues publishes optional replay only for writes and still accepts keyless writes" {
  let app = build_app()
  for store in [true, false] {
    let deps = m22_discovery_deps(store, 45_000)
    let direct = m22_discovery_router(app, deps, Direct, authenticator=M22DiscoveryEditor::{
    })
    let progressive = m22_discovery_router(
      app,
      deps,
      Progressive(threshold=0),
      authenticator=M22DiscoveryEditor::{ },
    )
    assert_eq(direct.verify(strict=true), [])
    assert_eq(progressive.verify(strict=true), [])
    let repo = FakeRepo::new()
    m22_check_discovery(
      direct,
      progressive,
      repo,
      ("issues_rename", Patch, "/issues/{id}"),
      if store {
        Some(45_000)
      } else {
        None
      },
      check_issues_read=true,
    )
    let reply = direct.handle(
      repo,
      @wb.HttpRequest::json(Patch, "/issues/ISS-1", { "title": "New title" }),
    )
    assert_eq(reply.status, 200, msg=reply.body_text().unwrap())
    assert_eq(repo.mutations, 1)
  }
}

///|
async test "M22 required replay discovery and same-App MCP calls use HTTP runtime deps" {
  let app : @wb.App[Unit] = @wb.App::new()
  let calls = Ref(0)
  let spec : @wb.OpSpec[Unit, Int32, @wb.PolicyError] = @wb.OpSpec::new(
    name="required_write",
    summary="Commit a write",
    effect=Mutating,
    replay=@wb.ReplayPolicy::Required,
    input=@wb.empty_object(),
    output=@wb.int(),
    http=@wb.HttpBind::new(Post, "/required"),
    mcp=@wb.McpBind::default(),
    input_samples=[()],
    output_samples=[1],
  )
  app.add(
    @wb.bind(spec, @wb.Policy::require_scopes(["issues:write"]), (_, _) => {
      calls.val += 1
      calls.val
    }),
  )
  assert_eq(app.verify(strict=true), [])
  for store in [true, false] {
    let deps = m22_discovery_deps(store, 42_000)
    let direct = m22_discovery_router(app, deps, Direct, authenticator=M22DiscoveryEditor::{
    })
    let progressive = m22_discovery_router(
      app,
      deps,
      Progressive(threshold=0),
      authenticator=M22DiscoveryEditor::{ },
    )
    m22_check_discovery(
      direct,
      progressive,
      (),
      ("required_write", Post, "/required"),
      if store {
        Some(42_000)
      } else {
        None
      },
      required=true,
    )
    if store {
      assert_eq(direct.verify(strict=true), [])
      assert_eq(progressive.verify(strict=true), [])
      let reply = direct.handle(
        (),
        @wb.HttpRequest::json(Post, "/required", {}, headers=[
          ("Idempotency-Key", "commit"),
        ]),
      )
      assert_eq(reply.status, 200, msg=reply.body_text().unwrap())
      assert_eq(@json.parse(reply.body_text().unwrap()), 1)
      let called = m22_discovery_rpc(
        direct,
        (),
        f6_rpc("tools/call", {
          "name": "required_write",
          "arguments": {},
          "_meta": { "idempotencyKey": "commit" },
        }),
      )
      f7_assert_tool_replay(called, { "value": 1 }, 1)
      let called_progressively = m22_discovery_rpc(
        progressive,
        (),
        f6_call("webbit_call_op", {
          "tool_name": "required_write",
          "arguments": {},
          "idempotency_key": "commit",
        }),
      )
      f7_assert_tool_replay(called_progressively, { "value": 1 }, 1)
      assert_eq(calls.val, 1)
    }
  }
}

///|
async test "M22 anonymous discovery with a store marks public write replay as unavailable" {
  let app : @wb.App[Unit] = @wb.App::new()
  let spec : @wb.OpSpec[Unit, Unit, @wb.PolicyError] = @wb.OpSpec::new(
    name="public_write",
    summary="Accept a public write",
    effect=Mutating,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    http=@wb.HttpBind::new(Post, "/public-write"),
    mcp=@wb.McpBind::default(),
    input_samples=[()],
    output_samples=[()],
  )
  app.add(@wb.bind(spec, @wb.Policy::public_unit(), (_, _) => ()))
  let deps = m22_discovery_deps(true, 45_000)
  let direct = m22_discovery_router(app, deps, Direct)
  let progressive = m22_discovery_router(app, deps, Progressive(threshold=0))
  assert_eq(direct.verify(strict=true), [])
  assert_eq(progressive.verify(strict=true), [])
  m22_check_discovery(
    direct,
    progressive,
    (),
    ("public_write", Post, "/public-write"),
    None,
  )
}
