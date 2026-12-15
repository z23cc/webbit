///|
test "examples/issues router passes strict verify" {
  let router = build_issues_router()
  assert_eq(router.verify(strict=true), [])
}

///|
async test "discovery (/llms.txt and /openapi.json) strictly filters visibility and strips path params from requestBody" {
  let router = build_issues_router()
  let svc = IssueService::new()

  let anon_llms = router.handle(svc, @wb.HttpRequest::new(Get, "/llms.txt"))
  assert_eq(anon_llms.status, 200)
  assert_eq(anon_llms.header("cache-control"), Some("public, max-age=60"))
  let anon_txt = anon_llms.body_text().unwrap()
  assert_true(anon_txt.contains("system_ping"))
  assert_true(!anon_txt.contains("issues_rename"))

  let authed_llms = router.handle(
    svc,
    @wb.HttpRequest::new(Get, "/llms.txt", headers=[
      ("authorization", "Bearer editor-tok"),
    ]),
  )
  assert_eq(authed_llms.status, 200)
  assert_eq(authed_llms.header("cache-control"), Some("private, no-store"))
  let authed_txt = authed_llms.body_text().unwrap()
  assert_true(authed_txt.contains("issues_rename"))

  let anon_oa = router.handle(svc, @wb.HttpRequest::new(Get, "/openapi.json"))
  assert_eq(anon_oa.status, 200)
  let anon_oa_json = @json.parse(anon_oa.body_text().unwrap())
  match anon_oa_json {
    Object(m) => {
      assert_true(m.get("components") is None)
      match m.get("paths") {
        Some(Object(paths)) => {
          assert_true(paths.get("/ping") is Some(_))
          assert_true(paths.get("/issues/{id}") is None)
        }
        _ => abort("expected paths object")
      }
    }
    _ => abort("expected OpenAPI object")
  }

  let authed_oa = router.handle(
    svc,
    @wb.HttpRequest::new(Get, "/openapi.json", headers=[
      ("authorization", "Bearer editor-tok"),
    ]),
  )
  let authed_oa_json = @json.parse(authed_oa.body_text().unwrap())
  match authed_oa_json {
    Object(m) => {
      assert_true(m.get("components") is Some(_))
      match m.get("paths") {
        Some(Object(paths)) =>
          match paths.get("/issues/{id}") {
            Some(Object(item)) =>
              match item.get("patch") {
                Some(Object(patch_op)) =>
                  match patch_op.get("requestBody") {
                    Some(Object(rb)) =>
                      match rb.get("content") {
                        Some(Object(c)) =>
                          match c.get("application/json") {
                            Some(Object(aj)) =>
                              match aj.get("schema") {
                                Some(Object(sc)) =>
                                  match sc.get("properties") {
                                    Some(Object(props)) => {
                                      assert_true(props.get("id") is None)
                                      assert_true(props.get("title") is Some(_))
                                    }
                                    _ => abort("missing body properties")
                                  }
                                _ => abort("missing body schema")
                              }
                            _ => abort("missing application/json")
                          }
                        _ => abort("missing content")
                      }
                    _ => abort("missing requestBody")
                  }
                _ => abort("missing patch op")
              }
            _ => abort("missing /issues/{id} path")
          }
        _ => abort("missing paths")
      }
    }
    _ => abort("expected OpenAPI object")
  }
}

