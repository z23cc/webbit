///|
fn m22_replay_spec(
  replay? : @wb.ReplayPolicy,
  effect~ : @wb.Effect = Mutating,
  idempotent~ : Bool = false,
  http? : @wb.HttpBind,
  mcp? : @wb.McpBind,
) -> @wb.OpSpec[Int32, Int32, @wb.PolicyError] {
  @wb.OpSpec::new(
    name="write",
    summary="Apply a quantity",
    effect~,
    idempotent~,
    replay?,
    input=@wb.object(b => {
      let qty = b.req("qty", @wb.int(min=1), v => v)
      r => r.get(qty)
    }),
    output=@wb.int(),
    http?,
    mcp?,
    input_samples=[1],
    output_samples=[7],
  )
}

///|
fn m22_replay_app(
  spec : @wb.OpSpec[Int32, Int32, @wb.PolicyError],
) -> (@wb.App[Unit], Ref[Int32]) {
  let app = @wb.App::new()
  let writes = Ref(0)
  app.add(
    @wb.bind(spec, @wb.Policy::require_scopes([]), (_, _) => {
      writes.val += 1
      7
    }),
  )
  (app, writes)
}

///|
async test "M22 typed calls require a nonblank replay key only when declared" {
  let required = m22_replay_spec(replay=Required, idempotent=true)
  let (app, writes) = m22_replay_app(required)
  let principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="editor", tenant="example"),
  )
  let deps = @wb.RuntimeDeps::new(
    idempotency=@wb.MemoryIdempotencyStore::new(now_ms=@async.now),
  )
  for
    req in [
      @wb.RequestMeta::default(),
      @wb.RequestMeta::new(replay_key=" \t "),
      @wb.RequestMeta::new(replay_key="\u{3000}"),
      @wb.RequestMeta::new(replay_key="\u{00A0}"),
      @wb.RequestMeta::new(replay_key=" \t\u{3000}\u{00A0}\n"),
    ] {
    let result = app.call(required, (), 1, principal~, deps~, req~)
    guard result is Err(fault) else { fail("expected replay key rejection") }
    assert_eq(
      (fault.http_status(), fault.code),
      (422, "idempotency.key_required"),
    )
    assert_eq(writes.val, 0)
  }

  let req = @wb.RequestMeta::new(replay_key="写入")
  for _ in 0..<2 {
    let result = app.call(required, (), 1, principal~, deps~, req~)
    guard result is Ok(output) else {
      fail("expected a successful Unicode key call")
    }
    assert_eq(output, 7)
  }
  assert_eq(writes.val, 1)

  let optional = m22_replay_spec(idempotent=true)
  let (app, writes) = m22_replay_app(optional)
  let result = app.call(optional, (), 1, principal~)
  guard result is Ok(output) else {
    fail("expected a successful Optional call")
  }
  assert_eq((output, writes.val), (7, 1))
}

///|
async test "M22 authenticated HTTP and MCP require a key and share replay" {
  let spec = m22_replay_spec(
    replay=Required,
    http=@wb.HttpBind::new(Post, "/write", success_status=200),
    mcp=@wb.McpBind::named("local_write"),
  )
  let (app, writes) = m22_replay_app(spec)
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(
    idempotency=@wb.MemoryIdempotencyStore::new(now_ms=@async.now),
    trace~,
  )
  let router = f7_replay_router(app, app, deps, @wb.RuntimeDeps::new())
  assert_eq(router.verify(strict=true), [])

  let http = router.handle(
    (),
    @wb.HttpRequest::json(Post, "/write", { "qty": 1 }),
  )
  let body = http.body_text().unwrap()
  assert_eq(http.status, 422, msg=body)
  assert_true(
    @json.parse(body) is { "code": "idempotency.key_required", .. },
    msg=body,
  )
  let mcp = router.handle(
    (),
    @wb.HttpRequest::json(Post, "/mcp", {
      "jsonrpc": "2.0",
      "id": 1,
      "method": "tools/call",
      "params": { "name": "local_write", "arguments": { "qty": 1 } },
    }),
  )
  assert_eq(mcp.status, 200)
  let fault = tool_failure_view(mcp.body_text().unwrap())
  assert_eq((fault.status, fault.code), (422, "idempotency.key_required"))
  assert_eq(writes.val, 0)

  let trace_start = trace.events.length()
  assert_eq(f7_replay_call(router, false, 1), 7)
  let result = f7_replay_call(router, true, 1)
  f7_assert_tool_replay(result, { "value": 7 }, 7)
  assert_eq(writes.val, 1)
  assert_eq(trace.events.length(), trace_start + 2)
  assert_eq(
    [trace.events[trace_start].replayed, trace.events[trace_start + 1].replayed],
    [false, true],
  )
}

