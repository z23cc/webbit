///|
priv struct SsrAuth {}

///|
impl @wb.Authenticator for SsrAuth with fn authenticate(_self, input) {
  if input.header("cookie") is Some(cookie_val) {
    // Two distinct session cookies for the EXACT SAME Identity (tests session-bound CSRF!).
    if cookie_val == "sid=editor-cookie" || cookie_val == "sid=editor-cookie-2" {
      return Authenticated(
        @wb.Identity::new(subject="human-carol", tenant="acme", scopes=[
          "issues:read", "issues:write",
        ]),
        via=Cookie,
      )
    }
    if cookie_val == "sid=reader-cookie" {
      return Authenticated(
        @wb.Identity::new(subject="human-dave", tenant="acme", scopes=[
          "issues:read",
        ]),
        via=Cookie,
      )
    }
    return Invalid(@wb.PolicyError::Unauthenticated("invalid session cookie"))
  }
  if input.header("authorization") is Some(auth_val) {
    if auth_val == "Bearer editor-tok" {
      return Authenticated(
        @wb.Identity::new(subject="agent-alice", tenant="acme", scopes=[
          "issues:read", "issues:write",
        ]),
        via=Bearer,
      )
    }
    return Invalid(@wb.PolicyError::Unauthenticated("invalid bearer token"))
  }
  Anonymous
}

///|
fn session_csrf_token_for(req : @wb.HttpRequest) -> String {
  match req.header("cookie") {
    Some(cookie) => "csrf-for-\{cookie}"
    None => "csrf-anon"
  }
}

///|
fn verify_session_csrf(
  id : @wb.Identity?,
  req : @wb.HttpRequest,
  token : String,
) -> Bool {
  match (id, req.header("cookie")) {
    (Some(_), Some(cookie)) => token == "csrf-for-\{cookie}"
    _ => false
  }
}

///|
fn webmcp_rename_spec() -> @wb.OpSpec[
  @api.RenameIssueInput,
  @api.IssueView,
  @api.IssueError,
] {
  let input : @wb.Schema[@api.RenameIssueInput] = @wb.object(
    desc="Rename an existing issue",
    b => {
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
        desc="New unique issue title",
      )
      r => { id: r.get(id), title: r.get(title), }
    },
  )
  @wb.OpSpec::new(
    name="issues_rename",
    toolset="issues",
    summary="Rename an existing issue",
    effect=Mutating,
    idempotent=true,
    input~,
    output=@api.issue_view_schema(),
    http=@wb.HttpBind::new(Patch, "/issues/{id}"),
    mcp=@wb.McpBind::default(),
    webmcp=@wb.WebMcpBind::named("issues_rename", title="Rename issue"),
    input_samples=[{ id: "ISS-1", title: "Renamed issue", }],
    output_samples=[
      {
        id: "ISS-1",
        title: "Renamed issue",
        status: Open,
        tags: ["mcp"],
        revision: 2,
      },
    ],
    error_samples=[TitleTaken(title="Duplicate"), NotFound(id="ISS-999")],
  )
}

///|
fn webmcp_list_spec() -> @wb.OpSpec[
  @api.ListIssuesInput,
  @api.ListIssuesOutput,
  @api.IssueError,
] {
  let input : @wb.Schema[@api.ListIssuesInput] = @wb.object(
    desc="Filter issues",
    b => {
      let status = b.opt(
        "status",
        @api.issue_status_schema(),
        s => s.status,
        desc="Optional issue status filter",
      )
      let tags = b.req_default(
        "tags",
        @wb.array(@wb.string(min_len=1)),
        [],
        s => s.tags,
        desc="Filter by tags",
      )
      let limit = b.req_default(
        "limit",
        @wb.int(min=1, max=100),
        20,
        s => s.limit,
        desc="Maximum number of results",
      )
      r => { status: r.get(status), tags: r.get(tags), limit: r.get(limit), }
    },
  )
  @wb.OpSpec::new(
    name="issues_list",
    toolset="issues",
    summary="List issues with optional filters",
    effect=ReadOnly,
    idempotent=true,
    input~,
    output=@api.list_issues_output_schema(),
    http=@wb.HttpBind::new(Get, "/issues"),
    mcp=@wb.McpBind::default(),
    webmcp=@wb.WebMcpBind::named(
      "issues_list",
      title="Search issues",
      auto_submit=true,
    ),
    input_samples=[{ status: Some(Open), tags: ["mcp"], limit: 10, }],
    output_samples=[{ items: [], }],
  )
}