///|
async test "HTTP query coercion, auth-before-merge-422, Cookie CSRF, and 405 Allow work end-to-end" {
  let router = build_issues_router()
  let svc = IssueService::new()

  let list_resp = router.handle(
    svc,
    @wb.HttpRequest::new(
      Get,
      "/issues",
      query=[
        ("status", "open"),
        ("tags", "mcp"),
        ("tags", "http"),
        ("limit", "5"),
      ],
      headers=[("authorization", "Bearer reader-tok")],
    ),
  )
  assert_eq(list_resp.status, 200)
  let list_parsed = @api.list_issues_output_schema().decode(
    @json.parse(list_resp.body_text().unwrap()),
  )
  match list_parsed {
    Ok(out) => {
      assert_eq(out.items.length(), 1)
      assert_eq(out.items[0].id, "ISS-1")
    }
    Err(_) => abort("expected valid ListIssuesOutput")
  }

  let unauth_conflict = router.handle(
    svc,
    @wb.HttpRequest::json(
      Patch,
      "/issues/ISS-1",
      Json::object(
        Map([("id", Json::string("ISS-2")), ("title", Json::string("Nope"))]),
      ),
    ),
  )
  assert_eq(unauth_conflict.status, 401)
  assert_eq(unauth_conflict.header("www-authenticate"), Some("Bearer"))

  let authed_conflict = router.handle(
    svc,
    @wb.HttpRequest::json(
      Patch,
      "/issues/ISS-1",
      Json::object(
        Map([("id", Json::string("ISS-2")), ("title", Json::string("Nope"))]),
      ),
      headers=[("authorization", "Bearer editor-tok")],
    ),
  )
  assert_eq(authed_conflict.status, 422)
  assert_true(
    authed_conflict.body_text().unwrap().contains("input.duplicate_conflict"),
  )

  let cookie_no_csrf = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/issues",
      Json::object(Map([("title", Json::string("Cookie issue"))])),
      headers=[("cookie", "sid=editor-cookie")],
    ),
  )
  assert_eq(cookie_no_csrf.status, 403)
  assert_true(cookie_no_csrf.body_text().unwrap().contains("auth.csrf_failed"))

  let cookie_ok = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/issues",
      Json::object(Map([("title", Json::string("Cookie issue"))])),
      headers=[
        ("cookie", "sid=editor-cookie"),
        ("origin", "https://app.example.com"),
        ("x-csrf-token", "csrf-ok"),
      ],
    ),
  )
  assert_eq(cookie_ok.status, 201)

  let wrong_method = router.handle(svc, @wb.HttpRequest::new(Delete, "/ping"))
  assert_eq(wrong_method.status, 405)
  assert_eq(wrong_method.header("allow"), Some("GET, HEAD, OPTIONS"))
}

///|
async test "HTTP concurrent Idempotency-Key race commits once and returns 409 with Retry-After" {
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let trace = @wb.MemoryTraceSink::new()
  let router = build_issues_router(
    deps=@wb.RuntimeDeps::new(
      idempotency=store as &@wb.IdempotencyStore,
      trace=trace as &@wb.TraceSink,
    ),
  )
  let svc = IssueService::new()
  svc.slow_ms = 40

  let req = @wb.HttpRequest::json(
    Post,
    "/issues",
    Json::object(
      Map([
        ("title", Json::string("Idempotent HTTP create")),
        ("audit_token", Json::string("secret_tok_999")),
      ]),
    ),
    headers=[
      ("authorization", "Bearer editor-tok"),
      ("idempotency-key", "http-rk-1"),
    ],
  )

  let resps : Array[@wb.HttpResponse] = []
  @async.with_task_group(group => {
    group.spawn_bg(() => resps.push(router.handle(svc, req)))
    group.spawn_bg(() => resps.push(router.handle(svc, req)))
  })

  assert_eq(svc.mutations, 1)
  let mut created_count = 0
  let mut in_flight_count = 0
  for r in resps {
    if r.status == 201 {
      created_count += 1
    } else if r.status == 409 && r.header("retry-after") == Some("1") {
      in_flight_count += 1
    }
  }
  assert_eq(created_count, 1)
  assert_eq(in_flight_count, 1)

  let replay = router.handle(svc, req)
  assert_eq(replay.status, 201)
  assert_eq(svc.mutations, 1)
}