///|
test "M22 App verify checks the declaration without requiring host deps" {
  let (invalid, _) = m22_replay_app(
    m22_replay_spec(replay=Required, effect=ReadOnly),
  )
  assert_eq(invalid.verify(strict=true).map(issue => issue.code), [
    "verify.invalid_replay_policy",
  ])

  let (internal, _) = m22_replay_app(m22_replay_spec(replay=Required))
  assert_eq(internal.verify(strict=true), [])
  assert_eq(@wb.Router::new(internal).verify(strict=true), [])
  assert_eq(@wb.McpServer::new(internal).verify(), [])
}

///|
test "M22 HTTP verifies store and authenticator for Required writes" {
  let (app, _) = m22_replay_app(
    m22_replay_spec(replay=Required, http=@wb.HttpBind::new(Post, "/write")),
  )
  assert_eq(app.verify(strict=true), [])
  assert_eq(@wb.McpServer::new(app).verify(), [])
  let router = @wb.Router::new(app, authenticator=F7ReplayActor::{ })
  assert_eq(router.verify(strict=true).map(issue => issue.code), [
    "verify.replay_store_required",
  ])

  let deps = @wb.RuntimeDeps::new(
    idempotency=@wb.MemoryIdempotencyStore::new(now_ms=@async.now),
  )
  let config = @wb.RouterConfig::new(deps~)
  let no_auth = @wb.Router::new(app, config~)
  assert_eq(no_auth.verify(strict=true).map(issue => issue.code), [
    "verify.replay_auth_required",
  ])
  let ready = @wb.Router::new(app, config~, authenticator=F7ReplayActor::{ })
  assert_eq(ready.verify(strict=true), [])
}

///|
test "M22 mounted MCP verifies against the effective host deps" {
  let (app, _) = m22_replay_app(
    m22_replay_spec(replay=Required, mcp=@wb.McpBind::named("local_write")),
  )
  let empty : @wb.App[Unit] = @wb.App::new()
  let no_store = @wb.RuntimeDeps::new()
  let with_store = @wb.RuntimeDeps::new(
    idempotency=@wb.MemoryIdempotencyStore::new(now_ms=@async.now),
  )
  let missing = ["verify.replay_store_required"]

  assert_eq(app.verify(strict=true), [])
  assert_eq(@wb.Router::new(app).verify(strict=true), [])
  assert_eq(@wb.McpServer::new(app).verify().map(issue => issue.code), missing)
  let ready_mcp = @wb.McpServer::new(
    app,
    config=@wb.McpConfig::new(deps=with_store),
  )
  assert_eq(ready_mcp.verify(), [])

  let local_ready = f7_replay_router(app, app, with_store, no_store)
  let local_missing = f7_replay_router(app, app, no_store, with_store)
  assert_eq(local_ready.verify(strict=true), [])
  assert_eq(local_missing.verify(strict=true).map(issue => issue.code), missing)

  let unmounted = f7_replay_router(app, empty, no_store, no_store)
  let external_ready = f7_replay_router(empty, app, no_store, with_store)
  let external_missing = f7_replay_router(empty, app, with_store, no_store)
  assert_eq(unmounted.verify(strict=true), [])
  assert_eq(external_ready.verify(strict=true), [])
  assert_eq(
    external_missing.verify(strict=true).map(issue => issue.code),
    missing,
  )
}