///|
#derive(Eq)
priv struct NestedBadInput {
  inner : @api.PingOutput
}

///|
#derive(Eq)
priv struct ReservedCsrfInput {
  _csrf : String
}

///|
#derive(Eq)
priv struct LossyFormInput {
  note : String?
  q : String?
}

///|
#derive(Eq)
priv struct RequiredEmptyArrayInput {
  tags : Array[String]
}

///|
test "M7 verify: App::verify catches all WebMCP static rules including nullable and lossy form round-trip" {
  // 1. auto_submit on non-ReadOnly op
  let bad_autosubmit : @wb.OpSpec[
    @api.RenameIssueInput,
    @api.IssueView,
    @api.IssueError,
  ] = @wb.OpSpec::new(
    name="bad_auto",
    summary="Bad auto",
    effect=Mutating,
    input=webmcp_rename_spec().input,
    output=@api.issue_view_schema(),
    webmcp=@wb.WebMcpBind::default(auto_submit=true),
    input_samples=[{ id: "ISS-1", title: "abc", }],
    output_samples=[
      { id: "ISS-1", title: "abc", status: Open, tags: [], revision: 1, },
    ],
  )
  let app1 : @wb.App[Unit] = @wb.App::new()
  app1.add(
    @wb.bind(bad_autosubmit, @wb.Policy::public_unit(), (_c, _i) => {
      raise @api.IssueError::NotFound(id="x")
    }),
  )
  let codes1 = app1.verify(strict=true).map(i => i.code)
  assert_true(codes1.contains("verify.webmcp_unsafe_autosubmit"))

  // 2. secret-bearing schema on WebMCP op
  let bad_secret : @wb.OpSpec[
    @api.CreateIssueInput,
    @api.IssueView,
    @api.IssueError,
  ] = @wb.OpSpec::new(
    name="bad_secret",
    summary="Bad secret",
    effect=Mutating,
    input=@api.create_issue_input_schema(),
    output=@api.issue_view_schema(),
    webmcp=@wb.WebMcpBind::default(),
    input_samples=[{ title: "hello", tags: [], audit_token: None, }],
    output_samples=[
      { id: "ISS-1", title: "hello", status: Open, tags: [], revision: 1, },
    ],
  )
  let app2 : @wb.App[Unit] = @wb.App::new()
  app2.add(
    @wb.bind(bad_secret, @wb.Policy::public_unit(), (_c, _i) => {
      raise @api.IssueError::NotFound(id="x")
    }),
  )
  let codes2 = app2.verify(strict=true).map(i => i.code)
  assert_true(codes2.contains("verify.webmcp_secret_schema"))

  // 2b. missing field desc on WebMCP op
  let no_desc_schema : @wb.Schema[@api.PingOutput] = @wb.object(b => {
    let status = b.req("status", @wb.string(min_len=1), s => s.status)
    r => { status: r.get(status), }
  })
  let bad_no_desc : @wb.OpSpec[
    @api.PingOutput,
    @api.PingOutput,
    @api.IssueError,
  ] = @wb.OpSpec::new(
    name="bad_no_desc",
    summary="Missing field desc",
    effect=ReadOnly,
    input=no_desc_schema,
    output=@api.ping_output_schema(),
    webmcp=@wb.WebMcpBind::default(),
    input_samples=[{ status: "ok", }],
    output_samples=[{ status: "ok", }],
  )
  let app2b : @wb.App[Unit] = @wb.App::new()
  app2b.add(@wb.bind(bad_no_desc, @wb.Policy::public_unit(), (_c, i) => i))
  assert_true(
    app2b
    .verify(strict=true)
    .map(i => i.code)
    .contains("verify.webmcp_missing_field_desc"),
  )

  // 2c. Full Issues Workbench stack passes strict verification with zero issues!
  let (wb_router, _wb_mcp) = build_issues_stack(
    mount_workbench=true,
    web_asset_js=b"console.log('ok')",
  )
  assert_eq(wb_router.verify(strict=true), [])

  // 3. unrepresentable nested object input on WebMCP op
  let nested_schema : @wb.Schema[NestedBadInput] = @wb.object(b => {
    let inner = b.req(
      "inner",
      @api.ping_output_schema(),
      s => s.inner,
      desc="Nested object",
    )
    r => { inner: r.get(inner), }
  })
  let bad_nested : @wb.OpSpec[NestedBadInput, @api.PingOutput, @api.IssueError] = @wb.OpSpec::new(
    name="bad_nested",
    summary="Bad nested",
    effect=ReadOnly,
    input=nested_schema,
    output=@api.ping_output_schema(),
    webmcp=@wb.WebMcpBind::default(),
    input_samples=[{ inner: { status: "ok", }, }],
    output_samples=[{ status: "ok", }],
  )
  let app3 : @wb.App[Unit] = @wb.App::new()
  app3.add(
    @wb.bind(bad_nested, @wb.Policy::public_unit(), (_c, _i) => {
      status: "ok",
    }),
  )
  let codes3 = app3.verify(strict=true).map(i => i.code)
  assert_true(codes3.contains("verify.webmcp_unrepresentable_input"))

  // 4. reserved _csrf field + invalid/duplicate WebMCP tool names
  let csrf_schema : @wb.Schema[ReservedCsrfInput] = @wb.object(b => {
    let c = b.req("_csrf", @wb.string(min_len=1), s => s._csrf, desc="Reserved")
    r => { _csrf: r.get(c), }
  })
  let bad_csrf : @wb.OpSpec[ReservedCsrfInput, @api.PingOutput, @api.IssueError] = @wb.OpSpec::new(
    name="bad_csrf",
    summary="Bad csrf",
    effect=ReadOnly,
    input=csrf_schema,
    output=@api.ping_output_schema(),
    webmcp=@wb.WebMcpBind::named("bad tool name!"),
    input_samples=[{ _csrf: "x", }],
    output_samples=[{ status: "ok", }],
  )
  let dup_a : @wb.OpSpec[Unit, @api.PingOutput, @api.IssueError] = @wb.OpSpec::new(
    name="dup_a",
    summary="Dup A",
    effect=ReadOnly,
    input=@wb.empty_object(),
    output=@api.ping_output_schema(),
    webmcp=@wb.WebMcpBind::named("same_tool"),
    input_samples=[()],
    output_samples=[{ status: "ok", }],
  )
  let dup_b : @wb.OpSpec[Unit, @api.PingOutput, @api.IssueError] = @wb.OpSpec::new(
    name="dup_b",
    summary="Dup B",
    effect=ReadOnly,
    input=@wb.empty_object(),
    output=@api.ping_output_schema(),
    webmcp=@wb.WebMcpBind::named("same_tool"),
    input_samples=[()],
    output_samples=[{ status: "ok", }],
  )
  let app4 : @wb.App[Unit] = @wb.App::new()
  app4.add(
    @wb.bind(bad_csrf, @wb.Policy::public_unit(), (_c, _i) => { status: "ok", }),
  )
  app4.add(
    @wb.bind(dup_a, @wb.Policy::public_unit(), (_c, _i) => { status: "ok", }),
  )
  app4.add(
    @wb.bind(dup_b, @wb.Policy::public_unit(), (_c, _i) => { status: "ok", }),
  )
  let codes4 = app4.verify(strict=true).map(i => i.code)
  assert_true(codes4.contains("verify.webmcp_reserved_field"))
  assert_true(codes4.contains("verify.invalid_webmcp_tool_name"))
  assert_true(codes4.contains("verify.duplicate_webmcp_tool_name"))

  // 5. nullable field AND lossy optional "" sample caught by verify(strict=true)
  let lossy_schema : @wb.Schema[LossyFormInput] = @wb.object(b => {
    let note = b.req(
      "note",
      @wb.nullable(@wb.string()),
      s => s.note,
      desc="Nullable note",
    )
    let q = b.opt("q", @wb.string(), s => s.q, desc="Optional query")
    r => { note: r.get(note), q: r.get(q), }
  })
  let bad_lossy : @wb.OpSpec[LossyFormInput, @api.PingOutput, @api.IssueError] = @wb.OpSpec::new(
    name="bad_lossy",
    summary="Lossy form op",
    effect=ReadOnly,
    input=lossy_schema,
    output=@api.ping_output_schema(),
    webmcp=@wb.WebMcpBind::default(),
    input_samples=[{ note: None, q: Some(""), }],
    output_samples=[{ status: "ok", }],
  )
  let app5 : @wb.App[Unit] = @wb.App::new()
  app5.add(
    @wb.bind(bad_lossy, @wb.Policy::public_unit(), (_c, _i) => { status: "ok", }),
  )
  let codes5 = app5.verify(strict=true).map(i => i.code)
  assert_true(codes5.contains("verify.webmcp_unrepresentable_input"))
  assert_true(codes5.contains("verify.webmcp_form_roundtrip_mismatch"))

  // 6. Required empty array (`tags: []`) MUST pass WebMCP form round-trip verification!
  let req_arr_schema : @wb.Schema[RequiredEmptyArrayInput] = @wb.object(b => {
    let tags = b.req(
      "tags",
      @wb.array(@wb.string(min_len=1)),
      s => s.tags,
      desc="Required tag list (may be empty)",
    )
    r => { tags: r.get(tags), }
  })
  let ok_empty_arr : @wb.OpSpec[
    RequiredEmptyArrayInput,
    @api.PingOutput,
    @api.IssueError,
  ] = @wb.OpSpec::new(
    name="ok_empty_arr",
    summary="Accepts required empty array",
    effect=ReadOnly,
    input=req_arr_schema,
    output=@api.ping_output_schema(),
    webmcp=@wb.WebMcpBind::default(),
    input_samples=[{ tags: [], }, { tags: ["alpha", "beta"], }],
    output_samples=[{ status: "ok", }],
  )
  let app6 : @wb.App[Unit] = @wb.App::new()
  app6.add(
    @wb.bind(ok_empty_arr, @wb.Policy::public_unit(), (_c, _i) => {
      status: "ok",
    }),
  )
  assert_eq(app6.verify(strict=true), [])
}

