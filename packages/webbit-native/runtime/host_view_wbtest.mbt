///|
async fn m17_get(router : @wb.Router[Unit], path : String) -> @wb.HttpResponse {
  router.handle((), @wb.HttpRequest::new(Get, path))
}

///|
async fn m17_llms(router : @wb.Router[Unit]) -> String {
  let response = m17_get(router, "/llms.txt")
  assert_eq(response.status, 200)
  response.body_text().unwrap()
}

///|
async test "M17 warmed Router sees late App and raw routes" {
  let app : @wb.App[Unit] = @wb.App::new()
  app.add(f7_status_op("ready", "ready_tool", "Ready", path="/ready"))
  let router = @wb.Router::new(app)
  assert_eq(router.verify(strict=true), [])
  assert_eq(m17_get(router, "/ready").status, 200)
  assert_eq(m17_get(router, "/late").status, 404)
  assert_false(m17_llms(router).contains("`late`"))

  app.add(f7_status_op("late", "late_tool", "Late", path="/late"))
  assert_eq(router.resolve_op_name(Get, "/late"), Some("late"))
  assert_eq(m17_get(router, "/late").status, 200)
  assert_true(m17_llms(router).contains("`late` [GET /late]"))

  assert_eq(m17_get(router, "/late-page").status, 404)
  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/late-page",
      reason="Serve a static page",
      access=Public,
      handler=(_, _, _, _) => @wb.HttpResponse::text(200, "text/plain", "Home"),
    ),
  )
  let page = m17_get(router, "/late-page")
  assert_eq(page.status, 200)
  assert_eq(page.body_text(), Some("Home"))
  assert_eq(router.verify(strict=true), [])
}

///|
fn m17_http_app() -> @wb.App[Unit] {
  let app = @wb.App::new()
  m17_add_op(app, "status", "status", http=@wb.HttpBind::new(Get, "/status"))
  app.add(f7_status_op("health", "health_tool", "Healthy", path="/health"))
  app
}

///|
fn m17_add_op(
  app : @wb.App[Unit],
  name : String,
  toolset : String,
  http? : @wb.HttpBind,
  tool? : String,
) -> Unit {
  let spec : @wb.OpSpec[Unit, Unit, @wb.PolicyError] = @wb.OpSpec::new(
    name~,
    toolset~,
    summary="Read diagnostic status",
    effect=ReadOnly,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    http?,
    mcp?=tool.map(name => @wb.McpBind::named(name)),
    input_samples=[()],
    output_samples=[()],
  )
  app.add(@wb.bind(spec, @wb.Policy::public_unit(), (_, _) => ()))
}

///|
fn m17_mounted(
  app : @wb.App[Unit],
  target : @wb.App[Unit],
  discovery~ : @wb.DiscoveryConfig = @wb.DiscoveryConfig::new(),
) -> @wb.Router[Unit] {
  let mcp = @wb.McpServer::new(target)
  @wb.Router::new(
    app,
    config=@wb.RouterConfig::new(discovery~, mcp_mount=mcp.http_mount()),
  )
}

///|
fn m17_issues(issues : Array[@wb.VerifyIssue]) -> Array[(String, String)] {
  issues.map(issue => (issue.op_name, issue.code))
}

///|
async test "M17 llms lists only HTTP and locally mounted MCP operations" {
  let app = m17_http_app()
  m17_add_op(app, "local_only", "local_tools", tool="local_tool")
  m17_add_op(app, "internal_only", "internal_tools")
  let external = @wb.App::new()
  m17_add_op(external, "remote_only", "remote_tools", tool="remote_tool")
  let external_router = m17_mounted(app, external)
  let tools = external_router.handle(
    (),
    @wb.HttpRequest::json(Post, "/mcp", {
      "jsonrpc": "2.0",
      "id": 1,
      "method": "tools/list",
    }),
  )
  assert_eq(tools.status, 200)
  assert_true(tools.body_text().unwrap().contains("\"remote_tool\""))

  for
    (router, mounted, same_app) in [
      (@wb.Router::new(app), false, false),
      (m17_mounted(app, app), true, true),
      (external_router, true, false),
    ] {
    let doc = m17_llms(router)
    assert_true(doc.contains("`status` [GET /status]"), msg=doc)
    assert_true(doc.contains("`health` [GET /health]"), msg=doc)
    assert_eq(doc.contains("`POST /mcp`"), mounted, msg=doc)
    assert_eq(doc.contains("[mcp:health_tool]"), same_app, msg=doc)
    assert_eq(doc.contains("`local_only`"), same_app, msg=doc)
    assert_eq(doc.contains("[mcp:local_tool]"), same_app, msg=doc)
    assert_eq(doc.contains("### local_tools"), same_app, msg=doc)
    for
      hidden in [
        "internal_only", "internal_tools", "remote_only", "remote_tool", "remote_tools",
      ] {
      assert_false(doc.contains(hidden), msg=doc)
    }
  }
}