///|
async test "M22 App.call rejects a replay policy mismatch before writing" {
  let bound = m22_replay_spec(replay=Optional)
  let (app, writes) = m22_replay_app(bound)
  let required = m22_replay_spec(replay=Required)
  let principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="editor", tenant="example"),
  )
  let result = app.call(required, (), 1, principal~)
  guard result is Err(fault) else { fail("expected spec mismatch") }
  assert_eq(fault.code, "internal.spec_mismatch")
  assert_eq(writes.val, 0)
}

///|
test "M22 App verify rejects Required replay with Public access" {
  let app : @wb.App[Unit] = @wb.App::new()
  let spec = m22_replay_spec(replay=Required)
  app.add(@wb.bind(spec, @wb.Policy::public_unit(), (_, _) => 7))
  assert_eq(app.verify(strict=true).map(issue => issue.code), [
    "verify.invalid_replay_policy",
  ])
}

///|
async fn m23_assert_spec_mismatch(
  bound : @wb.OpSpec[Int32, Int32, @wb.PolicyError],
  mismatch : @wb.OpSpec[Int32, Int32, @wb.PolicyError],
) -> Unit {
  let (app, writes) = m22_replay_app(bound)
  let h = @tk.TestHarness::new(app)
  assert_eq(app.verify(strict=true), [])
  let principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="editor", tenant="example"),
  )
  let replay_key = "m23"
  let req = @wb.RequestMeta::new(replay_key~)
  guard app.call(mismatch, (), 2, principal~, deps=h.deps, req~) is Err(fault) else {
    fail("expected App.call to reject the mismatched spec")
  }
  assert_eq(fault.code, "internal.spec_mismatch")
  let result = h.call(mismatch, (), 2, principal~, replay_key~)
  assert_eq((result, writes.val, h.trace.events.length()), (Fault(fault), 0, 0))

  assert_eq(h.call(bound, (), 1, principal~, replay_key~), Ok(7))
  assert_eq(
    (writes.val, h.trace.events.map(event => event.replayed)),
    (1, [false]),
  )
}

///|
async test "M23 harness rejects a replay policy mismatch before writing" {
  let required = m22_replay_spec(replay=Required)
  let optional = m22_replay_spec(replay=Optional)
  m23_assert_spec_mismatch(required, optional)
  m23_assert_spec_mismatch(optional, required)
}

///|
async test "M23 harness rejects an input schema mismatch before writing" {
  let bound = m22_replay_spec(replay=Required)
  let mismatch = @wb.OpSpec::new(
    name=bound.name,
    summary=bound.summary,
    effect=bound.effect,
    replay=bound.replay,
    input=@wb.object(b => {
      let qty = b.req("qty", @wb.int(min=2), v => v)
      r => r.get(qty)
    }),
    output=bound.output,
  )
  m23_assert_spec_mismatch(bound, mismatch)
}

///|
async test "M23 harness rejects an output schema mismatch before writing" {
  let bound = m22_replay_spec(replay=Required)
  let mismatch = @wb.OpSpec::new(
    name=bound.name,
    summary=bound.summary,
    effect=bound.effect,
    replay=bound.replay,
    input=bound.input,
    output=@wb.int(min=8),
  )
  m23_assert_spec_mismatch(bound, mismatch)
}

///|
async test "M23 harness requires a replay key and replays a matching required call" {
  let spec = m22_replay_spec(replay=Required)
  let (app, writes) = m22_replay_app(spec)
  let h = @tk.TestHarness::new(app)
  assert_eq(app.verify(strict=true), [])
  let principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="editor", tenant="example"),
  )
  guard h.call(spec, (), 1, principal~) is Fault(fault) else {
    fail("expected a missing replay key fault")
  }
  assert_eq((fault.code, writes.val), ("idempotency.key_required", 0))

  let trace_start = h.trace.events.length()
  for _ in 0..<2 {
    assert_eq(h.call(spec, (), 1, principal~, replay_key="m23"), Ok(7))
  }
  assert_eq((writes.val, h.trace.events.length()), (1, trace_start + 2))
  assert_eq(h.trace.events[trace_start].replayed, false)
  assert_eq(h.trace.events[trace_start + 1].replayed, true)
}
