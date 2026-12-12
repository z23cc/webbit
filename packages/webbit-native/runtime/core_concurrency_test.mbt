///|
#derive(Debug, Eq)
struct RenameIssueInput {
  id : String
  title : String
  audit_token : String?
}

///|
#derive(Debug, Eq)
struct IssueView {
  id : String
  title : String
  revision : Int32
}

///|
#derive(Debug, Eq)
struct PingOutput {
  status : String
}

///|
#derive(Debug, Eq)
suberror RenameIssueError {
  TitleTaken(title~ : String)
  NotFound(id~ : String)
}

///|
impl @wb.IntoFault for RenameIssueError with fn fault(self) {
  match self {
    TitleTaken(title~) =>
      @wb.Fault::conflict(
        code="title_taken",
        message="title '\{title}' is already used by another issue",
        pointer="/title",
        retryable=false,
        hint="Choose another title or inspect existing titles via issues_list.",
        suggested_ops=["issues_list"],
      )
    NotFound(id~) =>
      @wb.Fault::not_found(
        code="issue_not_found",
        message="issue '\{id}' was not found",
        pointer="/id",
        hint="Verify the issue id via issues_list.",
        suggested_ops=["issues_list"],
      )
  }
}

///|
fn rename_issue_input_schema() -> @wb.Schema[RenameIssueInput] {
  @wb.object(desc="Rename an existing issue", b => {
    let id = b.req(
      "id",
      @wb.string(min_len=1, trim=true),
      s => s.id,
      desc="Target issue identifier",
    )
    let title = b.req(
      "title",
      @wb.string(min_len=3, max_len=120, trim=true),
      s => s.title,
      desc="Replacement issue title",
    )
    let audit_token = b.opt(
      "audit_token",
      @wb.string(min_len=4),
      s => s.audit_token,
      desc="Optional sensitive audit token",
      secret=true,
    )
    r => {
      id: r.get(id),
      title: r.get(title),
      audit_token: r.get(audit_token),
    }
  })
}

///|
fn issue_view_schema() -> @wb.Schema[IssueView] {
  @wb.object(desc="Issue snapshot", b => {
    let id = b.req("id", @wb.string(min_len=1), s => s.id)
    let title = b.req("title", @wb.string(min_len=1), s => s.title)
    let revision = b.req("revision", @wb.int(min=1), s => s.revision)
    r => { id: r.get(id), title: r.get(title), revision: r.get(revision), }
  })
}

///|
fn ping_output_schema() -> @wb.Schema[PingOutput] {
  @wb.object(desc="Service liveness response", b => {
    let status = b.req("status", @wb.string(min_len=1), s => s.status)
    r => { status: r.get(status), }
  })
}

///|
fn rename_issue_spec() -> @wb.OpSpec[
  RenameIssueInput,
  IssueView,
  RenameIssueError,
] {
  @wb.OpSpec::new(
    name="issues_rename",
    toolset="issues",
    summary="Rename an existing issue owned by the caller's tenant",
    effect=Mutating,
    idempotent=false,
    input=rename_issue_input_schema(),
    output=issue_view_schema(),
    http=@wb.HttpBind::new(Patch, "/issues/{id}"),
    mcp=@wb.McpBind::default(),
    input_samples=[
      { id: "ISS-1", title: "Fix validation pointer", audit_token: None, },
    ],
    output_samples=[
      { id: "ISS-1", title: "Fix validation pointer", revision: 2, },
    ],
    error_samples=[TitleTaken(title="Existing"), NotFound(id="ISS-999")],
  )
}

///|
fn list_issues_spec() -> @wb.OpSpec[Unit, IssueView, RenameIssueError] {
  @wb.OpSpec::new(
    name="issues_list",
    toolset="issues",
    summary="List visible issues for the caller's tenant",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=issue_view_schema(),
    http=@wb.HttpBind::new(Get, "/issues"),
    mcp=@wb.McpBind::default(),
    input_samples=[()],
    output_samples=[{ id: "ISS-1", title: "Initial title", revision: 1, }],
  )
}

///|
fn ping_spec() -> @wb.OpSpec[Unit, PingOutput, RenameIssueError] {
  @wb.OpSpec::new(
    name="system_ping",
    toolset="system",
    summary="Check service liveness",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=ping_output_schema(),
    http=@wb.HttpBind::new(Get, "/ping"),
    mcp=@wb.McpBind::default(),
    input_samples=[()],
    output_samples=[{ status: "ok", }],
  )
}

