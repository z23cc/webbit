///|
#derive(Debug, Eq)
struct ProjectWriteInput {
  project : String
  mode : String
}

///|
#derive(Debug, Eq)
struct ProjectWriteOutput {
  project : String
  writes : Int32
}

///|
#derive(Debug, Eq)
suberror ProjectWriteError {
  Rejected
  RemoteTimedOut
  InvalidProject
}

///|
impl @wb.IntoFault for ProjectWriteError with fn fault(self) {
  match self {
    Rejected =>
      @wb.Fault::conflict(
        code="project.rejected",
        message="business precondition rejected before commit",
        hint="Fix the input and retry.",
      )
    RemoteTimedOut =>
      @wb.Fault::outcome_unknown(
        code="project.remote_timeout",
        message="upstream write timed out with unknown outcome",
        suggested_ops=["projects_list"],
      )
    InvalidProject =>
      @wb.Fault::validation(
        [
          {
            pointer: "/project",
            code: "project.invalid",
            message: "project name is invalid",
          },
        ],
        code="project.invalid",
        message="project name is invalid",
        hint="List valid projects via projects_list.",
        suggested_ops=["projects_list"],
      )
  }
}

///|
fn projects_list_spec() -> @wb.OpSpec[
  Unit,
  ProjectWriteOutput,
  ProjectWriteError,
] {
  @wb.OpSpec::new(
    name="projects_list",
    toolset="projects",
    summary="List available projects",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=@wb.record(
      project => writes => ProjectWriteOutput::{ project, writes, },
      b => {
        b
        .req("project", @wb.string(min_len=1), v => v.project)
        .req("writes", @wb.int(min=0), v => v.writes)
      },
    ),
    http=@wb.HttpBind::new(Get, "/projects"),
    mcp=@wb.McpBind::default(),
    input_samples=[()],
    output_samples=[{ project: "proj-a", writes: 0, }],
    error_samples=[],
  )
}

///|
fn project_write_spec(
  name~ : String = "project_write",
  path~ : String = "/projects/{project}/write",
  replay~ : @wb.ReplayPolicy = Required,
) -> @wb.OpSpec[ProjectWriteInput, ProjectWriteOutput, ProjectWriteError] {
  @wb.OpSpec::new(
    name~,
    toolset="projects",
    summary="Write to a project",
    effect=Mutating,
    idempotent=false,
    replay~,
    input=@wb.record(project => mode => ProjectWriteInput::{ project, mode, }, b => {
      b
      .req("project", @wb.string(min_len=1), v => v.project)
      .req("mode", @wb.string(min_len=1), v => v.mode)
    }),
    output=@wb.record(
      project => writes => ProjectWriteOutput::{ project, writes, },
      b => {
        b
        .req("project", @wb.string(min_len=1), v => v.project)
        .req("writes", @wb.int(min=1), v => v.writes)
      },
    ),
    http=@wb.HttpBind::new(Post, path),
    mcp=@wb.McpBind::default(),
    input_samples=[{ project: "proj-a", mode: "ok", }],
    output_samples=[{ project: "proj-a", writes: 1, }],
    error_samples=[Rejected, RemoteTimedOut, InvalidProject],
  )
}

///|
/// Simulated single-writer database store holding an exclusive local write lock
/// from `begin` until `complete`, `abort`, or `abandon`.
struct LockingStore {
  inner : @wb.MemoryIdempotencyStore
  mut lock_holder : @wb.ReplayLease?
  mut aborts : Int32
  mut abandons : Int32
  mut abandon_saw_inactive : Bool
  mut fail_abandon : Bool
  mut fail_complete : Bool
  release_key_on_abandon : Bool
}

///|
fn LockingStore::new(
  now_ms~ : () -> Int64,
  release_key_on_abandon~ : Bool = false,
) -> LockingStore {
  {
    inner: @wb.MemoryIdempotencyStore::new(now_ms~),
    lock_holder: None,
    aborts: 0,
    abandons: 0,
    abandon_saw_inactive: true,
    fail_abandon: false,
    fail_complete: false,
    release_key_on_abandon,
  }
}

