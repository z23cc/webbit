///|
async test "testkit: three-transport replay, revocation, error self-healing, VirtualClock TTL, SSE drain_body_into, and security/privacy suites" {
  let harness = @tk.TestHarness::new(
    build_issues_app(),
    authenticator=DemoAuth::{ } as &@wb.Authenticator,
    trusted_origins=["https://app.example.com"],
    allowed_mcp_origins=["https://app.example.com"],
    discovery=@wb.DiscoveryConfig::new(
      title="Issues API",
      version="1.0.0",
      description="Agent-first issue tracker",
    ),
    replay_ttl_ms=100,
    start_ms=10_000L,
  )
  register_issues_sse_route(harness.router)

  assert_eq(harness.verify(strict=true), [])
  let svc = IssueService::new()

  assert_eq(
    @tk.check_mcp_origin_enforced(
      harness,
      svc,
      auth_headers=[("authorization", "Bearer editor-tok")],
      allowed_origin="https://app.example.com",
    ),
    None,
  )
  assert_eq(
    @tk.check_discovery_privacy(
      harness,
      svc,
      hidden_name="issues_create",
      public_name="system_ping",
    ),
    None,
  )
  assert_true(
    @tk.check_discovery_privacy(
      harness,
      svc,
      hidden_name="issues_create",
      public_name="ystem_pin",
    )
    is Some(PrivacyLeak(_)),
  )

  let editor_id = @wb.Identity::new(subject="agent-alice", tenant="acme", scopes=[
    "issues:read", "issues:write",
  ])
  let reader_id = @wb.Identity::new(subject="agent-bob", tenant="acme", scopes=[
    "issues:read",
  ])
  let editor_principal = @wb.Principal::from_bearer(editor_id)
  let created = match
    @tk.check_three_transport_replay_parity(
      harness,
      @api.create_issue_spec(),
      svc,
      { title: "Testkit parity issue", tags: ["testkit"], audit_token: None, },
      http_headers=[("authorization", "Bearer editor-tok")],
      stdio_identity=editor_id,
      replay_key="tk-parity-1",
      get_mutations=s => s.mutations,
    ) {
    Ok(v) => v
    Err(_) => abort("three-transport parity failed")
  }
  assert_eq(created.title, "Testkit parity issue")
  assert_eq(svc.mutations, 1)

  match
    @tk.check_three_transport_fault_parity(
      harness,
      @api.create_issue_spec(),
      svc,
      { title: "Testkit parity issue", tags: ["testkit"], audit_token: None, },
      http_headers=[("authorization", "Bearer reader-tok")],
      stdio_identity=reader_id,
      expected_code="auth.forbidden",
      replay_key="tk-parity-1",
      get_mutations=s => s.mutations,
    ) {
    Ok(fv) => assert_eq(fv.status, 403)
    Err(_) => abort("expected three-transport revocation parity")
  }

  match
    @tk.check_three_transport_fault_parity(
      harness,
      @api.create_issue_spec(),
      svc,
      { title: "x", tags: [], audit_token: None, },
      http_headers=[("authorization", "Bearer editor-tok")],
      stdio_identity=editor_id,
      expected_code="input.invalid",
      get_mutations=s => s.mutations,
    ) {
    Ok(fv) => {
      assert_eq(fv.status, 422)
      assert_true(fv.field_errors.any(fe => fe.pointer == "/title"))
    }
    Err(_) => abort("expected three-transport validation error parity")
  }

  match
    @tk.check_three_transport_fault_parity(
      harness,
      @api.rename_issue_spec(),
      svc,
      { id: created.id, title: "Initial issue", },
      http_headers=[("authorization", "Bearer editor-tok")],
      stdio_identity=editor_id,
      expected_code="title_taken",
      get_mutations=s => s.mutations,
    ) {
    Ok(fv) => {
      assert_eq(fv.status, 409)
      assert_eq(fv.pointer, Some("/title"))
      assert_true(fv.hint is Some(_))
    }
    Err(_) => abort("expected three-transport domain conflict parity")
  }

  harness.clock.advance(150L)
  match
    harness.call(
      @api.create_issue_spec(),
      svc,
      { title: "After virtual TTL", tags: ["ttl"], audit_token: None, },
      principal=editor_principal,
      replay_key="tk-parity-1",
    ) {
    Ok(v2) => {
      assert_eq(v2.title, "After virtual TTL")
      assert_eq(svc.mutations, 2)
    }
    _ => abort("expected typed direct call after TTL expiry")
  }

  let june_ping = harness.mcp_http(
    svc,
    Json::object(
      Map([
        ("jsonrpc", Json::string("2.0")),
        ("id", Json::number(1.0)),
        ("method", Json::string("ping")),
      ]),
    ),
    headers=[("MCP-Protocol-Version", "2025-06-18")],
  )
  assert_eq(june_ping.status, 200)

  let job = match
    harness.mcp_http_call(@api.export_submit_spec(), svc, (), headers=[
      ("authorization", "Bearer editor-tok"),
    ]) {
    ToolOk(j) => j
    _ => abort("expected typed MCP export submit")
  }
  let sse_resp = harness.http(
    svc,
    @wb.HttpRequest::new(Get, "/exports/\{job.export_id}/events", headers=[
      ("authorization", "Bearer reader-tok"),
    ]),
  )
  assert_eq(sse_resp.status, 200)
  let sink = @wb.MemoryBodySink::new()
  @tk.drain_body_into(sse_resp, sink)
  assert_eq(sink.flushes, 2)
  let wire = sink.to_text()
  assert_true(wire.contains("event: progress"))
  assert_true(wire.contains(job.export_id))
  assert_true(wire.contains(": keep-alive\n\n"))
}