///|
test "M7 testkit: HTML parser-based check_webmcp_form_contract rejects forged forms and accepts valid variations" {
  let rename_spec = webmcp_rename_spec()

  // FAKE1: non-control <div name="title">, disabled _csrf, toolautosubmit inside data-note
  let fake1 = "<form action=\"/ui/issues/ISS-1/rename\" data-webbit-op=\"issues_rename\" toolname=\"issues_rename\" tooldescription=\"Rename issue\" data-note=\"toolautosubmit\"><input type=\"hidden\" name=\"_csrf\" value=\"\" disabled><div name=\"title\" toolparamdescription=\"New unique issue title\"></div></form>"
  let errs1 = @tk.check_webmcp_form_contract(
    fake1,
    rename_spec,
    action="/ui/issues/ISS-1/rename",
    require_csrf=true,
  )
  assert_true(errs1.length() >= 2)

  // FAKE2: entity-encoded javascript: URI inside form
  let fake2 = "<form action=\"/ui/issues/ISS-1/rename\" data-webbit-op=\"issues_rename\" toolname=\"issues_rename\" tooldescription=\"Rename issue\"><input type=\"hidden\" name=\"_csrf\" value=\"ok\"><input name=\"title\" toolparamdescription=\"New unique issue title\"><a href=\"java&#115;cript:alert(1)\">bad</a></form>"
  let errs2 = @tk.check_webmcp_form_contract(
    fake2,
    rename_spec,
    action="/ui/issues/ISS-1/rename",
    require_csrf=true,
  )
  assert_true(errs2.any(e => e.contains("forbidden URI scheme")))

  // FAKE3: single-quoted path param <input name='id'>
  let fake3 = "<form action=\"/ui/issues/ISS-1/rename\" data-webbit-op=\"issues_rename\" toolname=\"issues_rename\" tooldescription=\"Rename issue\"><input type=\"hidden\" name=\"_csrf\" value=\"ok\"><input name='id'><input name=\"title\" toolparamdescription=\"New unique issue title\"></form>"
  let errs3 = @tk.check_webmcp_form_contract(
    fake3,
    rename_spec,
    action="/ui/issues/ISS-1/rename",
    require_csrf=true,
  )
  assert_true(errs3.any(e => e.contains("path parameter 'id'")))

  // Valid variation: uppercase <FORM>, reversed _csrf attrs, single quotes, and page prose mentioning javascript:
  let valid_varied = "<p>Note: we block javascript: links safely.</p><FORM data-webbit-op='issues_rename' action='/ui/issues/ISS-1/rename' toolname='issues_rename' tooldescription='Rename issue'><INPUT name='_csrf' value='tok-99' type='hidden'><INPUT name='title' toolparamdescription='New unique issue title'></FORM>"
  assert_eq(
    @tk.check_webmcp_form_contract(
      valid_varied,
      rename_spec,
      action="/ui/issues/ISS-1/rename",
      require_csrf=true,
    ),
    [],
  )
}