///|
impl @wb.IdempotencyStore for LockingStore with fn begin(
  self,
  scope,
  digest,
  ttl,
) {
  if self.lock_holder is Some(_) {
    fail("local DB write lock still held by previous lease")
  }
  let res = @wb.IdempotencyStore::begin(self.inner, scope, digest, ttl)
  if res is Claimed(lease) {
    self.lock_holder = Some(lease)
  }
  res
}

///|
impl @wb.IdempotencyStore for LockingStore with fn complete(self, lease, stored) {
  guard self.lock_holder is Some(held) && held == lease else {
    fail("complete called without matching write lock")
  }
  self.lock_holder = None
  if self.fail_complete {
    fail("simulated complete failure")
  }
  @wb.IdempotencyStore::complete(self.inner, lease, stored)
}

///|
impl @wb.IdempotencyStore for LockingStore with fn abort(self, lease) {
  self.aborts += 1
  if self.lock_holder is Some(held) && held == lease {
    self.lock_holder = None
  }
  @wb.IdempotencyStore::abort(self.inner, lease)
}

///|
impl @wb.IdempotencyStore for LockingStore with fn abandon(self, lease) {
  self.abandons += 1
  if lease.is_active() {
    self.abandon_saw_inactive = false
  }
  if self.lock_holder is Some(held) && held == lease {
    self.lock_holder = None
  }
  if self.fail_abandon {
    fail("simulated abandon cleanup error")
  }
  if self.release_key_on_abandon {
    @wb.IdempotencyStore::abort(self.inner, lease)
  }
}

///|
async test "v0.2 testkit store conformance passes on MemoryIdempotencyStore and LockingStore" {
  let clock1 = @tk.VirtualClock::new()
  let mem = clock1.idempotency_store()
  assert_eq(
    @tk.check_idempotency_store_conformance(mem as &@wb.IdempotencyStore, advance_ms=ms => {
      clock1.advance(ms)
    }),
    None,
  )

  let clock2 = @tk.VirtualClock::new()
  let conservative = LockingStore::new(now_ms=clock2.as_fn())
  assert_eq(
    @tk.check_idempotency_store_conformance(
      conservative as &@wb.IdempotencyStore,
      advance_ms=ms => clock2.advance(ms),
    ),
    None,
  )
  assert_true(conservative.lock_holder is None)
  assert_true(conservative.abandons >= 2)
  assert_true(conservative.abandon_saw_inactive)

  let clock3 = @tk.VirtualClock::new()
  let local_rollback = LockingStore::new(
    now_ms=clock3.as_fn(),
    release_key_on_abandon=true,
  )
  assert_eq(
    @tk.check_idempotency_store_conformance(
      local_rollback as &@wb.IdempotencyStore,
      advance_ms=ms => clock3.advance(ms),
      releases_on_local_rollback=true,
    ),
    None,
  )
  assert_true(local_rollback.lock_holder is None)
}