///|
struct FakeRepo {
  titles : Map[String, String]
  mut revision : Int32
  mut mutations : Int32
  mut last_actor : String?
  mut suspended_tenant : String?
  mut slow_ms : Int32
  mut grant_slow_ms : Int32
  mut cleanup_ran : Bool
}

///|
fn FakeRepo::new() -> FakeRepo {
  let titles : Map[String, String] = Map([])
  titles["ISS-1"] = "Initial title"
  titles["ISS-2"] = "Taken title"
  {
    titles,
    revision: 1,
    mutations: 0,
    last_actor: None,
    suspended_tenant: None,
    slow_ms: 0,
    grant_slow_ms: 0,
    cleanup_ran: false,
  }
}

///|
struct EditCap {
  repo : FakeRepo
  actor : String
}

///|
fn editor_policy() -> @wb.Policy[FakeRepo, EditCap] {
  @wb.Policy::authenticated(scopes=["issues:write"], grant=(repo, principal) => {
    if repo.grant_slow_ms > 0 {
      @async.sleep(repo.grant_slow_ms)
    }
    if repo.suspended_tenant == Some(principal.tenant) {
      raise @wb.PolicyError::Forbidden("tenant is suspended")
    }
    { repo, actor: principal.subject, }
  })
}

///|
async fn handle_rename(
  cap : EditCap,
  input : RenameIssueInput,
) -> IssueView raise RenameIssueError {
  if cap.repo.slow_ms > 0 {
    let mut completed = false
    defer (if !completed { cap.repo.cleanup_ran = true })
    @async.sleep(cap.repo.slow_ms)
    completed = true
  }
  guard cap.repo.titles.get(input.id) is Some(_) else {
    raise RenameIssueError::NotFound(id=input.id)
  }
  for k, existing in cap.repo.titles {
    if k != input.id && existing == input.title {
      raise RenameIssueError::TitleTaken(title=input.title)
    }
  }
  cap.repo.titles[input.id] = input.title
  cap.repo.revision += 1
  cap.repo.mutations += 1
  cap.repo.last_actor = Some(cap.actor)
  { id: input.id, title: input.title, revision: cap.repo.revision, }
}

///|
fn build_app() -> @wb.App[FakeRepo] {
  let app : @wb.App[FakeRepo] = @wb.App::new()
  app.add(@wb.bind(rename_issue_spec(), editor_policy(), handle_rename))
  app.add(
    @wb.bind(list_issues_spec(), @wb.Policy::require_scopes(["issues:read"]), (
      _,
      _,
    ) => { id: "ISS-1", title: "Initial title", revision: 1, }),
  )
  app.add(
    @wb.bind(ping_spec(), @wb.Policy::public_unit(), (_, _) => { status: "ok", }),
  )
  let http_only_spec : @wb.OpSpec[Unit, PingOutput, RenameIssueError] = @wb.OpSpec::new(
    name="internal_metrics",
    toolset="admin",
    summary="HTTP-only operational metrics",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=ping_output_schema(),
    http=@wb.HttpBind::new(Get, "/internal/metrics"),
    input_samples=[()],
    output_samples=[{ status: "ok", }],
  )
  app.add(
    @wb.bind(http_only_spec, @wb.Policy::require_scopes(["admin:read"]), (_, _) => {
      status: "ok",
    }),
  )
  app.register_raw_decl(
    @wb.RawRouteDecl::new(
      Get,
      "/exports/{id}/events",
      reason="SSE progress subscription stream decoupled from job lifecycle",
      access=Authenticated(["issues:read"]),
    ),
  )
  app
}

///|
fn editor_principal() -> @wb.Principal {
  @wb.Principal::from_bearer(
    @wb.Identity::new(subject="agent-alice", tenant="acme", scopes=[
      "issues:read", "issues:write",
    ]),
  )
}

///|
fn reader_principal() -> @wb.Principal {
  @wb.Principal::from_bearer(
    @wb.Identity::new(subject="agent-bob", tenant="acme", scopes=["issues:read"]),
  )
}

