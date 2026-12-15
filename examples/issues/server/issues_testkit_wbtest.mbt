///|
fn describe_conformance_failure(f : @tk.ConformanceFailure) -> String {
  match f {
    VerifyFailed(issues) => "VerifyFailed(\{issues.length()} issues)"
    TransportError(msg) => "TransportError(\{msg})"
    OutputMismatch(msg) => "OutputMismatch(\{msg})"
    FaultMismatch(msg) => "FaultMismatch(\{msg})"
    TraceMismatch(msg) => "TraceMismatch(\{msg})"
    MutationCountMismatch(expected~, actual~) =>
      "MutationCountMismatch(expected=\{expected}, actual=\{actual})"
    SecurityViolation(msg) => "SecurityViolation(\{msg})"
    PrivacyLeak(msg) => "PrivacyLeak(\{msg})"
  }
}

///|
async test "testkit: three-transport replay, same-subject revocation, error self-healing, VirtualClock TTL, SSE drain_body_into, and security/privacy suites" {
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
    @tk.check_mcp_origin_enforced(
      harness,
      svc,
      auth_headers=[
        ("cookie", "sid=editor-cookie"),
        ("x-csrf-token", "csrf-tok-1"),
      ],
      allowed_origin="https://app.example.com",
    ),
    None,
  )
  assert_true(
    @tk.check_mcp_origin_enforced(harness, svc, auth_headers=[
      ("cookie", "sid=editor-cookie"),
      ("x-csrf-token", "csrf-tok-1"),
    ])
    is Some(SecurityViolation(_)),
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
  assert_true(
    @tk.check_discovery_privacy(harness, svc, hidden_name="nonexistent_op")
    is Some(PrivacyLeak(_)),
  )

  let editor_id = @wb.Identity::new(subject="agent-alice", tenant="acme", scopes=[
    "issues:read", "issues:write",
  ])
  let revoked_alice_id = @wb.Identity::new(
    subject="agent-alice",
    tenant="acme",
    scopes=["issues:read"],
  )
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
    Err(f) =>
      abort("three-transport parity failed: \{describe_conformance_failure(f)}")
  }
  assert_eq(created.title, "Testkit parity issue")
  assert_eq(svc.mutations, 1)

  match
    @tk.check_three_transport_fault_parity(
      harness,
      @api.create_issue_spec(),
      svc,
      { title: "Testkit parity issue", tags: ["testkit"], audit_token: None, },
      http_headers=[("authorization", "Bearer editor-revoked-tok")],
      stdio_identity=revoked_alice_id,
      expected_code="auth.forbidden",
      replay_key="tk-parity-1",
      get_mutations=s => s.mutations,
    ) {
    Ok(fv) => assert_eq(fv.status, 403)
    Err(f) =>
      abort(
        "expected same-subject revocation parity: \{describe_conformance_failure(f)}",
      )
  }

  match
    @tk.check_three_transport_fault_parity(
      harness,
      @api.create_issue_spec(),
      svc,
      {
        title: "Different title same key",
        tags: ["testkit"],
        audit_token: None,
      },
      http_headers=[("authorization", "Bearer editor-tok")],
      stdio_identity=editor_id,
      expected_code="idempotency.digest_mismatch",
      replay_key="tk-parity-1",
      get_mutations=s => s.mutations,
    ) {
    Ok(fv) => assert_eq(fv.status, 409)
    Err(f) =>
      abort(
        "expected digest mismatch parity: \{describe_conformance_failure(f)}",
      )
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
    Err(f) =>
      abort(
        "expected POST validation error parity: \{describe_conformance_failure(f)}",
      )
  }

  match
    @tk.check_three_transport_fault_parity(
      harness,
      @api.list_issues_spec(),
      svc,
      { status: None, tags: [], limit: 0, },
      http_headers=[("authorization", "Bearer editor-tok")],
      stdio_identity=editor_id,
      expected_code="input.invalid",
      get_mutations=s => s.mutations,
    ) {
    Ok(fv) => {
      assert_eq(fv.status, 422)
      assert_true(fv.field_errors.any(fe => fe.pointer == "/limit"))
    }
    Err(f) =>
      abort(
        "expected GET query validation error parity: \{describe_conformance_failure(f)}",
      )
  }

  match
    @tk.check_three_transport_fault_parity(
      harness,
      @api.rename_issue_spec(),
      svc,
      { id: created.id, title: "Initial issue", expected_revision: 1, },
      http_headers=[("authorization", "Bearer editor-tok")],
      stdio_identity=editor_id,
      expected_code="title_taken",
      get_mutations=s => s.mutations,
    ) {
    Ok(fv) => {
      assert_eq(fv.status, 409)
      assert_eq(fv.pointer, Some("/title"))
      assert_true(fv.hint is Some(_))
      assert_eq(fv.suggested_ops, ["issues_list"])
    }
    Err(f) =>
      abort(
        "expected domain conflict parity: \{describe_conformance_failure(f)}",
      )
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
#derive(Debug, Eq)
struct IdOnlyIn {
  id : String
}

///|
async test "testkit: Progressive parity, non-object & 204 DELETE parity, shadowed route BuildError, and VerifyFailed guards" {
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
    Err(f) =>
      abort(
        "expected Progressive replay parity: \{describe_conformance_failure(f)}",
      )
  }

  let extra_app : @wb.App[Ref[Int32]] = @wb.App::new()
  let id_schema : @wb.Schema[IdOnlyIn] = @wb.object(b => {
    let id = b.req("id", @wb.string(min_len=1), s => s.id)
    r => { id: r.get(id), }
  })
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
  let delete_204_spec : @wb.OpSpec[IdOnlyIn, Unit, @wb.PolicyError] = @wb.OpSpec::new(
    name="delete_204",
    toolset="demo",
    summary="Deletes a resource with HTTP 204 No Content",
    effect=Destructive,
    idempotent=true,
    input=id_schema,
    output=@wb.empty_object(),
    input_samples=[{ id: "r1", }],
    output_samples=[()],
    http=@wb.HttpBind::new(Delete, "/res/{id}", success_status=204),
    mcp=@wb.McpBind::default(),
  )
  let by_id_spec : @wb.OpSpec[IdOnlyIn, String, @wb.PolicyError] = @wb.OpSpec::new(
    name="get_by_id",
    toolset="demo",
    summary="Dynamic path route",
    effect=ReadOnly,
    idempotent=true,
    input=id_schema,
    output=@wb.string(),
    input_samples=[{ id: "item-1", }],
    output_samples=["item-1"],
    http=@wb.HttpBind::new(Get, "/items/{id}"),
  )
  let static_echo_spec : @wb.OpSpec[Unit, String, @wb.PolicyError] = @wb.OpSpec::new(
    name="get_items_echo",
    toolset="demo",
    summary="More specific static sibling route",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=@wb.string(),
    input_samples=[()],
    output_samples=["static"],
    http=@wb.HttpBind::new(Get, "/items/echo"),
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
  extra_app.add(
    @wb.bind(echo_arr_spec, auth_policy, (counter, _) => {
      counter.val += 1
      ["a", "b"]
    }),
  )
  extra_app.add(
    @wb.bind(delete_204_spec, auth_policy, (counter, _) => counter.val += 1),
  )
  extra_app.add(
    @wb.bind(by_id_spec, @wb.Policy::public_unit(), (_, inp) => inp.id),
  )
  extra_app.add(
    @wb.bind(static_echo_spec, @wb.Policy::public_unit(), (_, _) => "static"),
  )
  extra_app.add(@wb.bind(head_spec, @wb.Policy::public_unit(), (_, _) => ()))

  let extra_harness = @tk.TestHarness::new(
    extra_app,
    authenticator=DemoAuth::{ } as &@wb.Authenticator,
  )
  let counter : Ref[Int32] = { val: 0, }
  match extra_harness.http_call(head_spec, counter, ()) {
    EmptyOk(200) => ()
    _ => abort("expected EmptyOk(200) for explicit HEAD op")
  }
  match extra_harness.http_call(by_id_spec, counter, { id: "echo", }) {
    BuildError(_) => ()
    _ =>
      abort(
        "expected BuildError when path param hits a more-specific static route",
      )
  }
  match extra_harness.http_call(by_id_spec, counter, { id: "item-1", }) {
    Ok(200, "item-1") => ()
    _ => abort("expected non-shadowed dynamic route call to succeed")
  }
  match
    @tk.check_three_transport_replay_parity(
      extra_harness,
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
    Err(f) =>
      abort(
        "expected non-object array output parity: \{describe_conformance_failure(f)}",
      )
  }
  match
    @tk.check_three_transport_replay_parity(
      extra_harness,
      delete_204_spec,
      counter,
      { id: "r1", },
      http_headers=[("authorization", "Bearer editor-tok")],
      stdio_identity=editor_id,
      replay_key="del-204-rk-1",
      get_mutations=c => c.val,
    ) {
    Ok(_) => assert_eq(counter.val, 2)
    Err(f) =>
      abort(
        "expected 204 DELETE replay parity: \{describe_conformance_failure(f)}",
      )
  }
  let raw_204 = extra_harness.http(
    counter,
    @wb.HttpRequest::new(Delete, "/res/r1", headers=[
      ("authorization", "Bearer editor-tok"),
      ("idempotency-key", "del-204-rk-1"),
    ]),
  )
  assert_eq(raw_204.status, 204)
  assert_true(raw_204.body is Empty)
  assert_eq(raw_204.header("content-type"), None)
  let oa_204 = extra_harness.http(
    counter,
    @wb.HttpRequest::new(Get, "/openapi.json", headers=[
      ("authorization", "Bearer editor-tok"),
    ]),
  )
  assert_eq(oa_204.status, 200)
  let oa_204_json = @json.parse(oa_204.body_text().unwrap())
  match oa_204_json {
    Object(doc) =>
      match doc.get("paths") {
        Some(Object(paths)) =>
          match paths.get("/res/{id}") {
            Some(Object(item)) =>
              match item.get("delete") {
                Some(Object(op)) =>
                  match op.get("responses") {
                    Some(Object(resps)) =>
                      match resps.get("204") {
                        Some(Object(r204)) =>
                          assert_true(!r204.contains("content"))
                        _ => abort("expected OpenAPI 204 response object")
                      }
                    _ => abort("expected OpenAPI responses object")
                  }
                _ => abort("expected OpenAPI delete op")
              }
            _ => abort("expected OpenAPI /res/{id} path")
          }
        _ => abort("expected OpenAPI paths")
      }
    _ => abort("expected OpenAPI root object")
  }

  extra_app.add(@wb.bind(head_spec, @wb.Policy::public_unit(), (_, _) => ()))
  match
    @tk.check_three_transport_replay_parity(
      extra_harness,
      echo_arr_spec,
      counter,
      (),
      http_headers=[("authorization", "Bearer editor-tok")],
      stdio_identity=editor_id,
      replay_key="arr-rk-2",
      get_mutations=c => c.val,
    ) {
    Err(VerifyFailed(issues)) => assert_true(issues.length() > 0)
    _ => abort("expected VerifyFailed on replay parity when app fails verify")
  }
  match
    @tk.check_three_transport_fault_parity(
      extra_harness,
      echo_arr_spec,
      counter,
      (),
      http_headers=[("authorization", "Bearer reader-tok")],
      stdio_identity=@wb.Identity::new(subject="agent-bob", tenant="acme", scopes=[
        "issues:read",
      ]),
      expected_code="auth.forbidden",
      get_mutations=c => c.val,
    ) {
    Err(VerifyFailed(issues)) => assert_true(issues.length() > 0)
    _ => abort("expected VerifyFailed on fault parity when app fails verify")
  }
}

///|
suberror UnresolvedWrite {
  UnresolvedWrite
}

///|
impl @wb.IntoFault for UnresolvedWrite with fn fault(_) {
  @wb.Fault::outcome_unknown(code="demo.unresolved_write", suggested_ops=[
    "issues_list",
  ])
}

///|
async test "testkit preserves an explicit unknown write outcome across three transports" {
  let spec : @wb.OpSpec[Unit, Unit, UnresolvedWrite] = @wb.OpSpec::new(
    name="demo_write",
    summary="Test an unresolved write",
    effect=Mutating,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    input_samples=[()],
    output_samples=[()],
    http=@wb.HttpBind::new(Post, "/demo-write"),
    mcp=@wb.McpBind::default(),
  )
  let app : @wb.App[IssueService] = build_issues_app()
  app.add(
    @wb.bind(spec, @wb.Policy::public_unit(), (_, _) => raise UnresolvedWrite),
  )
  let harness = @tk.TestHarness::new(
    app,
    authenticator=DemoAuth::{ } as &@wb.Authenticator,
  )
  match
    @tk.check_three_transport_fault_parity(
      harness,
      spec,
      IssueService::new(),
      (),
      http_headers=[("authorization", "Bearer editor-tok")],
      stdio_identity=@wb.Identity::new(subject="agent-alice", tenant="acme", scopes=[
        "issues:read", "issues:write",
      ]),
      expected_code="demo.unresolved_write",
      get_mutations=s => s.mutations,
    ) {
    Ok(fault) => assert_eq(fault.write_outcome, Unknown)
    Err(f) =>
      fail(
        "expected unknown outcome parity: \{describe_conformance_failure(f)}",
      )
  }
}