///|
async test "v0.2 suspending Required cancellation invokes abandon, frees DB lock, and prevents double write" {
  let clock = @tk.VirtualClock::new()
  let store = LockingStore::new(now_ms=clock.as_fn())
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(
    idempotency=store as &@wb.IdempotencyStore,
    trace=trace as &@wb.TraceSink,
  )
  let spec = project_write_spec()
  let mut writes = 0
  let app : @wb.App[Unit] = @wb.App::new()
  app.add(
    @wb.bind(
      projects_list_spec(),
      @wb.Policy::require_scopes(["projects:write"]),
      (_, _) => { project: "proj-a", writes, },
    ),
  )
  app.add(
    @wb.bind(spec, @wb.Policy::require_scopes(["projects:write"]), (_, input) => {
      writes += 1
      if input.mode == "hang" {
        @async.sleep(5_000)
      }
      { project: input.project, writes, }
    }),
  )
  assert_eq(app.verify(strict=true), [])
  let principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="alice", tenant="north", scopes=["projects:write"]),
  )

  // Writer 1 suspends inside handler and gets cancelled by timeout.
  let cancelled = @async.with_timeout_opt(25, () => {
    app.call(
      spec,
      (),
      { project: "proj-a", mode: "hang", },
      principal~,
      deps~,
      req=@wb.RequestMeta::new(replay_key="k-hang-1"),
    )
  })
  assert_true(cancelled is None)
  assert_eq(store.abandons, 1)
  assert_eq(store.aborts, 0)
  assert_true(store.abandon_saw_inactive)
  assert_true(store.lock_holder is None)

  // Writer 2 on another key immediately acquires the local DB lock and succeeds.
  let writer2 = app.call(
    spec,
    (),
    { project: "proj-b", mode: "ok", },
    principal~,
    deps~,
    req=@wb.RequestMeta::new(replay_key="k-ok-2"),
  )
  assert_true(writer2 is Ok(out) && out.project == "proj-b" && out.writes == 2)

  // Retrying Writer 1's key MUST return idempotency.outcome_unknown (zero double write).
  let retry1 = app.call(
    spec,
    (),
    { project: "proj-a", mode: "hang", },
    principal~,
    deps~,
    req=@wb.RequestMeta::new(replay_key="k-hang-1"),
  )
  assert_true(retry1 is Err(f) && f.code == "idempotency.outcome_unknown")
  assert_eq(writes, 2)
  assert_eq(trace.events[0].tenant, Some("north"))
}

///|
async test "v0.2 complete failure never calls abandon and abandon error preserves original fault" {
  let clock = @tk.VirtualClock::new()
  let store = LockingStore::new(now_ms=clock.as_fn())
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(
    idempotency=store as &@wb.IdempotencyStore,
    trace=trace as &@wb.TraceSink,
  )
  let spec = project_write_spec()
  let app : @wb.App[Unit] = @wb.App::new()
  app.add(
    @wb.bind(
      projects_list_spec(),
      @wb.Policy::require_scopes(["projects:write"]),
      (_, _) => { project: "proj-a", writes: 0, },
    ),
  )
  app.add(
    @wb.bind(spec, @wb.Policy::require_scopes(["projects:write"]), (_, input) => {
      if input.mode == "unknown" {
        raise RemoteTimedOut
      }
      { project: input.project, writes: 1, }
    }),
  )
  let principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="alice", tenant="north", scopes=["projects:write"]),
  )

  // 1. Entering complete and failing must NEVER invoke abandon or abort.
  store.fail_complete = true
  let settle_err = app.call(
    spec,
    (),
    { project: "proj-a", mode: "ok", },
    principal~,
    deps~,
    req=@wb.RequestMeta::new(replay_key="k-complete-fail"),
  )
  assert_true(settle_err is Err(f) && f.code == "idempotency.settle_failed")
  assert_eq(store.abandons, 0)
  assert_eq(store.aborts, 0)

  // 2. OutcomeUnknown with failing abandon preserves original fault and records cause_code.
  store.fail_complete = false
  store.fail_abandon = true
  let unk = app.call(
    spec,
    (),
    { project: "proj-a", mode: "unknown", },
    principal~,
    deps~,
    req=@wb.RequestMeta::new(replay_key="k-abandon-fail"),
  )
  assert_true(unk is Err(f) && f.code == "project.remote_timeout")
  assert_eq(store.abandons, 1)
  assert_eq(store.aborts, 0)
  let last = trace.events[trace.events.length() - 1]
  assert_eq(last.fault_code, Some("project.remote_timeout"))
  assert_eq(last.cause_code, Some("idempotency.abandon_failed"))
  assert_eq(last.tenant, Some("north"))
}

///|
struct ProjectAcl {
  allowed : Map[String, Bool]
  mut writes : Int32
}

///|
struct ProjectAuth {
  user : @wb.Identity
}

///|
impl @wb.Authenticator for ProjectAuth with fn authenticate(self, input) {
  match input.headers_all("authorization") {
    [] => Anonymous
    ["Bearer alice"] => Authenticated(self.user, via=Bearer)
    _ => Invalid(@wb.PolicyError::Unauthenticated("invalid token"))
  }
}