///|
test "App::verify validates clean app and catches P0/P1 contract violations" {
  let good = build_app()
  assert_eq(good.verify(strict=true), [])

  let bad : @wb.App[FakeRepo] = @wb.App::new()
  let scalar_bad : @wb.OpSpec[String, String, RenameIssueError] = @wb.OpSpec::new(
    name="bad_scalar",
    summary="Scalar input should be rejected for HTTP/MCP",
    effect=ReadOnly,
    input=@wb.string(),
    output=@wb.string(),
    http=@wb.HttpBind::new(Get, "/mcp"),
    mcp=@wb.McpBind::named("issues.dotted"),
  )
  bad.add(@wb.bind(scalar_bad, @wb.Policy::public_unit(), (_, s) => s))

  let unbound_param = @wb.OpSpec::new(
    name="unbound_op",
    summary="Unbound path parameter and dangling suggested op",
    effect=Mutating,
    input=rename_issue_input_schema(),
    output=issue_view_schema(),
    http=@wb.HttpBind::new(Patch, "/issues/{missing_param}"),
    mcp=@wb.McpBind::named("webbit_call_op"),
    error_samples=[RenameIssueError::TitleTaken(title="dup")],
  )
  bad.add(@wb.bind(unbound_param, editor_policy(), handle_rename))

  let dup_route_a = @wb.OpSpec::new(
    name="dup_a",
    summary="First route",
    effect=Mutating,
    input=rename_issue_input_schema(),
    output=issue_view_schema(),
    http=@wb.HttpBind::new(Patch, "/items/{id}"),
    input_samples=[{ id: "1", title: "abc", audit_token: None, }],
    output_samples=[{ id: "1", title: "abc", revision: 1, }],
  )
  bad.add(@wb.bind(dup_route_a, editor_policy(), handle_rename))
  bad.register_raw_decl(
    @wb.RawRouteDecl::new(
      Patch,
      "/items/{other_name}",
      reason="",
      access=Public,
    ),
  )

  let codes = bad.verify(strict=true).map(i => i.code)
  assert_true(codes.contains("verify.non_object_input"))
  assert_true(codes.contains("verify.reserved_http_path"))
  assert_true(codes.contains("verify.invalid_mcp_tool_name"))
  assert_true(codes.contains("verify.reserved_mcp_tool_name"))
  assert_true(codes.contains("verify.unbound_path_param"))
  assert_true(codes.contains("verify.unknown_suggested_op"))
  assert_true(codes.contains("verify.duplicate_http_route"))
  assert_true(codes.contains("verify.raw_route_missing_reason"))
}

///|
async test "Public Access works anonymously, list_toolsets hides private groups, invoke_mcp_tool blocks mcp=None" {
  let app = build_app()
  let repo = FakeRepo::new()

  assert_eq(app.list_toolsets(), ["system"])
  assert_eq(app.discover().map(m => m.name), ["system_ping"])
  let ping_res = app.invoke("system_ping", repo, None, Json::empty_object())
  match ping_res {
    Ok(raw) =>
      assert_eq(ping_output_schema().decode(raw), Ok({ status: "ok", }))
    Err(_) => abort("expected anonymous call to Access::Public op to succeed")
  }

  assert_eq(app.list_toolsets(principal=reader_principal()), [
    "issues", "system",
  ])
  assert_eq(app.list_toolsets(principal=editor_principal(), mcp_only=true), [
    "issues", "system",
  ])

  let http_only_call = app.invoke_mcp_tool(
    "internal_metrics",
    repo,
    Some(editor_principal()),
    Json::empty_object(),
  )
  assert_true(http_only_call is None)
}

