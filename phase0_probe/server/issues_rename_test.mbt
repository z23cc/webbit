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
fn editor_policy() -> @core.Policy[FakeRepo, EditCap] {
  @core.Policy::new(scopes=["issues:write"], grant=(repo, principal) => {
    if repo.grant_slow_ms > 0 {
      @async.sleep(repo.grant_slow_ms)
    }
    if repo.suspended_tenant == Some(principal.tenant) {
      raise @core.PolicyError::Forbidden("tenant is suspended")
    }
    { repo, actor: principal.subject, }
  })
}

///|
async fn handle_rename(
  cap : EditCap,
  input : @probe_contract.RenameIssueInput,
) -> @probe_contract.IssueView raise @probe_contract.RenameIssueError {
  if cap.repo.slow_ms > 0 {
    let mut completed = false
    defer (if !completed { cap.repo.cleanup_ran = true })
    @async.sleep(cap.repo.slow_ms)
    completed = true
  }
  guard cap.repo.titles.get(input.id) is Some(_) else {
    raise @probe_contract.RenameIssueError::NotFound(id=input.id)
  }
  for k, existing in cap.repo.titles {
    if k != input.id && existing == input.title {
      raise @probe_contract.RenameIssueError::TitleTaken(title=input.title)
    }
  }
  cap.repo.titles[input.id] = input.title
  cap.repo.revision += 1
  cap.repo.mutations += 1
  cap.repo.last_actor = Some(cap.actor)
  { id: input.id, title: input.title, revision: cap.repo.revision, }
}

///|
fn build_app() -> @core.App[FakeRepo] {
  let app : @core.App[FakeRepo] = @core.App::new()
  app.add(
    @core.bind(
      @probe_contract.rename_issue_spec(),
      editor_policy(),
      handle_rename,
    ),
  )
  let health_spec : @contract.OpSpec[
    String,
    String,
    @probe_contract.RenameIssueError,
  ] = @contract.OpSpec::new(
    name="system_ping",
    toolset="system",
    summary="Check service liveness",
    effect=ReadOnly,
    idempotent=true,
    input=@schema.string(),
    output=@schema.string(),
    http={ verb: Get, path: "/ping", },
    mcp={ tool_name: "system_ping", },
    input_samples=["ping"],
    output_samples=["pong"],
  )
  let public_policy : @core.Policy[FakeRepo, Unit] = @core.Policy::new(
    scopes=[],
    grant=(_, _) => (),
  )
  app.add(@core.bind(health_spec, public_policy, (_, _) => "pong"))
  app.raw_route({
    verb: Get,
    path: "/exports/{id}/events",
    reason: "SSE progress subscription stream decoupled from job lifecycle",
  })
  app
}

///|
fn editor_principal() -> @core.Principal {
  {
    subject: "agent-alice",
    tenant: "acme",
    scopes: ["issues:read", "issues:write"],
    credential_mode: BearerToken,
  }
}

///|
fn reader_principal() -> @core.Principal {
  {
    subject: "agent-bob",
    tenant: "acme",
    scopes: ["issues:read"],
    credential_mode: BearerToken,
  }
}

///|
test "App::verify passes on valid app and catches dotted MCP names and bad RawRoute" {
  let good = build_app()
  assert_eq(good.verify(strict=true), [])

  let bad : @core.App[FakeRepo] = @core.App::new()
  let dotted = @contract.OpSpec::new(
    name="issues.rename",
    summary="",
    effect=Mutating,
    input=@probe_contract.rename_issue_input_schema(),
    output=@probe_contract.issue_view_schema(),
    mcp={ tool_name: "issues.rename", },
  )
  bad.add(@core.bind(dotted, editor_policy(), handle_rename))
  bad.raw_route({ verb: Get, path: "/raw", reason: "", })
  let codes = bad.verify(strict=true).map(i => i.code)
  assert_true(codes.contains("verify.invalid_mcp_tool_name"))
  assert_true(codes.contains("verify.empty_summary"))
  assert_true(codes.contains("verify.missing_input_sample"))
  assert_true(codes.contains("verify.raw_route_missing_reason"))
}