///|
async test "M7 E2E: App::call, RawRoute.handler compat, zero-JS SSR PRG/422/409, per-session CSRF, auth-before-422, and JSON Op isolation" {
  let app = build_issues_app()
  let rename_spec = webmcp_rename_spec()
  let list_spec = webmcp_list_spec()

  let harness = @tk.TestHarness::new(
    app,
    authenticator=SsrAuth::{ } as &@wb.Authenticator,
    trusted_origins=["https://app.example.com"],
    allowed_mcp_origins=["https://app.example.com"],
    discovery=@wb.DiscoveryConfig::new(
      title="Issues API",
      version="1.0.0",
      description="Agent-first issue tracker",
    ),
  )

  // Public RawRoute.handler compatibility check (standard route readable; form_post fails closed directly).
  let std_route : @wb.RawRoute[IssueService] = @wb.page_route(
    "/ui/issues/{id}/edit",
    reason="SSR edit form for zero-JS and WebMCP declarative projection",
    access=Authenticated(["issues:read"]),
    render=async fn(svc, principal, req, path_params) {
      let id = path_params.get("id").unwrap_or("ISS-1")
      let list_res = app.call(
        @api.list_issues_spec(),
        svc,
        { status: None, tags: [], limit: 50, },
        principal?,
        deps=harness.deps,
      )
      let current_title = match list_res {
        Ok(out) => {
          let mut found = ""
          for item in out.items {
            if item.id == id {
              found = item.title
            }
          }
          found
        }
        Err(_) => ""
      }
      let csrf = session_csrf_token_for(req)
      let rename_form = match
        @wb.render_op_form(
          rename_spec,
          action="/ui/issues/\{id}/rename",
          values=Map([("title", [current_title])]),
          csrf_token=csrf,
          submit_label="Save title",
        ) {
        Ok(h) => h
        Err(f) => @wb.text(f.message)
      }
      let search_form = match
        @wb.render_op_form(
          list_spec,
          action="/ui/issues",
          verb=Get,
          submit_label="Filter",
          id_prefix="search",
        ) {
        Ok(h) => h
        Err(f) => @wb.text(f.message)
      }
      @wb.render_document(
        title="Edit \{id}",
        @wb.fragment([search_form, rename_form]),
      )
    },
  )
  let fp_route : @wb.RawRoute[IssueService] = @wb.form_action_route(
    "/ui/issues/{id}/rename",
    reason="Zero-JS POST rename action with PRG 303 and inline 422/409 re-render",
    access=Authenticated(["issues:write"]),
    verify_csrf=verify_session_csrf,
    handle=async fn(svc, principal, req, path_params, pairs) {
      let id = path_params.get("id").unwrap_or("")
      let csrf = session_csrf_token_for(req)
      let values = @wb.form_pairs_to_values(pairs)
      let action = "/ui/issues/\{id}/rename"
      let render_err_page = fn(f : @wb.Fault) -> @wb.HttpResponse {
        let html = match
          @wb.render_op_form(
            rename_spec,
            action~,
            values~,
            draft=true,
            fault=f,
            csrf_token=csrf,
            submit_label="Save title",
          ) {
          Ok(h) => @wb.render_document(title="Edit \{id}", h).render()
          Err(rf) => rf.message
        }
        @wb.HttpResponse::html(f.http_status(), html, headers=[
          ("cache-control", "private, no-store"),
          ("vary", "Authorization, Cookie"),
        ])
      }
      let input_json = match
        @wb.decode_form_input(
          pairs,
          @api.rename_issue_spec().input.json_schema(),
          path_params~,
        ) {
        Ok(j) => j
        Err(f) => return render_err_page(f)
      }
      let decoded_input = match
        @api.rename_issue_spec().input.decode(input_json) {
        Ok(v) => v
        Err(field_errs) =>
          return render_err_page(@wb.Fault::validation(field_errs))
      }
      match
        app.call(
          @api.rename_issue_spec(),
          svc,
          decoded_input,
          principal?,
          deps=harness.deps,
        ) {
        Ok(updated) =>
          @wb.HttpResponse::redirect_see_other("/ui/issues/\{updated.id}")
        Err(fault) => render_err_page(fault)
      }
    },
  )
  harness.router.raw_route(std_route)
  harness.router.raw_route(fp_route)

  assert_eq(harness.verify(strict=true), [])
  let svc = IssueService::new()

  // Direct call to RawRoute.handler on form_post MUST fail closed with 403 auth.csrf_failed.
  let direct_fp = (fp_route.handler)(
    svc,
    None,
    @wb.HttpRequest::new(Post, "/ui/issues/ISS-1/rename"),
    Map([]),
  )
  assert_eq(direct_fp.status, 403)
  assert_true(direct_fp.body_text().unwrap().contains("auth.csrf_failed"))

  // 1. Direct App::call typed invocation + schema-mismatch guard
  let editor_principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="agent-alice", tenant="acme", scopes=[
      "issues:read", "issues:write",
    ]),
  )
  match
    app.call(
      @api.list_issues_spec(),
      svc,
      { status: Some(Open), tags: [], limit: 10, },
      principal=editor_principal,
      deps=harness.deps,
    ) {
    Ok(out) => {
      assert_eq(out.items.length(), 1)
      assert_eq(out.items[0].id, "ISS-1")
    }
    Err(f) => fail("expected App::call Ok, got \{f.code}: \{f.message}")
  }
  let mismatched_spec : @wb.OpSpec[Unit, @api.PingOutput, @api.IssueError] = @wb.OpSpec::new(
    name="issues_list",
    summary="Wrong schema for issues_list",
    effect=ReadOnly,
    input=@wb.empty_object(),
    output=@api.ping_output_schema(),
  )
  match
    app.call(
      mismatched_spec,
      svc,
      (),
      principal=editor_principal,
      deps=harness.deps,
    ) {
    Err(f) => assert_eq(f.code, "internal.spec_mismatch")
    Ok(_) =>
      fail("expected internal.spec_mismatch on mismatched App::call spec")
  }

  // 2. GET SSR page sets private/no-store headers and passes WebMCP contract
  let page_resp = harness.page_get(svc, "/ui/issues/ISS-1/edit", headers=[
    ("cookie", "sid=editor-cookie"),
  ])
  assert_eq(page_resp.status, 200)
  assert_eq(page_resp.header("content-type"), Some("text/html; charset=utf-8"))
  assert_eq(page_resp.header("cache-control"), Some("private, no-store"))
  let page_html = page_resp.body_text().unwrap()
  assert_eq(
    @tk.check_webmcp_form_contract(
      page_html,
      rename_spec,
      action="/ui/issues/ISS-1/rename",
      require_csrf=true,
    ),
    [],
  )
  assert_eq(
    @tk.check_webmcp_form_contract(
      page_html,
      list_spec,
      action="/ui/issues",
      require_csrf=false,
    ),
    [],
  )
  assert_true(page_html.contains("value=\"Initial issue\""))

  // 3. Discovery (/openapi.json) must NOT be polluted by /ui/* routes
  let openapi_resp = harness.page_get(svc, "/openapi.json", headers=[
    ("cookie", "sid=editor-cookie"),
  ])
  assert_eq(openapi_resp.status, 200)
  assert_false(openapi_resp.body_text().unwrap().contains("/ui/issues"))

  // 4. CSRF & Auth-precedence matrix on form_action_route
  let carol_s1_csrf = "csrf-for-sid=editor-cookie"
  let carol_s2_csrf = "csrf-for-sid=editor-cookie-2"

  // 4a. Missing Origin -> 403 auth.csrf_failed
  let r_no_origin = harness.form_post(
    svc,
    "/ui/issues/ISS-1/rename",
    [("_csrf", carol_s1_csrf), ("title", "Valid New Title")],
    headers=[("cookie", "sid=editor-cookie")],
  )
  assert_eq(r_no_origin.status, 403)
  assert_true(r_no_origin.body_text().unwrap().contains("auth.csrf_failed"))

  // 4b. Untrusted Origin -> 403
  let r_evil_origin = harness.form_post(
    svc,
    "/ui/issues/ISS-1/rename",
    [("_csrf", carol_s1_csrf), ("title", "Valid New Title")],
    headers=[("cookie", "sid=editor-cookie")],
    origin="https://evil.example.com",
  )
  assert_eq(r_evil_origin.status, 403)

  // 4c. Origin: null -> 403
  let r_null_origin = harness.form_post(
    svc,
    "/ui/issues/ISS-1/rename",
    [("_csrf", carol_s1_csrf), ("title", "Valid New Title")],
    headers=[("cookie", "sid=editor-cookie")],
    origin="null",
  )
  assert_eq(r_null_origin.status, 403)

  // 4d. Sec-Fetch-Site: cross-site even with trusted Origin & valid _csrf -> 403
  let r_cross_site = harness.form_post(
    svc,
    "/ui/issues/ISS-1/rename",
    [("_csrf", carol_s1_csrf), ("title", "Valid New Title")],
    headers=[("cookie", "sid=editor-cookie")],
    origin="https://app.example.com",
    sec_fetch_site="cross-site",
  )
  assert_eq(r_cross_site.status, 403)

  // 4e. Missing _csrf -> 403
  let r_no_csrf = harness.form_post(
    svc,
    "/ui/issues/ISS-1/rename",
    [("title", "Valid New Title")],
    headers=[("cookie", "sid=editor-cookie")],
    origin="https://app.example.com",
  )
  assert_eq(r_no_csrf.status, 403)

  // 4f. Independent sessions of the SAME Identity (human-carol): session 2 token
  //     MUST be rejected on session 1 cookie!
  let r_other_session_same_id = harness.form_post(
    svc,
    "/ui/issues/ISS-1/rename",
    [("_csrf", carol_s2_csrf), ("title", "Valid New Title")],
    headers=[("cookie", "sid=editor-cookie")],
    origin="https://app.example.com",
  )
  assert_eq(r_other_session_same_id.status, 403)
  assert_true(
    r_other_session_same_id.body_text().unwrap().contains("auth.csrf_failed"),
  )

  // 4g. Duplicate _csrf -> 422 input.duplicate_conflict
  let r_dup_csrf = harness.form_post(
    svc,
    "/ui/issues/ISS-1/rename",
    [
      ("_csrf", carol_s1_csrf),
      ("_csrf", carol_s1_csrf),
      ("title", "Valid New Title"),
    ],
    headers=[("cookie", "sid=editor-cookie")],
    origin="https://app.example.com",
  )
  assert_eq(r_dup_csrf.status, 422)
  assert_true(
    r_dup_csrf.body_text().unwrap().contains("input.duplicate_conflict"),
  )

  // 4h. Anonymous caller with trusted Origin -> 401 auth.unauthenticated
  let r_anon = harness.form_post(
    svc,
    "/ui/issues/ISS-1/rename",
    [("_csrf", carol_s1_csrf), ("title", "Valid New Title")],
    origin="https://app.example.com",
  )
  assert_eq(r_anon.status, 401)

  // 4i. Cookie reader lacking issues:write scope gets 403 auth.forbidden BEFORE 422
  //     even when sending invalid JSON Content-Type!
  let r_reader_bad_ct = harness.router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/ui/issues/ISS-1/rename",
      Json::object(Map([("title", Json::string("Valid New Title"))])),
      headers=[
        ("cookie", "sid=reader-cookie"),
        ("origin", "https://app.example.com"),
      ],
    ),
  )
  assert_eq(r_reader_bad_ct.status, 403)
  assert_true(r_reader_bad_ct.body_text().unwrap().contains("auth.forbidden"))

  // 4j. Authorized editor with wrong Content-Type (JSON instead of form-urlencoded) -> 422
  let r_bad_ct = harness.router.handle(
    svc,
    @wb.HttpRequest::json(
      Post,
      "/ui/issues/ISS-1/rename",
      Json::object(Map([("title", Json::string("Valid New Title"))])),
      headers=[
        ("cookie", "sid=editor-cookie"),
        ("origin", "https://app.example.com"),
      ],
    ),
  )
  assert_eq(r_bad_ct.status, 422)
  assert_true(
    r_bad_ct.body_text().unwrap().contains("http.unsupported_content_type"),
  )
  assert_eq(svc.mutations, 0)

  // 5. Validation error -> 422 HTML re-render with inline /title error & preserved value
  let r_invalid = harness.form_post(
    svc,
    "/ui/issues/ISS-1/rename",
    [("_csrf", carol_s1_csrf), ("title", "x")],
    headers=[("cookie", "sid=editor-cookie")],
    origin="https://app.example.com",
    sec_fetch_site="same-origin",
  )
  assert_eq(r_invalid.status, 422)
  assert_eq(r_invalid.header("content-type"), Some("text/html; charset=utf-8"))
  let invalid_html = r_invalid.body_text().unwrap()
  assert_true(invalid_html.contains("aria-invalid=\"true\""))
  assert_true(invalid_html.contains("value=\"x\""))
  assert_eq(svc.mutations, 0)

  // 6. Domain fault TitleTaken (single Fault.pointer="/title") -> 409 HTML re-render
  let r_conflict = harness.form_post(
    svc,
    "/ui/issues/ISS-1/rename",
    [("_csrf", carol_s1_csrf), ("title", "Closed ticket")],
    headers=[("cookie", "sid=editor-cookie")],
    origin="https://app.example.com",
  )
  assert_eq(r_conflict.status, 409)
  assert_eq(r_conflict.header("content-type"), Some("text/html; charset=utf-8"))
  let conflict_html = r_conflict.body_text().unwrap()
  assert_true(conflict_html.contains("aria-invalid=\"true\""))
  assert_true(conflict_html.contains("already used by another issue"))
  assert_true(conflict_html.contains("value=\"Closed ticket\""))
  assert_eq(svc.mutations, 0)

  // 7. Valid zero-JS form POST -> 303 See Other PRG + mutations == 1
  let r_ok = harness.form_post(
    svc,
    "/ui/issues/ISS-1/rename",
    [("_csrf", carol_s1_csrf), ("title", "Zero-JS Renamed Issue")],
    headers=[("cookie", "sid=editor-cookie")],
    origin="https://app.example.com",
    sec_fetch_site="same-origin",
  )
  assert_eq(r_ok.status, 303)
  assert_eq(r_ok.header("location"), Some("/ui/issues/ISS-1"))
  assert_eq(r_ok.body_text(), Some(""))
  assert_eq(svc.mutations, 1)
  assert_eq(svc.issues.get("ISS-1").unwrap().title, "Zero-JS Renamed Issue")

  // 8. Regression proof: JSON Op endpoint (POST /issues) STILL enforces X-CSRF-Token
  //    header on Cookie auth and STILL rejects application/x-www-form-urlencoded!
  let r_json_no_csrf_header = harness.form_post(
    svc,
    "/issues",
    [("_csrf", carol_s1_csrf), ("title", "Should Not Work")],
    headers=[("cookie", "sid=editor-cookie")],
    origin="https://app.example.com",
  )
  assert_eq(r_json_no_csrf_header.status, 403)
  assert_true(
    r_json_no_csrf_header.body_text().unwrap().contains("auth.csrf_failed"),
  )

  let r_json_form_ct = harness.form_post(
    svc,
    "/issues",
    [("title", "Should Not Work")],
    headers=[("cookie", "sid=editor-cookie"), ("x-csrf-token", "hdr-tok")],
    origin="https://app.example.com",
  )
  assert_eq(r_json_form_ct.status, 422)
  assert_true(
    r_json_form_ct
    .body_text()
    .unwrap()
    .contains("http.unsupported_content_type"),
  )
  assert_eq(svc.mutations, 1)
}