///|
async test "fail-closed replay, auth gates, validation retryable=false, domain recovery, and redacted traces" {
  let app = build_app()
  let repo = FakeRepo::new()
  let trace = @wb.MemoryTraceSink::new()
  let deps_no_store = @wb.RuntimeDeps::new(trace=trace as &@wb.TraceSink)

  let ok_payload : Map[String, Json] = Map([])
  ok_payload["id"] = Json::string("ISS-1")
  ok_payload["title"] = Json::string("Clean new title")
  ok_payload["audit_token"] = Json::string("sec_999999")

  repo.suspended_tenant = Some("acme")
  let r_suspended = app.invoke(
    "issues_rename",
    repo,
    Some(editor_principal()),
    Json::object(ok_payload),
    deps=deps_no_store,
  )
  match r_suspended {
    Err(f) => {
      assert_eq(f.http_status(), 403)
      assert_eq(f.message, "tenant is suspended")
    }
    Ok(_) => abort("expected 403 for suspended tenant")
  }
  repo.suspended_tenant = None

  let r_fail_closed = app.invoke(
    "issues_rename",
    repo,
    Some(editor_principal()),
    Json::object(ok_payload),
    deps=deps_no_store,
    req=@wb.RequestMeta::new(replay_key="rk-unconfigured"),
  )
  match r_fail_closed {
    Err(f) => {
      assert_eq(f.http_status(), 500)
      assert_eq(f.code, "idempotency.store_not_configured")
    }
    Ok(_) =>
      abort("expected fail-closed error when IdempotencyStore is missing")
  }
  assert_eq(repo.mutations, 0)

  let bad_payload : Map[String, Json] = Map([])
  bad_payload["id"] = Json::string("ISS-1")
  bad_payload["title"] = Json::string("x")
  let r_val = app.invoke(
    "issues_rename",
    repo,
    Some(editor_principal()),
    Json::object(bad_payload),
    deps=deps_no_store,
  )
  match r_val {
    Err(f) => {
      assert_eq(f.http_status(), 422)
      assert_eq(f.retryable, false)
    }
    Ok(_) => abort("expected 422")
  }

  let r_ok = app.invoke(
    "issues_rename",
    repo,
    Some(editor_principal()),
    Json::object(ok_payload),
    deps=deps_no_store,
  )
  match r_ok {
    Ok(raw) => {
      assert_eq(
        issue_view_schema().decode(raw),
        Ok({ id: "ISS-1", title: "Clean new title", revision: 2, }),
      )
      assert_eq(repo.last_actor, Some("agent-alice"))
    }
    Err(_) => abort("expected rename success")
  }
  let last_trace = trace.events[trace.events.length() - 1]
  match last_trace.redacted_input {
    Some(Object(m)) =>
      assert_eq(m.get("audit_token"), Some(Json::string("[REDACTED]")))
    _ => abort("expected redacted input in trace")
  }
}

///|
async test "concurrent overlapping replay executes exactly once and returns 409 idempotency.in_flight" {
  let app = build_app()
  let repo = FakeRepo::new()
  repo.slow_ms = 50
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(
    idempotency=store as &@wb.IdempotencyStore,
    trace=trace as &@wb.TraceSink,
  )
  let req = @wb.RequestMeta::new(replay_key="rk-race")
  let payload : Map[String, Json] = Map([])
  payload["id"] = Json::string("ISS-1")
  payload["title"] = Json::string("Race-safe title")
  payload["audit_token"] = Json::string("secret_never_stored")
  let body = Json::object(payload)

  let results : Array[Result[Json, @wb.Fault]] = []
  @async.with_task_group(group => {
    group.spawn_bg(() => {
      results.push(
        app.invoke(
          "issues_rename",
          repo,
          Some(editor_principal()),
          body,
          deps~,
          req~,
        ),
      )
    })
    group.spawn_bg(() => {
      results.push(
        app.invoke(
          "issues_rename",
          repo,
          Some(editor_principal()),
          body,
          deps~,
          req~,
        ),
      )
    })
  })

  assert_eq(repo.mutations, 1)
  assert_eq(results.length(), 2)
  let mut ok_count = 0
  let mut in_flight_count = 0
  for r in results {
    match r {
      Ok(_) => ok_count += 1
      Err(f) =>
        if f.code == "idempotency.in_flight" &&
          f.http_status() == 409 &&
          f.retryable {
          in_flight_count += 1
        }
    }
  }
  assert_eq(ok_count, 1)
  assert_eq(in_flight_count, 1)

  let replayed = app.invoke(
    "issues_rename",
    repo,
    Some(editor_principal()),
    body,
    deps~,
    req~,
  )
  assert_true(replayed is Ok(_))
  assert_eq(repo.mutations, 1)
  assert_true(trace.events[trace.events.length() - 1].replayed)

  let revoked = app.invoke(
    "issues_rename",
    repo,
    Some(reader_principal()),
    body,
    deps~,
    req~,
  )
  match revoked {
    Err(f) => assert_eq(f.http_status(), 403)
    Ok(_) => abort("expected 403 on revoked principal before replay lookup")
  }
}