///|
async test "authenticated SSE RawRoute streams events and heartbeats into MemoryBodySink" {
  let router = build_issues_router()
  let svc = IssueService::new()

  let submit = router.handle(
    svc,
    @wb.HttpRequest::new(Post, "/exports", headers=[
      ("authorization", "Bearer reader-tok"),
    ]),
  )
  assert_eq(submit.status, 202)

  let unauth_sse = router.handle(
    svc,
    @wb.HttpRequest::new(Get, "/exports/EXP-1/events"),
  )
  assert_eq(unauth_sse.status, 401)

  let sse_resp = router.handle(
    svc,
    @wb.HttpRequest::new(Get, "/exports/EXP-1/events", headers=[
      ("authorization", "Bearer reader-tok"),
    ]),
  )
  assert_eq(sse_resp.status, 200)
  assert_eq(
    sse_resp.header("content-type"),
    Some("text/event-stream; charset=utf-8"),
  )
  match sse_resp.body {
    Stream(producer) => {
      let sink = @wb.MemoryBodySink::new()
      producer(sink as &@wb.BodySink)
      assert_eq(sink.flushes, 2)
      let wire = sink.to_text()
      assert_true(wire.contains("event: progress"))
      assert_true(wire.contains("EXP-1"))
      assert_true(wire.contains(": keep-alive\n\n"))
    }
    _ => abort("expected streaming SSE body")
  }
}

///|
async test "cancellation inside Router::handle propagates cleanly and releases replay lease" {
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let router = build_issues_router(
    deps=@wb.RuntimeDeps::new(idempotency=store as &@wb.IdempotencyStore),
  )
  let svc = IssueService::new()
  svc.slow_ms = 200

  let req = @wb.HttpRequest::json(
    Post,
    "/issues",
    Json::object(Map([("title", Json::string("Cancel then retry"))])),
    headers=[
      ("authorization", "Bearer editor-tok"),
      ("idempotency-key", "http-cancel-1"),
    ],
  )
  let timed_out = @async.with_timeout_opt(25, () => router.handle(svc, req))
  assert_true(timed_out is None)
  assert_eq(svc.mutations, 0)

  svc.slow_ms = 0
  let retried = router.handle(svc, req)
  assert_eq(retried.status, 201)
  assert_eq(svc.mutations, 1)
}

///|
suberror BoomError {
  Boom
}

///|
async test "Router::handle turns unexpected handler errors into 500 Fault and prioritizes reserved mounts over /{slug}" {
  let router = build_issues_router()
  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/boom",
      reason="Fault boundary regression test",
      access=Public,
      handler=(_, _, _, _) => raise BoomError::Boom,
    ),
  )
  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/{slug}",
      reason="Dynamic catch-all route to prove reserved mounts win",
      access=Public,
      handler=(_, _, _, params) => {
        @wb.HttpResponse::text(
          200,
          "text/plain",
          params.get("slug").unwrap_or(""),
        )
      },
    ),
  )
  let svc = IssueService::new()

  let boom_resp = router.handle(svc, @wb.HttpRequest::new(Get, "/boom"))
  assert_eq(boom_resp.status, 500)
  assert_eq(
    boom_resp.header("content-type"),
    Some("application/problem+json; charset=utf-8"),
  )
  assert_true(boom_resp.body_text().unwrap().contains("internal.error"))

  let llms_resp = router.handle(svc, @wb.HttpRequest::new(Get, "/llms.txt"))
  assert_eq(llms_resp.status, 200)
  assert_true(llms_resp.body_text().unwrap().contains("# Issues API"))

  let slug_resp = router.handle(svc, @wb.HttpRequest::new(Get, "/hello"))
  assert_eq(slug_resp.status, 200)
  assert_eq(slug_resp.body_text(), Some("hello"))

  let trailing_llms = router.handle(
    svc,
    @wb.HttpRequest::new(Get, "/llms.txt/"),
  )
  assert_eq(trailing_llms.status, 404)

  let encoded_llms = router.handle(
    svc,
    @wb.HttpRequest::new(Get, "/%6Clms.txt"),
  )
  assert_eq(encoded_llms.status, 200)
  assert_true(encoded_llms.body_text().unwrap().contains("# Issues API"))
}

