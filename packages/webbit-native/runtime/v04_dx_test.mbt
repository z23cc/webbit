///|
#derive(Debug, Eq)
struct DxInput {
  id : String
  mode : String
}

///|
#derive(Debug, Eq)
struct DxOutput {
  id : String
  writes : Int32
}

///|
#derive(Debug, Eq)
suberror DxError {
  RemoteUncertain
  Rejected
}

///|
impl @wb.IntoFault for DxError with fn fault(self) {
  match self {
    RemoteUncertain =>
      @wb.Fault::outcome_unknown(
        code="dx.remote_uncertain",
        message="upstream write timed out after possible commit",
        suggested_ops=["dx_get"],
      )
    Rejected =>
      @wb.Fault::conflict(
        code="dx.rejected",
        message="rejected before commit",
        hint="Inspect state via dx_get.",
        suggested_ops=["dx_get"],
      )
  }
}

///|
fn dx_get_spec() -> @wb.OpSpec[Unit, DxOutput, DxError] {
  @wb.OpSpec::new(
    name="dx_get",
    toolset="dx",
    summary="Inspect current dx state",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=@wb.record(id => writes => DxOutput::{ id, writes, }, b => {
      b
      .req("id", @wb.string(min_len=1), v => v.id)
      .req("writes", @wb.int(min=0), v => v.writes)
    }),
    http=@wb.HttpBind::new(Get, "/dx/state"),
    mcp=@wb.McpBind::default(),
    input_samples=[()],
    output_samples=[{ id: "item-1", writes: 1, }],
    error_samples=[DxError::Rejected],
  )
}

///|
fn dx_write_spec(
  name~ : String = "dx_write",
  path~ : String = "/dx/{id}/write",
  reconcile_ops~ : Array[String] = [],
) -> @wb.OpSpec[DxInput, DxOutput, DxError] {
  @wb.OpSpec::new(
    name~,
    toolset="dx",
    summary="Execute a keyed write",
    effect=Mutating,
    idempotent=false,
    replay=Required,
    input=@wb.record(id => mode => DxInput::{ id, mode, }, b => {
      b
      .req("id", @wb.string(min_len=1), v => v.id)
      .req("mode", @wb.string(min_len=1), v => v.mode)
    }),
    output=@wb.record(id => writes => DxOutput::{ id, writes, }, b => {
      b
      .req("id", @wb.string(min_len=1), v => v.id)
      .req("writes", @wb.int(min=0), v => v.writes)
    }),
    http=@wb.HttpBind::new(Post, path),
    mcp=@wb.McpBind::default(),
    input_samples=[{ id: "item-1", mode: "ok", }],
    output_samples=[{ id: "item-1", writes: 1, }],
    error_samples=[RemoteUncertain, Rejected],
    reconcile_ops~,
  )
}

///|
struct DxEnv {
  mut writes : Int32
}

///|
struct DxAuth {
  identity : @wb.Identity
}

///|
impl @wb.Authenticator for DxAuth with fn authenticate(self, _) {
  Authenticated(self.identity, via=Bearer)
}

///|
struct CountingStore {
  inner : &@wb.IdempotencyStore
  mut begin_calls : Int32
  mut complete_calls : Int32
  mut abandon_calls : Int32
  mut fail_complete : Bool
}

///|
fn CountingStore::new(clock : @tk.VirtualClock) -> CountingStore {
  {
    inner: clock.idempotency_store() as &@wb.IdempotencyStore,
    begin_calls: 0,
    complete_calls: 0,
    abandon_calls: 0,
    fail_complete: false,
  }
}

///|
suberror CountingStoreError {
  CompleteFailed
}

///|
impl @wb.IdempotencyStore for CountingStore with fn begin(
  self,
  scope,
  digest,
  ttl_ms,
) {
  self.begin_calls += 1
  self.inner.begin(scope, digest, ttl_ms)
}

///|
impl @wb.IdempotencyStore for CountingStore with fn complete(
  self,
  lease,
  stored,
) {
  self.complete_calls += 1
  if self.fail_complete {
    raise CompleteFailed
  }
  self.inner.complete(lease, stored)
}

///|
impl @wb.IdempotencyStore for CountingStore with fn abort(self, lease) {
  self.inner.abort(lease)
}

///|
impl @wb.IdempotencyStore for CountingStore with fn abandon(self, lease) {
  self.abandon_calls += 1
  self.inner.abandon(lease)
}

///|
impl @wb.IdempotencyStore for CountingStore with fn replay_namespace(self) {
  self.inner.replay_namespace()
}