///|
async test "async cancellation bypasses E and PolicyError and releases in-flight replay lease via nocancel defer" {
  let app = build_app()
  let repo = FakeRepo::new()
  repo.slow_ms = 200
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let deps = @wb.RuntimeDeps::new(idempotency=store as &@wb.IdempotencyStore)
  let req = @wb.RequestMeta::new(replay_key="rk-cancel")

  let payload : Map[String, Json] = Map([])
  payload["id"] = Json::string("ISS-1")
  payload["title"] = Json::string("Cancelled then retried")
  let body = Json::object(payload)

  let cancelled = @async.with_timeout_opt(25, () => {
    app.invoke(
      "issues_rename",
      repo,
      Some(editor_principal()),
      body,
      deps~,
      req~,
    )
  })
  assert_true(cancelled is None)
  assert_eq(repo.mutations, 0)
  assert_true(repo.cleanup_ran)

  repo.slow_ms = 0
  let retried = app.invoke(
    "issues_rename",
    repo,
    Some(editor_principal()),
    body,
    deps~,
    req~,
  )
  assert_true(retried is Ok(_))
  assert_eq(repo.mutations, 1)

  let repo2 = FakeRepo::new()
  repo2.grant_slow_ms = 200
  let grant_cancelled = @async.with_timeout_opt(25, () => {
    app.invoke("issues_rename", repo2, Some(editor_principal()), body, deps~)
  })
  assert_true(grant_cancelled is None)
  assert_eq(repo2.mutations, 0)
}

///|
struct SlowCompleteStore {
  records : Map[@wb.ReplayScope, @wb.StoredReplay]
  inflight : Map[@wb.ReplayScope, String]
  mut seq : Int32
  complete_delay_ms : Int32
  mut complete_calls : Int32
  mut abort_calls : Int32
}

///|
fn SlowCompleteStore::new(complete_delay_ms~ : Int32 = 0) -> SlowCompleteStore {
  {
    records: Map([]),
    inflight: Map([]),
    seq: 0,
    complete_delay_ms,
    complete_calls: 0,
    abort_calls: 0,
  }
}

///|
impl @wb.IdempotencyStore for SlowCompleteStore with fn begin(
  self,
  scope,
  digest_sha256,
  _ttl_ms,
) {
  match self.records.get(scope) {
    Some(stored) =>
      if stored.digest_sha256 == digest_sha256 {
        Replay(stored)
      } else {
        DigestMismatch
      }
    None =>
      if self.inflight.contains(scope) {
        InFlight
      } else {
        self.seq += 1
        let token = "ext-\{self.seq}"
        self.inflight[scope] = token
        Claimed(@wb.ReplayLease::new(scope~, token~))
      }
  }
}

///|
impl @wb.IdempotencyStore for SlowCompleteStore with fn complete(
  self,
  lease,
  stored,
) {
  self.complete_calls += 1
  if self.complete_delay_ms > 0 {
    @async.protect_from_cancel(() => @async.sleep(self.complete_delay_ms))
  }
  if self.inflight.get(lease.scope) == Some(lease.token) {
    self.inflight.remove(lease.scope)
    self.records[lease.scope] = stored
  }
}

///|
impl @wb.IdempotencyStore for SlowCompleteStore with fn abort(self, lease) {
  self.abort_calls += 1
  if self.inflight.get(lease.scope) == Some(lease.token) {
    self.inflight.remove(lease.scope)
  }
}