///|
async test "review regressions: HEAD/OPTIONS/405, percent-decode, Vary, OpenAPI 3.1, live ops, grant-before-422, RawRoute specificity, ReadOnly replay, and 500 trace" {
  let trace = @wb.MemoryTraceSink::new()
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let deps = @wb.RuntimeDeps::new(
    idempotency=store as &@wb.IdempotencyStore,
    trace=trace as &@wb.TraceSink,
  )
  let router = build_issues_router(deps~)
  let app = router.app

  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/issues/export",
      reason="Static raw route must beat parametric /issues/{id}",
      access=Public,
      handler=(_, _, _, _) => @wb.HttpResponse::text(200, "text/plain", "RAW"),
    ),
  )
  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/boom-traced/{secret_id}",
      reason="500 trace regression without concrete path leakage",
      access=Public,
      handler=(_, _, _, _) => raise BoomError::Boom,
    ),
  )
  router.raw_route(
    @wb.RawRoute::new(
      Head,
      "/ping",
      reason="Explicit HEAD overrides synthesized GET->HEAD and strips body",
      access=Public,
      handler=(_, _, _, _) => {
        @wb.HttpResponse::text(204, "text/plain", "NEVER", headers=[
          ("Content-Length", "5"),
          ("Transfer-Encoding", "chunked"),
          ("X-Custom", "kept"),
        ])
      },
    ),
  )

  let late_spec : @wb.OpSpec[Unit, Unit, @api.IssueError] = @wb.OpSpec::new(
    name="late_health",
    toolset="system",
    summary="Added after Router::new",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    input_samples=[()],
    output_samples=[()],
    http=@wb.HttpBind::new(Get, "/late-health"),
  )
  app.add(@wb.bind(late_spec, @wb.Policy::public_unit(), (_, _) => ()))

  let deny_grant_spec : @wb.OpSpec[String, Unit, @api.IssueError] = @wb.OpSpec::new(
    name="tenant_guarded",
    toolset="issues",
    summary="Grant rejects suspended tenant before HTTP merge",
    effect=Mutating,
    input=@wb.object(b => {
      let title = b.req("title", @wb.string(min_len=3), (s : String) => s)
      r => r.get(title)
    }),
    output=@wb.empty_object(),
    input_samples=["Valid title"],
    output_samples=[()],
    http=@wb.HttpBind::new(Post, "/tenant-guarded"),
  )
  let deny_policy : @wb.Policy[IssueService, Unit] = @wb.Policy::authenticated(
    scopes=["issues:write"],
    grant=(_, _) => raise @wb.PolicyError::Forbidden("tenant suspended"),
  )
  app.add(@wb.bind(deny_grant_spec, deny_policy, (_, _) => ()))

  assert_eq(router.verify(strict=true), [])
  let svc = IssueService::new()

  let raw_wins = router.handle(svc, @wb.HttpRequest::new(Get, "/issues/export"))
  assert_eq(raw_wins.status, 200)
  assert_eq(raw_wins.body_text(), Some("RAW"))

  let late_resp = router.handle(svc, @wb.HttpRequest::new(Get, "/late-health"))
  assert_eq(late_resp.status, 200)

  let head_ping = router.handle(svc, @wb.HttpRequest::new(Head, "/ping"))
  assert_eq(head_ping.status, 204)
  assert_eq(head_ping.body_text(), Some(""))
  assert_eq(head_ping.header("content-type"), None)
  assert_eq(head_ping.header("content-length"), None)
  assert_eq(head_ping.header("transfer-encoding"), None)
  assert_eq(head_ping.header("x-custom"), Some("kept"))

  let head_401 = router.handle(svc, @wb.HttpRequest::new(Head, "/issues"))
  assert_eq(head_401.status, 401)
  assert_eq(head_401.body_text(), Some(""))
  assert_true(head_401.header("content-type") is Some(_))

  let head_404 = router.handle(svc, @wb.HttpRequest::new(Head, "/no-such-path"))
  assert_eq(head_404.status, 404)
  assert_eq(head_404.body_text(), Some(""))

  let opt_ping = router.handle(svc, @wb.HttpRequest::new(Options, "/ping"))
  assert_eq(opt_ping.status, 204)
  assert_true(opt_ping.header("allow").unwrap().contains("GET"))
  assert_true(opt_ping.header("allow").unwrap().contains("HEAD"))

  let mna = router.handle(svc, @wb.HttpRequest::new(Delete, "/ping"))
  assert_eq(mna.status, 405)
  assert_true(mna.body_text().unwrap().contains("\"status\":405"))

  let encoded_patch = router.handle(
    svc,
    @wb.HttpRequest::json(
      Patch,
      "/issues/ISS%2D1",
      Json::object(
        Map([
          ("title", Json::string("Percent decoded")),
          ("expected_revision", Json::number(1)),
        ]),
      ),
      headers=[("authorization", "Bearer editor-tok")],
    ),
  )
  assert_eq(encoded_patch.status, 200)
  assert_true(encoded_patch.body_text().unwrap().contains("Percent decoded"))

  let denied_before_422 = router.handle(
    svc,
    @wb.HttpRequest::new(
      Post,
      "/tenant-guarded",
      headers=[
        ("authorization", "Bearer editor-tok"),
        ("content-type", "text/plain"),
        ("idempotency-key", "k1"),
        ("idempotency-key", "k2"),
      ],
      body=b"not-json",
    ),
  )
  assert_eq(denied_before_422.status, 403)
  assert_true(
    denied_before_422.body_text().unwrap().contains("tenant suspended"),
  )

  let llms = router.handle(svc, @wb.HttpRequest::new(Get, "/llms.txt"))
  assert_eq(llms.header("vary"), Some("Authorization, Cookie"))
  assert_true(!llms.body_text().unwrap().contains("POST /mcp"))

  let oa = router.handle(
    svc,
    @wb.HttpRequest::new(Get, "/openapi.json", headers=[
      ("authorization", "Bearer editor-tok"),
    ]),
  )
  assert_eq(oa.header("vary"), Some("Authorization, Cookie"))
  let oa_text = oa.body_text().unwrap()
  assert_true(oa_text.contains("\"bearerAuth\":[]"))
  assert_true(oa_text.contains("x-webbit-scopes"))

  let list1 = router.handle(
    svc,
    @wb.HttpRequest::new(Get, "/issues", headers=[
      ("authorization", "Bearer reader-tok"),
      ("idempotency-key", "read-key-1"),
    ]),
  )
  assert_eq(list1.status, 200)
  let _ = router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/issues",
      Json::object(Map([("title", Json::string("Fresh issue after GET"))])),
      headers=[("authorization", "Bearer editor-tok")],
    ),
  )
  let list2 = router.handle(
    svc,
    @wb.HttpRequest::new(Get, "/issues", headers=[
      ("authorization", "Bearer reader-tok"),
      ("idempotency-key", "read-key-1"),
    ]),
  )
  assert_true(list2.body_text().unwrap().contains("Fresh issue after GET"))

  let trace_before = trace.events.length()
  let boom = router.handle(
    svc,
    @wb.HttpRequest::new(Get, "/boom-traced/sk-live-secret-999"),
  )
  assert_eq(boom.status, 500)
  assert_eq(trace.events.length(), trace_before + 1)
  let last_ev = trace.events[trace.events.length() - 1]
  assert_eq(last_ev.fault_code, Some("internal.error"))
  assert_eq(last_ev.op_name, "/boom-traced/{secret_id}")
  assert_true(!last_ev.op_name.contains("sk-live-secret-999"))
}