///|
async test "v0.4 TestHarness accepts custom IdempotencyStore for three-transport parity and reconcile_ops inheritance" {
  let clock = @tk.VirtualClock::new(start_ms=10_000L)
  let custom_store = CountingStore::new(clock)

  // Custom store itself passes conformance suite.
  assert_eq(
    @tk.check_idempotency_store_conformance(
      custom_store as &@wb.IdempotencyStore,
      advance_ms=ms => clock.advance(ms),
    ),
    None,
  )
  let before_begins = custom_store.begin_calls
  let before_completes = custom_store.complete_calls
  let before_abandons = custom_store.abandon_calls

  let app : @wb.App[DxEnv] = @wb.App::new()
  let read_policy = @wb.Policy::authenticated(scopes=["dx:read"], grant=(env, _) =>
    env)
  let write_policy = @wb.Policy::authenticated(scopes=["dx:write"], grant=(
    env,
    _,
  ) => env)
  let get_spec = dx_get_spec()
  // Omit explicit reconcile_ops: must auto-inherit ["dx_get"] from RemoteUncertain sample!
  let auto_spec = dx_write_spec(name="dx_write_auto", path="/dx/{id}/auto")
  // Explicit reconcile_ops=["dx_get"]
  let explicit_spec = dx_write_spec(
    name="dx_write_explicit",
    path="/dx/{id}/explicit",
    reconcile_ops=["dx_get"],
  )

  app.add(
    @wb.bind(get_spec, read_policy, (env, _) => {
      id: "item-1",
      writes: env.writes,
    }),
  )
  let write_handler : async (DxEnv, DxInput) -> DxOutput raise DxError = (
    env,
    input,
  ) => {
    if input.mode == "uncertain" {
      raise RemoteUncertain
    }
    env.writes += 1
    { id: input.id, writes: env.writes, }
  }
  app.add(@wb.bind(auto_spec, write_policy, write_handler))
  app.add(@wb.bind(explicit_spec, write_policy, write_handler))

  let identity = @wb.Identity::new(subject="agent", tenant="acme", scopes=[
    "dx:read", "dx:write",
  ])
  let h = @tk.TestHarness::new(
    app,
    authenticator=({ identity, } : DxAuth) as &@wb.Authenticator,
    idempotency=custom_store as &@wb.IdempotencyStore,
  )
  assert_eq(h.verify(strict=true), [])

  // 1. Three-transport replay parity runs through the custom store!
  let env : DxEnv = { writes: 0, }
  let parity = @tk.check_three_transport_replay_parity(
    h,
    auto_spec,
    env,
    { id: "item-1", mode: "ok", },
    http_headers=[],
    stdio_identity=identity,
    replay_key="custom-store-key-1",
    get_mutations=e => e.writes,
  )
  assert_eq(parity, Ok({ id: "item-1", writes: 1, }))
  assert_true(custom_store.begin_calls >= before_begins + 3)
  assert_eq(custom_store.complete_calls, before_completes + 1)

  // 2. Auto-inherited reconcile_ops propagates to idempotency.outcome_unknown on retry!
  let uncertain_input : DxInput = { id: "item-1", mode: "uncertain", }
  let first = h.http_call(
    auto_spec,
    env,
    uncertain_input,
    replay_key="uncertain-auto-1",
  )
  assert_eq(
    first.fault_view().map(fv => (fv.code, fv.suggested_ops)),
    Some(("dx.remote_uncertain", ["dx_get"])),
  )
  assert_eq(custom_store.abandon_calls, before_abandons + 1)
  let retry_http = h.http_call(
    auto_spec,
    env,
    uncertain_input,
    replay_key="uncertain-auto-1",
  )
  assert_eq(
    retry_http.fault_view().map(fv => (fv.status, fv.code, fv.suggested_ops)),
    Some((409, "idempotency.outcome_unknown", ["dx_get"])),
  )
  let retry_mcp = h.mcp_http_call(
    auto_spec,
    env,
    uncertain_input,
    replay_key="uncertain-auto-1",
  )
  assert_eq(
    retry_mcp.fault_view().map(fv => (fv.status, fv.code, fv.suggested_ops)),
    Some((409, "idempotency.outcome_unknown", ["dx_get"])),
  )

  // 3. Explicit reconcile_ops propagates to idempotency.settle_failed too!
  custom_store.fail_complete = true
  let settle_fail = h.http_call(
    explicit_spec,
    env,
    { id: "item-1", mode: "ok", },
    replay_key="settle-fail-1",
  )
  custom_store.fail_complete = false
  assert_eq(
    settle_fail.fault_view().map(fv => (fv.status, fv.code, fv.suggested_ops)),
    Some((500, "idempotency.settle_failed", ["dx_get"])),
  )
}

///|
test "v0.4 verify catches unregistered op in reconcile_ops" {
  let app : @wb.App[DxEnv] = @wb.App::new()
  let write_policy = @wb.Policy::authenticated(scopes=["dx:write"], grant=(
    env,
    _,
  ) => env)
  let bad_spec = dx_write_spec(name="dx_write_bad", path="/dx/{id}/bad", reconcile_ops=[
    "nonexistent_lookup",
  ])
  app.add(
    @wb.bind(bad_spec, write_policy, (env, input) => {
      env.writes += 1
      { id: input.id, writes: env.writes, }
    }),
  )
  let issues = app.verify(strict=true)
  assert_true(issues.iter().any(i => i.code == "verify.unknown_reconcile_op"))
}

