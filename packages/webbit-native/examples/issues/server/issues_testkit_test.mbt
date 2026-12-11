///|
async test "testkit: typed call/http_call/mcp_http_call/mcp_stdio_call, VirtualClock TTL, SSE drain_body, and three-transport parity suite" {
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
  harness.router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/exports/{export_id}/events",
      reason="SSE export progress stream",
      access=Authenticated(["issues:read"]),
      handler=(svc, _, _, params) => {
        let eid = params.get("export_id").unwrap_or("")
        match svc.exports.get(eid) {
          None =>
            @wb.HttpResponse::problem(
              @wb.Fault::not_found(
                code="export.not_found",
                message="export job '\{eid}' not found",
                hint="Submit an export first.",
              ),
            )
          Some(job) =>
            @wb.HttpResponse::sse(async fn(sink) {
              sink.write(
                @wb.SseEvent::new(
                  @api.export_job_view_schema().encode(job).stringify(),
                  event="progress",
                  id="1",
                ).encode(),
              )
              sink.flush()
              sink.write(@wb.sse_heartbeat())
              sink.flush()
            })
        }
      },
    ),
  )

  assert_eq(harness.verify(strict=true), [])
  let svc = IssueService::new()

  assert_eq(
    @tk.check_mcp_origin_enforced(harness, svc, auth_headers=[
      ("authorization", "Bearer editor-tok"),
    ]),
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

  let editor_id = @wb.Identity::new(subject="agent-alice", tenant="acme", scopes=[
    "issues:read", "issues:write",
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

  match
    harness.http_call(
      @api.list_issues_spec(),
      svc,
      { status: Some(Open), tags: ["testkit"], limit: 10, },
      headers=[("authorization", "Bearer reader-tok")],
    ) {
    Ok(status, listed) => {
      assert_eq(status, 200)
      assert_eq(listed.items, [created])
    }
    _ => abort("expected typed HTTP GET list_issues")
  }

  match
    harness.http_call(
      @api.rename_issue_spec(),
      svc,
      { id: created.id, title: "Renamed via typed HTTP", },
      headers=[("authorization", "Bearer editor-tok")],
    ) {
    Ok(status, renamed) => {
      assert_eq(status, 200)
      assert_eq(renamed.title, "Renamed via typed HTTP")
      assert_eq(renamed.revision, 2)
    }
    _ => abort("expected typed HTTP PATCH rename_issue")
  }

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
  let (wire, flushes) = @tk.drain_body(sse_resp)
  assert_eq(flushes, 2)
  assert_true(wire.contains("event: progress"))
  assert_true(wire.contains(job.export_id))
  assert_true(wire.contains(": keep-alive\n\n"))
}