///|
test "App::verify rejects safe-verb mutations, trailing slashes, embedded params, and ambiguous overlaps" {
  let bad_app : @wb.App[Unit] = @wb.App::new()
  let safe_mut : @wb.OpSpec[Unit, Unit, @api.IssueError] = @wb.OpSpec::new(
    name="bad_get_delete",
    toolset="bad",
    summary="Destructive on GET",
    effect=Destructive,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    input_samples=[()],
    output_samples=[()],
    http=@wb.HttpBind::new(Get, "/danger"),
  )
  let overlap_a : @wb.OpSpec[String, Unit, @api.IssueError] = @wb.OpSpec::new(
    name="overlap_a",
    toolset="bad",
    summary="Overlap A",
    effect=ReadOnly,
    input=@wb.object(b => {
      let x = b.req("x", @wb.string(), (s : String) => s)
      r => r.get(x)
    }),
    output=@wb.empty_object(),
    input_samples=["v"],
    output_samples=[()],
    http=@wb.HttpBind::new(Get, "/a/{x}/b"),
  )
  let overlap_b : @wb.OpSpec[String, Unit, @api.IssueError] = @wb.OpSpec::new(
    name="overlap_b",
    toolset="bad",
    summary="Overlap B",
    effect=ReadOnly,
    input=@wb.object(b => {
      let y = b.req("y", @wb.string(), (s : String) => s)
      r => r.get(y)
    }),
    output=@wb.empty_object(),
    input_samples=["v"],
    output_samples=[()],
    http=@wb.HttpBind::new(Get, "/a/b/{y}"),
  )
  let trailing_op : @wb.OpSpec[Unit, Unit, @api.IssueError] = @wb.OpSpec::new(
    name="trailing_op",
    toolset="bad",
    summary="Trailing slash",
    effect=ReadOnly,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    input_samples=[()],
    output_samples=[()],
    http=@wb.HttpBind::new(Get, "/trailing/"),
  )
  let bad_get_obj : @wb.OpSpec[Map[String, String], Unit, @api.IssueError] = @wb.OpSpec::new(
    name="bad_get_obj",
    toolset="bad",
    summary="GET with map field",
    effect=ReadOnly,
    input=@wb.object(b => {
      let filters = b.req("filters", @wb.map(@wb.string()), (
        m : Map[String, String],
      ) => m)
      r => r.get(filters)
    }),
    output=@wb.empty_object(),
    input_samples=[Map([])],
    output_samples=[()],
    http=@wb.HttpBind::new(Get, "/bad-get-obj"),
  )
  let pct_static : @wb.OpSpec[Unit, Unit, @api.IssueError] = @wb.OpSpec::new(
    name="pct_static",
    toolset="bad",
    summary="Percent-escaped static path",
    effect=ReadOnly,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    input_samples=[()],
    output_samples=[()],
    http=@wb.HttpBind::new(Get, "/caf%C3%A9"),
  )
  let bad_get_root_map : @wb.OpSpec[Map[String, Int32], Unit, @api.IssueError] = @wb.OpSpec::new(
    name="bad_get_root_map",
    toolset="bad",
    summary="GET with root map input",
    effect=ReadOnly,
    input=@wb.map(@wb.int(), min_keys=1),
    output=@wb.empty_object(),
    input_samples=[Map([("count", 1)])],
    output_samples=[()],
    http=@wb.HttpBind::new(Get, "/bad-get-root-map"),
  )
  let hash_static : @wb.OpSpec[Unit, Unit, @api.IssueError] = @wb.OpSpec::new(
    name="hash_static",
    toolset="bad",
    summary="Fragment delimiter in static path",
    effect=ReadOnly,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    input_samples=[()],
    output_samples=[()],
    http=@wb.HttpBind::new(Get, "/release#notes"),
  )
  bad_app.add(@wb.bind(safe_mut, @wb.Policy::public_unit(), (_, _) => ()))
  bad_app.add(@wb.bind(overlap_a, @wb.Policy::public_unit(), (_, _) => ()))
  bad_app.add(@wb.bind(overlap_b, @wb.Policy::public_unit(), (_, _) => ()))
  bad_app.add(@wb.bind(trailing_op, @wb.Policy::public_unit(), (_, _) => ()))
  bad_app.add(@wb.bind(bad_get_obj, @wb.Policy::public_unit(), (_, _) => ()))
  bad_app.add(@wb.bind(pct_static, @wb.Policy::public_unit(), (_, _) => ()))
  bad_app.add(
    @wb.bind(bad_get_root_map, @wb.Policy::public_unit(), (_, _) => ()),
  )
  bad_app.add(@wb.bind(hash_static, @wb.Policy::public_unit(), (_, _) => ()))

  let issues = bad_app.verify(strict=true)
  let codes = issues.map(i => i.code)
  assert_true(codes.contains("verify.unsafe_effect_on_safe_method"))
  assert_true(codes.contains("verify.ambiguous_http_route"))
  assert_true(codes.contains("verify.invalid_http_path"))
  assert_true(codes.contains("verify.unrepresentable_query_field"))
  assert_true(
    issues.any(i => {
      i.op_name == "bad_get_root_map" &&
      i.code == "verify.unrepresentable_query_field"
    }),
  )
  assert_true(
    issues.any(i => {
      i.op_name == "hash_static" && i.code == "verify.invalid_http_path"
    }),
  )
}