///|
async test "M17 llms budget counts only the published operations" {
  let app = m17_http_app()
  let external = @wb.App::new()
  let http_limit = m17_llms(@wb.Router::new(app)).length()
  let external_limit = m17_llms(m17_mounted(app, external)).length()
  m17_add_op(external, "remote_only", "remote_tools", tool="remote_tool")
  m17_add_op(app, "local_only", "local_tools", tool="local_tool")
  let local_limit = m17_llms(m17_mounted(app, app)).length()
  m17_add_op(app, "internal_only", "internal_tools")

  let budget_issue = [("/llms.txt", "verify.llms_budget_exceeded")]
  for (offset, expected) in [(0, []), (-1, budget_issue)] {
    let http = @wb.Router::new(
      app,
      config=@wb.RouterConfig::new(
        discovery=@wb.DiscoveryConfig::new(llms_max_chars=http_limit + offset),
      ),
    )
    let same_app = m17_mounted(
      app,
      app,
      discovery=@wb.DiscoveryConfig::new(llms_max_chars=local_limit + offset),
    )
    let remote = m17_mounted(
      app,
      external,
      discovery=@wb.DiscoveryConfig::new(llms_max_chars=external_limit + offset),
    )
    assert_eq(
      [http, same_app, remote].map(router => {
        m17_issues(router.verify(strict=true))
      }),
      [expected, expected, expected],
    )
  }
}

///|
suberror M17Fault {
  Rejected
}

///|
impl @wb.IntoFault for M17Fault with fn fault(self) {
  match self {
    Rejected =>
      @wb.Fault::from_json({
        "status": 422,
        "code": "rejected",
        "message": "Invalid query",
        "hint": "Check the query",
        "suggested_ops": ["scoped"],
        "field_errors": [
          { "pointer": "/query", "code": "invalid", "message": "Invalid query" },
        ],
      }).unwrap()
  }
}

///|
fn m17_scoped_op(scopes : Array[String]) -> @wb.Op[Unit] {
  let spec : @wb.OpSpec[Unit, Unit, M17Fault] = @wb.OpSpec::new(
    name="scoped",
    summary="Read scoped status",
    effect=ReadOnly,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    input_samples=[()],
    output_samples=[()],
    error_samples=[Rejected],
  )
  @wb.bind(spec, @wb.Policy::require_scopes(scopes), (_, _) => ())
}

///|
fn m17_principal(scopes : Array[String]) -> @wb.Principal {
  @wb.Principal::from_bearer(@wb.Identity::new(subject="reader", scopes~))
}

///|
test "M17 bound scopes are isolated from the declaration array" {
  let scopes = ["status:read"]
  let app = @wb.App::new()
  app.add(m17_scoped_op(scopes))
  scopes[0] = "unrelated"
  assert_eq(app.discover(principal=m17_principal(["unrelated"])).length(), 0)
  assert_eq(
    app.discover(principal=m17_principal(["status:read"])).map(op => op.name),
    ["scoped"],
  )
}

///|
fn m17_check_metadata(
  read : (@wb.Op[Unit], @wb.App[Unit], @wb.Principal) -> @wb.OpMeta,
) -> Unit raise {
  let op = m17_scoped_op(["status:read"])
  let app = @wb.App::new()
  app.add(op)
  let principal = m17_principal(["status:read"])
  let expected_faults = [@wb.IntoFault::fault(M17Fault::Rejected)]
  let inspect_catalogs = () => {
    (
      m17_issues(app.verify(strict=true)),
      app.discover(principal~)[0].fault_catalog == expected_faults,
      app.all_ops()[0].fault_catalog == expected_faults,
    )
  }
  let intact = ([], true, true)
  assert_eq(inspect_catalogs(), intact)

  let view = read(op, app, principal)
  let catalog = view.fault_catalog
  catalog[0].suggested_ops.push("missing_op")
  catalog[0].field_errors.clear()
  let after_nested = inspect_catalogs()
  catalog.push(catalog[0])
  let after_catalog = inspect_catalogs()

  guard view.access is Authenticated(scopes) else {
    fail("expected authenticated metadata")
  }
  scopes.clear()
  let unscoped = app.discover(principal=m17_principal([])).length()
  let scoped = app.discover(principal~).map(meta => meta.name)
  assert_eq(
    (after_nested, after_catalog, unscoped, scoped),
    (intact, intact, 0, ["scoped"]),
  )
}

///|
test "M17 op.meta field cannot mutate registered metadata" {
  m17_check_metadata((op, _, _) => op.meta)
}

///|
test "M17 op.meta() cannot mutate registered metadata" {
  m17_check_metadata((op, _, _) => op.meta())
}

///|
test "M17 discover cannot mutate registered metadata" {
  m17_check_metadata((_, app, principal) => app.discover(principal~)[0])
}

///|
test "M17 all_ops cannot mutate registered metadata" {
  m17_check_metadata((_, app, _) => app.all_ops()[0])
}