///|
async test "v0.2 bind authorize(C, I) blocks A/B resource-revoked replay across all transports" {
  let acl : ProjectAcl = {
    allowed: Map([("proj-a", true), ("proj-b", true)]),
    writes: 0,
  }
  let spec = project_write_spec()
  let app : @wb.App[ProjectAcl] = @wb.App::new()
  app.add(
    @wb.bind(
      projects_list_spec(),
      @wb.Policy::require_scopes(["projects:write"]),
      (_, _) => { project: "proj-a", writes: 0, },
    ),
  )
  app.add(
    @wb.bind(
      spec,
      @wb.Policy::authenticated(scopes=["projects:write"], grant=(env, p) => {
        (env, p)
      }),
      authorize=(cap, input) => {
        let (env, _) = cap
        if env.allowed.get(input.project) != Some(true) {
          raise @wb.PolicyError::Forbidden(
            "revoked access to project '\{input.project}'",
          )
        }
      },
      (cap, input) => {
        let (env, _) = cap
        if input.mode == "bad_validation" {
          raise InvalidProject
        }
        env.writes += 1
        { project: input.project, writes: env.writes, }
      },
    ),
  )

  let alice = @wb.Identity::new(subject="alice", tenant="acme", scopes=[
    "projects:write",
  ])
  let harness = @tk.TestHarness::new(
    app,
    authenticator=({ user: alice, } : ProjectAuth) as &@wb.Authenticator,
  )
  assert_eq(harness.verify(strict=true), [])

  let headers = [("Authorization", "Bearer alice")]
  let input_a : ProjectWriteInput = { project: "proj-a", mode: "ok", }

  // 1. Write to proj-a succeeds and caches receipt.
  let first = harness.http_call(
    spec,
    acl,
    input_a,
    headers~,
    replay_key="key-proj-a",
  )
  assert_true(first is Ok(200, out) && out.writes == 1)

  // 2. Revoke alice's access to proj-a while keeping scope projects:write and proj-b.
  acl.allowed["proj-a"] = false

  // 3. Replaying proj-a with the SAME key MUST be rejected with 403 across all 4 entry points!
  let app_replay = harness.call(
    spec,
    acl,
    input_a,
    principal=@wb.Principal::from_bearer(alice),
    replay_key="key-proj-a",
  )
  assert_true(app_replay.fault_view() is Some(fv) && fv.status == 403)

  let http_replay = harness.http_call(
    spec,
    acl,
    input_a,
    headers~,
    replay_key="key-proj-a",
  )
  assert_true(http_replay.fault_view() is Some(fv) && fv.status == 403)

  let mcp_http_replay = harness.mcp_http_call(
    spec,
    acl,
    input_a,
    headers~,
    replay_key="key-proj-a",
  )
  assert_true(mcp_http_replay.fault_view() is Some(fv) && fv.status == 403)

  let mcp_stdio_replay = harness.mcp_stdio_call(
    spec,
    acl,
    input_a,
    identity=alice,
    replay_key="key-proj-a",
  )
  assert_true(mcp_stdio_replay.fault_view() is Some(fv) && fv.status == 403)

  // 4. proj-b still works with the exact same principal & scope!
  let proj_b = harness.mcp_http_call(
    spec,
    acl,
    { project: "proj-b", mode: "ok", },
    headers~,
    replay_key="key-proj-b",
  )
  assert_true(
    proj_b is ToolOk(out) && out.project == "proj-b" && out.writes == 2,
  )

  // 5. Fault::validation carries suggested_ops across HTTP and MCP.
  let val_err = harness.mcp_http_call(
    spec,
    acl,
    { project: "proj-b", mode: "bad_validation", },
    headers~,
    replay_key="key-proj-b-val",
  )
  match val_err.fault_view() {
    Some(fv) => {
      assert_eq(fv.status, 422)
      assert_eq(fv.code, "project.invalid")
      assert_eq(fv.suggested_ops, ["projects_list"])
    }
    None => fail("expected validation fault view")
  }
  assert_true(harness.trace.events.iter().all(ev => ev.tenant == Some("acme")))
}