///|
async test "testkit: Progressive exposure parity, non-object output decoding, explicit HEAD EmptyOk, and VerifyFailed guard" {
  let prog_harness = @tk.TestHarness::new(
    build_issues_app(),
    authenticator=DemoAuth::{ } as &@wb.Authenticator,
    trusted_origins=["https://app.example.com"],
    allowed_mcp_origins=["https://app.example.com"],
    exposure=Progressive(threshold=0),
  )
  let svc = IssueService::new()
  let editor_id = @wb.Identity::new(subject="agent-alice", tenant="acme", scopes=[
    "issues:read", "issues:write",
  ])

  assert_eq(
    @tk.check_discovery_privacy(
      prog_harness,
      svc,
      hidden_name="issues_create",
      public_name="system_ping",
    ),
    None,
  )
  match
    @tk.check_three_transport_replay_parity(
      prog_harness,
      @api.create_issue_spec(),
      svc,
      { title: "Progressive replay", tags: ["prog"], audit_token: None, },
      http_headers=[("authorization", "Bearer editor-tok")],
      stdio_identity=editor_id,
      replay_key="prog-replay-1",
      get_mutations=s => s.mutations,
    ) {
    Ok(v) => {
      assert_eq(v.title, "Progressive replay")
      assert_eq(svc.mutations, 1)
    }
    Err(_) =>
      abort("expected Progressive three-transport replay parity to pass")
  }

  let scalar_app : @wb.App[Ref[Int32]] = @wb.App::new()
  let echo_arr_spec : @wb.OpSpec[Unit, Array[String], @wb.PolicyError] = @wb.OpSpec::new(
    name="echo_arr",
    toolset="demo",
    summary="Returns a JSON array (non-object output)",
    effect=Mutating,
    idempotent=true,
    input=@wb.empty_object(),
    output=@wb.array(@wb.string()),
    input_samples=[()],
    output_samples=[["a", "b"]],
    http=@wb.HttpBind::new(Post, "/echo-arr", success_status=201),
    mcp=@wb.McpBind::default(),
  )
  let head_spec : @wb.OpSpec[Unit, Unit, @wb.PolicyError] = @wb.OpSpec::new(
    name="probe_head",
    toolset="demo",
    summary="Explicit HEAD operation",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    input_samples=[()],
    output_samples=[()],
    http=@wb.HttpBind::new(Head, "/probe-head"),
  )
  let auth_policy : @wb.Policy[Ref[Int32], Ref[Int32]] = @wb.Policy::authenticated(
    scopes=["issues:write"],
    grant=(c, _) => c,
  )
  scalar_app.add(
    @wb.bind(echo_arr_spec, auth_policy, (counter, _) => {
      counter.val += 1
      ["a", "b"]
    }),
  )
  scalar_app.add(@wb.bind(head_spec, @wb.Policy::public_unit(), (_, _) => ()))

  let scalar_harness = @tk.TestHarness::new(
    scalar_app,
    authenticator=DemoAuth::{ } as &@wb.Authenticator,
  )
  let counter : Ref[Int32] = { val: 0, }
  match scalar_harness.http_call(head_spec, counter, ()) {
    EmptyOk(200) => ()
    _ => abort("expected EmptyOk(200) for explicit HEAD op")
  }
  match
    @tk.check_three_transport_replay_parity(
      scalar_harness,
      echo_arr_spec,
      counter,
      (),
      http_headers=[("authorization", "Bearer editor-tok")],
      stdio_identity=editor_id,
      replay_key="arr-rk-1",
      get_mutations=c => c.val,
    ) {
    Ok(arr) => {
      assert_eq(arr, ["a", "b"])
      assert_eq(counter.val, 1)
    }
    Err(_) => abort("expected non-object array output parity to pass")
  }

  scalar_app.add(@wb.bind(head_spec, @wb.Policy::public_unit(), (_, _) => ()))
  match
    @tk.check_three_transport_replay_parity(
      scalar_harness,
      echo_arr_spec,
      counter,
      (),
      http_headers=[("authorization", "Bearer editor-tok")],
      stdio_identity=editor_id,
      replay_key="arr-rk-2",
      get_mutations=c => c.val,
    ) {
    Err(VerifyFailed(issues)) => assert_true(issues.length() > 0)
    _ => abort("expected VerifyFailed when app fails strict verify")
  }
}