///|
async test "auth pre-decode, narrow PolicyError, validation pointers, domain recovery, and redacted traces" {
  let app = build_app()
  let repo = FakeRepo::new()
  let trace = @core.MemoryTraceSink::new()
  let opts = @core.CallOptions::new(trace=trace as &@core.TraceSink)

  let r_unauth = app.invoke(
    "issues_rename",
    repo,
    None,
    Json::null(),
    options=opts,
  )
  match r_unauth {
    Err(f) => assert_eq(f.http_status(), 401)
    Ok(_) => abort("expected 401")
  }

  let r_scope = app.invoke(
    "issues_rename",
    repo,
    Some(reader_principal()),
    Json::null(),
    options=opts,
  )
  match r_scope {
    Err(f) => {
      assert_eq(f.http_status(), 403)
      assert_eq(f.code, "auth.forbidden")
    }
    Ok(_) => abort("expected 403")
  }

  repo.suspended_tenant = Some("acme")
  let r_suspended = app.invoke(
    "issues_rename",
    repo,
    Some(editor_principal()),
    Json::null(),
    options=opts,
  )
  match r_suspended {
    Err(f) => {
      assert_eq(f.http_status(), 403)
      assert_eq(f.message, "tenant is suspended")
    }
    Ok(_) => abort("expected suspended 403")
  }
  repo.suspended_tenant = None

  let bad_payload : Map[String, Json] = Map([])
  bad_payload["id"] = Json::string("ISS-1")
  bad_payload["title"] = Json::string("x")
  bad_payload["bogus"] = Json::boolean(true)
  let r_val = app.invoke(
    "issues_rename",
    repo,
    Some(editor_principal()),
    Json::object(bad_payload),
    options=opts,
  )
  match r_val {
    Err(f) => {
      assert_eq(f.http_status(), 422)
      assert_eq(f.code, "input.invalid")
      let ptrs = f.field_errors.map(e => e.pointer)
      assert_true(ptrs.contains("/title"))
      assert_true(ptrs.contains("/bogus"))
    }
    Ok(_) => abort("expected 422")
  }

  let conflict_payload : Map[String, Json] = Map([])
  conflict_payload["id"] = Json::string("ISS-1")
  conflict_payload["title"] = Json::string("Taken title")
  conflict_payload["audit_token"] = Json::string("sec_999999")
  let r_conflict = app.invoke(
    "issues_rename",
    repo,
    Some(editor_principal()),
    Json::object(conflict_payload),
    options=opts,
  )
  match r_conflict {
    Err(f) => {
      assert_eq(f.http_status(), 409)
      assert_eq(f.code, "title_taken")
      assert_eq(f.pointer, Some("/title"))
      assert_eq(f.suggested_ops, ["issues_list"])
    }
    Ok(_) => abort("expected 409")
  }
  let last_trace = trace.events[trace.events.length() - 1]
  match last_trace.redacted_input {
    Some(Object(m)) =>
      assert_eq(m.get("audit_token"), Some(Json::string("[REDACTED]")))
    _ => abort("expected redacted input in trace")
  }

  let ok_payload : Map[String, Json] = Map([])
  ok_payload["id"] = Json::string("ISS-1")
  ok_payload["title"] = Json::string("Clean new title")
  let r_ok = app.invoke(
    "issues_rename",
    repo,
    Some(editor_principal()),
    Json::object(ok_payload),
    options=opts,
  )
  match r_ok {
    Ok(raw) => {
      assert_eq(
        @probe_contract.issue_view_schema().decode(raw),
        Ok({ id: "ISS-1", title: "Clean new title", revision: 2, }),
      )
      assert_eq(repo.last_actor, Some("agent-alice"))
    }
    Err(_) => abort("expected retry success")
  }
}

///|
async test "moonbitlang/async cancellation bypasses domain E and PolicyError catches with zero dirty writes" {
  let app = build_app()

  let repo = FakeRepo::new()
  repo.slow_ms = 200
  let payload : Map[String, Json] = Map([])
  payload["id"] = Json::string("ISS-1")
  payload["title"] = Json::string("Should never commit")

  let res = @async.with_timeout_opt(25, () => {
    app.invoke(
      "issues_rename",
      repo,
      Some(editor_principal()),
      Json::object(payload),
    )
  })
  assert_true(res is None)
  assert_eq(repo.mutations, 0)
  assert_eq(repo.titles.get("ISS-1"), Some("Initial title"))
  assert_true(repo.cleanup_ran)

  let repo2 = FakeRepo::new()
  repo2.grant_slow_ms = 200
  let res2 = @async.with_timeout_opt(25, () => {
    app.invoke(
      "issues_rename",
      repo2,
      Some(editor_principal()),
      Json::object(payload),
    )
  })
  assert_true(res2 is None)
  assert_eq(repo2.mutations, 0)
}

///|
async test "cross-transport idempotent replay via &IdempotencyStore enforces digest and reauthorization" {
  let app = build_app()
  let repo = FakeRepo::new()
  let store = @core.MemoryIdempotencyStore::new()
  let trace = @core.MemoryTraceSink::new()

  let payload1 : Map[String, Json] = Map([])
  payload1["id"] = Json::string("ISS-1")
  payload1["title"] = Json::string("Idempotent title")

  let opts = @core.CallOptions::new(
    replay_key="rk-100",
    idempotency=store as &@core.IdempotencyStore,
    trace=trace as &@core.TraceSink,
  )

  let first = app.invoke(
    "issues_rename",
    repo,
    Some(editor_principal()),
    Json::object(payload1),
    options=opts,
  )
  assert_eq(repo.mutations, 1)

  let second = app.invoke(
    "issues_rename",
    repo,
    Some(editor_principal()),
    Json::object(payload1),
    options=opts,
  )
  assert_eq(second, first)
  assert_eq(repo.mutations, 1)
  assert_true(trace.events[trace.events.length() - 1].replayed)

  let payload_diff : Map[String, Json] = Map([])
  payload_diff["id"] = Json::string("ISS-1")
  payload_diff["title"] = Json::string("Tampered title")
  let third = app.invoke(
    "issues_rename",
    repo,
    Some(editor_principal()),
    Json::object(payload_diff),
    options=opts,
  )
  match third {
    Err(f) => {
      assert_eq(f.http_status(), 409)
      assert_eq(f.code, "idempotency.digest_mismatch")
    }
    Ok(_) => abort("expected digest mismatch 409")
  }
  assert_eq(repo.mutations, 1)

  let fourth = app.invoke(
    "issues_rename",
    repo,
    Some(reader_principal()),
    Json::object(payload1),
    options=opts,
  )
  match fourth {
    Err(f) => assert_eq(f.http_status(), 403)
    Ok(_) => abort("expected 403 for revoked principal")
  }
}

///|
test "progressive discovery filters toolsets and scopes without leaking private ops" {
  let app = build_app()
  assert_eq(app.list_toolsets(), ["issues", "system"])
  assert_eq(app.discover().map(m => m.name), ["system_ping"])
  assert_eq(app.discover(principal=reader_principal()).map(m => m.name), [
    "system_ping",
  ])
  assert_eq(
    app
    .discover(toolset="issues", principal=editor_principal())
    .map(m => m.name),
    ["issues_rename"],
  )
}