///|
#derive(Debug, Eq)
suberror DxGraceError {
  GraceFail
}

///|
impl @wb.IntoFault for DxGraceError with fn fault(self) {
  match self {
    GraceFail =>
      @wb.Fault::internal("grace fail", hint="Retry after server restarts.")
  }
}

///|
async test "v0.4 NativeHttpServer::serve_graceful drains in-flight request on cancellation and runs on_shutdown" {
  let app : @wb.App[Unit] = @wb.App::new()
  let slow_started = Ref(false)
  app.add(
    @wb.bind(
      @wb.OpSpec::new(
        name="grace_slow",
        toolset="grace",
        summary="Slow read finishing inside shutdown grace window",
        effect=ReadOnly,
        idempotent=true,
        input=@wb.empty_object(),
        output=@wb.string(min_len=1),
        http=@wb.HttpBind::new(Get, "/grace-slow"),
        mcp=@wb.McpBind::default(),
        input_samples=[()],
        output_samples=["drained"],
        error_samples=[DxGraceError::GraceFail],
      ),
      @wb.Policy::public_unit(),
      (_, _) => {
        slow_started.val = true
        @async.sleep(120)
        "drained"
      },
    ),
  )
  let router = @wb.Router::new(app)
  let obs = @runtime.MemoryRuntimeObserver::new()
  let server = @runtime.NativeHttpServer::bind(
    router,
    (),
    addr="127.0.0.1:0",
    config=@runtime.HttpServerConfig::new(
      shutdown_grace_ms=1_500,
      observer=obs as &@runtime.RuntimeObserver,
    ),
  )
  let port = server.port()
  let on_shutdown_calls = Ref(0)

  @async.with_task_group(group => {
    let srv_task = group.spawn(() => {
      server.serve_graceful(on_shutdown=() => on_shutdown_calls.val += 1)
    })
    let req_task = group.spawn(() => {
      @ahttp.get("http://127.0.0.1:\{port}/grace-slow")
    })
    // Wait until the handler has entered so cancellation hits mid-request.
    for _ in 0..<50 {
      if slow_started.val {
        break
      }
      @async.sleep(10)
    }
    assert_true(slow_started.val)
    // Simulate SIGINT / SIGTERM / parent cancellation of the server task.
    srv_task.cancel()
    let (resp, _) = req_task.wait()
    assert_eq(resp.code, 200)
  })

  assert_eq(on_shutdown_calls.val, 1)
  assert_true(
    obs.events.iter().any(e => e is HttpShutdownStarted(grace_ms=1_500)),
  )
  assert_true(
    obs.events.iter().any(e => e is HttpShutdownCompleted(forced=false)),
  )
}

///|
async test "v0.4 NativeHttpServer::serve_graceful enforces forced drain after grace timeout and still runs on_shutdown" {
  let app : @wb.App[Unit] = @wb.App::new()
  let stuck_started = Ref(false)
  app.add(
    @wb.bind(
      @wb.OpSpec::new(
        name="grace_stuck",
        toolset="grace",
        summary="Stuck read exceeding shutdown grace window",
        effect=ReadOnly,
        idempotent=true,
        input=@wb.empty_object(),
        output=@wb.string(min_len=1),
        http=@wb.HttpBind::new(Get, "/grace-stuck"),
        mcp=@wb.McpBind::default(),
        input_samples=[()],
        output_samples=["done"],
        error_samples=[DxGraceError::GraceFail],
      ),
      @wb.Policy::public_unit(),
      (_, _) => {
        stuck_started.val = true
        @async.sleep(5_000)
        "done"
      },
    ),
  )
  let router = @wb.Router::new(app)
  let obs = @runtime.MemoryRuntimeObserver::new()
  let server = @runtime.NativeHttpServer::bind(
    router,
    (),
    addr="127.0.0.1:0",
    config=@runtime.HttpServerConfig::new(
      shutdown_grace_ms=80,
      observer=obs as &@runtime.RuntimeObserver,
    ),
  )
  let port = server.port()
  let on_shutdown_calls = Ref(0)

  @async.with_task_group(group => {
    let srv_task = group.spawn(() => {
      server.serve_graceful(on_shutdown=() => on_shutdown_calls.val += 1)
    })
    let req_task = group.spawn(allow_failure=true, () => {
      @ahttp.get("http://127.0.0.1:\{port}/grace-stuck")
    })
    for _ in 0..<50 {
      if stuck_started.val {
        break
      }
      @async.sleep(10)
    }
    assert_true(stuck_started.val)
    srv_task.cancel()
    req_task.cancel()
  })

  assert_eq(on_shutdown_calls.val, 1)
  assert_true(obs.events.iter().any(e => e is HttpShutdownStarted(grace_ms=80)))
  assert_true(
    obs.events.iter().any(e => e is HttpShutdownCompleted(forced=true)),
  )
}