///|
async test "external IdempotencyStore constructs ReplayLease, expires via clock, isolates replay snapshots, and guards ReadOnly/anonymous replay" {
  let app = build_app()
  let repo = FakeRepo::new()
  let ext_store = SlowCompleteStore::new()
  let ext_deps = @wb.RuntimeDeps::new(
    idempotency=ext_store as &@wb.IdempotencyStore,
  )
  let body = Json::object(
    Map([("id", Json::string("ISS-1")), ("title", Json::string("Ext lease"))]),
  )
  let req = @wb.RequestMeta::new(replay_key="ext-k1")
  assert_true(
    app.invoke(
      "issues_rename",
      repo,
      Some(editor_principal()),
      body,
      deps=ext_deps,
      req~,
    )
    is Ok(_),
  )
  assert_eq(ext_store.complete_calls, 1)
  assert_eq(ext_store.abort_calls, 0)
  assert_true(
    app.invoke(
      "issues_rename",
      repo,
      Some(editor_principal()),
      body,
      deps=ext_deps,
      req~,
    )
    is Ok(_),
  )
  assert_eq(repo.mutations, 1)

  let slow_store = SlowCompleteStore::new(complete_delay_ms=60)
  let slow_deps = @wb.RuntimeDeps::new(
    idempotency=slow_store as &@wb.IdempotencyStore,
  )
  let repo_post = FakeRepo::new()
  let req_post = @wb.RequestMeta::new(replay_key="post-commit-cancel")
  let post_cancel = @async.with_timeout_opt(15, () => {
    app.invoke(
      "issues_rename",
      repo_post,
      Some(editor_principal()),
      body,
      deps=slow_deps,
      req=req_post,
    )
  })
  assert_true(post_cancel is None)
  assert_eq(repo_post.mutations, 1)
  assert_eq(slow_store.complete_calls, 1)
  assert_eq(slow_store.abort_calls, 0)
  assert_true(
    app.invoke(
      "issues_rename",
      repo_post,
      Some(editor_principal()),
      body,
      deps=slow_deps,
      req=req_post,
    )
    is Ok(_),
  )
  assert_eq(repo_post.mutations, 1)

  let mut now : Int64 = 1000L
  let mem_store = @wb.MemoryIdempotencyStore::new(now_ms=() => now)
  let mem_deps = @wb.RuntimeDeps::new(
    idempotency=mem_store as &@wb.IdempotencyStore,
    replay_ttl_ms=50,
  )
  let repo2 = FakeRepo::new()
  let req2 = @wb.RequestMeta::new(replay_key="ttl-k1")
  let first = app.invoke(
    "issues_rename",
    repo2,
    Some(editor_principal()),
    body,
    deps=mem_deps,
    req=req2,
  )
  match first {
    Ok(Object(m)) => m["revision"] = Json::number(99.0)
    _ => abort("expected JSON object result")
  }
  match
    app.invoke(
      "issues_rename",
      repo2,
      Some(editor_principal()),
      body,
      deps=mem_deps,
      req=req2,
    ) {
    Ok(Object(m)) => assert_eq(m.get("revision"), Some(Json::number(2.0)))
    _ => abort("expected unmutated replayed snapshot")
  }
  assert_eq(repo2.mutations, 1)

  now = 1100L
  let body2 = Json::object(
    Map([("id", Json::string("ISS-1")), ("title", Json::string("After expiry"))]),
  )
  assert_true(
    app.invoke(
      "issues_rename",
      repo2,
      Some(editor_principal()),
      body2,
      deps=mem_deps,
      req=req2,
    )
    is Ok(_),
  )
  assert_eq(repo2.mutations, 2)

  let slow_repo = FakeRepo::new()
  slow_repo.slow_ms = 80
  let short_ttl_store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let short_ttl_deps = @wb.RuntimeDeps::new(
    idempotency=short_ttl_store as &@wb.IdempotencyStore,
    replay_ttl_ms=10,
  )
  let overlap_req = @wb.RequestMeta::new(replay_key="overlap-beyond-ttl")
  let overlap_results : Array[Result[Json, @wb.Fault]] = []
  @async.with_task_group(group => {
    group.spawn_bg(() => {
      overlap_results.push(
        app.invoke(
          "issues_rename",
          slow_repo,
          Some(editor_principal()),
          body,
          deps=short_ttl_deps,
          req=overlap_req,
        ),
      )
    })
    group.spawn_bg(() => {
      @async.sleep(25)
      overlap_results.push(
        app.invoke(
          "issues_rename",
          slow_repo,
          Some(editor_principal()),
          body,
          deps=short_ttl_deps,
          req=overlap_req,
        ),
      )
    })
  })
  assert_eq(slow_repo.mutations, 1)
  let mut overlap_ok = 0
  let mut overlap_in_flight = 0
  for r in overlap_results {
    match r {
      Ok(_) => overlap_ok += 1
      Err(f) if f.code == "idempotency.in_flight" => overlap_in_flight += 1
      Err(_) => ()
    }
  }
  assert_eq(overlap_ok, 1)
  assert_eq(overlap_in_flight, 1)

  let pub_mut_spec : @wb.OpSpec[Unit, Unit, @wb.PolicyError] = @wb.OpSpec::new(
    name="public_mutate",
    toolset="system",
    summary="Public mutating op to verify anonymous replay fail-closed",
    effect=Mutating,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    input_samples=[()],
    output_samples=[()],
  )
  let pub_app : @wb.App[Unit] = @wb.App::new()
  pub_app.add(@wb.bind(pub_mut_spec, @wb.Policy::public_unit(), (_, _) => ()))
  match
    pub_app.invoke(
      "public_mutate",
      (),
      None,
      Json::object(Map([])),
      deps=mem_deps,
      req=@wb.RequestMeta::new(replay_key="anon-k"),
    ) {
    Err(f) => {
      assert_eq(f.http_status(), 401)
      assert_eq(f.code, "idempotency.auth_required")
    }
    Ok(_) => abort("expected 401 for anonymous mutating replay")
  }
}
